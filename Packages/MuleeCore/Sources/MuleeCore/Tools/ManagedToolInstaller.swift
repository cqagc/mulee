import CryptoKit
import Darwin
import Foundation
import Synchronization

/// 下载函数必须把响应写入传入的临时路径；可注入假网络层。
public actor ManagedToolInstaller {
    public typealias ByteProgress = @Sendable (Int64, Int64?) -> Void
    public typealias Downloader = @Sendable (URL, URL, @escaping ByteProgress) async throws -> Void
    public typealias ProgressHandler = @Sendable (Progress) -> Void

    public enum Progress: Sendable, Equatable {
        case downloading(receivedBytes: Int64, totalBytes: Int64?)
        case verifying(downloadedBytes: Int64)
    }

    private struct Installation {
        let task: Task<Void, Never>
        let progress: InstallationProgress
        var waiters: [UUID: CheckedContinuation<URL, any Error>]
    }

    private final class InstallationProgress: Sendable {
        private struct State {
            var latest: Progress?
            var observers: [UUID: ProgressHandler] = [:]
        }

        private let state = Mutex(State())

        func add(_ observer: @escaping ProgressHandler, for id: UUID) {
            state.withLock {
                $0.observers[id] = observer
                if let latest = $0.latest { observer(latest) }
            }
        }

        func remove(_ id: UUID) {
            state.withLock { $0.observers[id] = nil }
        }

        func report(_ progress: Progress) {
            state.withLock {
                $0.latest = progress
                for observer in $0.observers.values { observer(progress) }
            }
        }
    }

    public let directory: URL
    private let download: Downloader
    private var installations: [String: Installation] = [:]

    public init(directory: URL? = nil, download: @escaping Downloader = ManagedToolInstaller.downloadFile) {
        self.directory = directory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("Mulee/bin", isDirectory: true)
        self.download = download
    }

    public init(directory: URL? = nil, download: @escaping @Sendable (URL, URL) async throws -> Void) {
        self.init(directory: directory) { source, destination, _ in
            try await download(source, destination)
        }
    }

    public static func downloadFile(from url: URL, to destination: URL) async throws {
        try await downloadFile(from: url, to: destination, progress: { _, _ in })
    }

    public static func downloadFile(from url: URL, to destination: URL, progress: @escaping ByteProgress) async throws {
        let request = Mutex<(cancelled: Bool, task: URLSessionDownloadTask?)>((false, nil))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = DownloadDelegate(destination: destination, progress: progress, continuation: continuation)
                let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                let cancelled = request.withLock {
                    $0.task = task
                    return $0.cancelled
                }
                if cancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            let task = request.withLock {
                $0.cancelled = true
                return $0.task
            }
            task?.cancel()
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        let destination: URL
        let progress: ByteProgress
        private let continuation: CheckedContinuation<Void, any Error>
        private let moveError = Mutex<(any Error)?>(nil)

        init(destination: URL, progress: @escaping ByteProgress, continuation: CheckedContinuation<Void, any Error>) {
            self.destination = destination
            self.progress = progress
            self.continuation = continuation
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
        ) {
            progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            do {
                try ManagedToolInstaller.moveDownload(from: location, response: downloadTask.response, to: destination)
            } catch {
                moveError.withLock { $0 = error }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            session.finishTasksAndInvalidate()
            if let error = error ?? moveError.withLock({ $0 }) {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    private static func moveDownload(from temporary: URL, response: URLResponse?, to destination: URL) throws {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw EngineError.invalidResponse(String(localized: "工具下载失败：服务器响应异常", bundle: .module))
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    public func record(for tool: ManagedTool) throws -> ManagedToolRecord? {
        try validate(tool)
        let url = directory.appendingPathComponent(tool.name + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(ManagedToolRecord.self, from: Data(contentsOf: url))
    }

    public func installedURL(for tool: ManagedTool) throws -> URL? {
        guard let record = try record(for: tool) else { return nil }
        let url = directory.appendingPathComponent(tool.name)
        guard FileManager.default.isExecutableFile(atPath: url.path),
              try Self.digest(url) == record.sha256 else { return nil }
        return url
    }

    /// 下载期间同步投递进度，回调应快速返回。校验和文件不计入下载字节。
    public func install(
        _ tool: ManagedTool, force: Bool = false, progress: @escaping ProgressHandler = { _ in }
    ) async throws -> URL {
        try validate(tool)
        while let installation = installations[tool.name], installation.task.isCancelled {
            try Task.checkCancellation()
            await installation.task.value
        }
        try Task.checkCancellation()
        if installations[tool.name] == nil, !force, let installed = try installedURL(for: tool) { return installed }
        let id = UUID()
        let url = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let installation = installations[tool.name] {
                    installation.progress.add(progress, for: id)
                    installations[tool.name]?.waiters[id] = continuation
                } else {
                    let reporter = InstallationProgress()
                    reporter.add(progress, for: id)
                    let task = Task {
                        let result: Result<URL, any Error>
                        do {
                            result = .success(try await performInstallation(tool, progress: reporter.report))
                        } catch {
                            result = .failure(error)
                        }
                        guard let completed = installations.removeValue(forKey: tool.name) else { return }
                        for waiter in completed.waiters.values { waiter.resume(with: result) }
                    }
                    installations[tool.name] = Installation(task: task, progress: reporter, waiters: [id: continuation])
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, for: tool.name) }
        }
        try Task.checkCancellation()
        return url
    }

    private func cancelWaiter(_ id: UUID, for name: String) {
        guard let installation = installations[name], installation.waiters[id] != nil else { return }
        installation.progress.remove(id)
        if installation.waiters.count == 1 {
            // 等临时文件清理后再唤醒最后一个调用者。
            installation.task.cancel()
        } else {
            installations[name]?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
    }

    /// 支持 GNU SHA2-256SUMS 和 Deno 的单文件 sha256sum。
    public static func checksum(in text: String, filename: String) throws -> String {
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first, first.count == 64,
                  first.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
            if fields.count == 1 || String(fields[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*")) == filename {
                return first.lowercased()
            }
        }
        throw EngineError.invalidResponse(String(localized: "校验和文件中找不到 \(filename)", bundle: .module))
    }

    private func validate(_ tool: ManagedTool) throws {
        guard !tool.name.isEmpty, tool.name != ".", tool.name != "..",
              !tool.name.contains("/"), !tool.name.contains("\\") else {
            throw EngineError.invalidResponse(String(localized: "工具名称无效", bundle: .module))
        }
    }

    private func performInstallation(_ tool: ManagedTool, progress: @escaping ProgressHandler) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".install-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let archive = staging.appendingPathComponent("download")
        let sums = staging.appendingPathComponent("checksums")
        progress(.downloading(receivedBytes: 0, totalBytes: nil))
        try await download(tool.downloadURL, archive) { received, total in
            progress(.downloading(receivedBytes: received, totalBytes: total))
        }
        try Task.checkCancellation()
        let archiveSize = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        progress(.verifying(downloadedBytes: Int64(archiveSize)))
        let expected: String
        if let pinned = tool.sha256 {
            expected = try Self.checksum(in: pinned, filename: tool.downloadURL.lastPathComponent)
        } else {
            try await download(tool.checksumURL, sums) { _, _ in }
            try Task.checkCancellation()
            expected = try Self.checksum(
                in: String(contentsOf: sums, encoding: .utf8), filename: tool.downloadURL.lastPathComponent
            )
        }
        guard try Self.digest(archive) == expected else {
            throw EngineError.invalidResponse(String(localized: "SHA256 校验失败，未安装工具", bundle: .module))
        }
        let executable: URL
        switch tool.extraction {
        case .executable:
            executable = archive
        case .zip(let entry):
            guard !entry.contains("/"), entry != ".", entry != "..", !entry.isEmpty else {
                throw EngineError.invalidResponse(String(localized: "压缩包入口无效", bundle: .module))
            }
            // 只提取指定入口，避免压缩包路径穿越或覆盖其他文件。
            executable = staging.appendingPathComponent("executable")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = ["-p", archive.path, entry]
            guard fm.createFile(atPath: executable.path, contents: nil) else {
                throw EngineError.launchFailed(String(localized: "无法创建工具临时文件", bundle: .module))
            }
            let handle = try FileHandle(forWritingTo: executable)
            defer { try? handle.close() }
            process.standardOutput = handle
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            guard process.terminationStatus == 0 else { throw EngineError.invalidResponse(String(localized: "工具解压失败", bundle: .module)) }
        }
        let result = executable.path.withCString { removexattr($0, "com.apple.quarantine", 0) }
        if result != 0, errno != ENOATTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let version = try await YtDlpProcess.capture(binary: executable, arguments: tool.versionArguments)
        try Task.checkCancellation()
        guard version.status == 0 else { throw EngineError.invalidResponse(String(localized: "工具版本检查失败：\(version.output)", bundle: .module)) }
        let record = ManagedToolRecord(
            version: version.output.trimmingCharacters(in: .whitespacesAndNewlines),
            updatedAt: Date(), sha256: try Self.digest(executable)
        )
        let target = directory.appendingPathComponent(tool.name)
        // POSIX rename 在同一个卷内原子替换，读者不会看到半写入的文件。
        guard rename(executable.path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(tool.name + ".json"), options: .atomic)
        return target
    }

    private static func digest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }
}
