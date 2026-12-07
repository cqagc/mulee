import Foundation
import MuleeCore
import Synchronization

/// 工具准备独立于其他引擎；正式分发只使用校验过的托管工具。
actor VideoEngineBootstrap {
    nonisolated final class PreparationProgress: Sendable {
        struct Snapshot: Sendable, Equatable {
            let receivedBytes: Int64
            let totalBytes: Int64?
            let downloadingTools: [String]
        }

        private let tools = Mutex<[String: ManagedToolInstaller.Progress]>([:])

        func report(_ progress: ManagedToolInstaller.Progress, for tool: ManagedTool) {
            tools.withLock { $0[tool.name] = progress }
        }

        func remove(_ tool: ManagedTool) {
            tools.withLock { $0[tool.name] = nil }
        }

        var snapshot: Snapshot? {
            let current = tools.withLock { $0 }
            guard !current.isEmpty else { return nil }
            var received: Int64 = 0
            var total: Int64? = 0
            var downloading: [String] = []
            for (name, progress) in current {
                switch progress {
                case .downloading(let bytes, let expected):
                    received += bytes
                    total = total.flatMap { sum in expected.map { sum + $0 } }
                    downloading.append(name)
                case .verifying(let bytes):
                    received += bytes
                    total = total.map { $0 + bytes }
                }
            }
            return Snapshot(receivedBytes: received, totalBytes: total, downloadingTools: downloading.sorted())
        }
    }

    private enum PreparedTool: Sendable {
        case ytDlp(URL)
        case deno(URL)
        case ffmpeg(Result<URL, any Error>)
    }

    let stateDirectory: URL
    let installer: ManagedToolInstaller
    private(set) var ffmpegURL: URL?
    private(set) var ffmpegPreparationError: String?
    let allowHomebrewFallback: Bool
    private let homebrewLookup: @Sendable (String) -> URL?

    init(
        directory: URL = URL.applicationSupportDirectory.appending(path: "Mulee", directoryHint: .isDirectory),
        allowHomebrewFallback: Bool = _isDebugAssertConfiguration(),
        installer: ManagedToolInstaller? = nil,
        homebrewLookup: @escaping @Sendable (String) -> URL? = VideoEngineBootstrap.homebrew
    ) {
        stateDirectory = directory.appending(path: "yt-dlp", directoryHint: .isDirectory)
        self.installer = installer ?? ManagedToolInstaller(directory: directory.appending(path: "bin", directoryHint: .isDirectory))
        #if DEBUG
        self.allowHomebrewFallback = allowHomebrewFallback
        #else
        self.allowHomebrewFallback = false
        #endif
        self.homebrewLookup = homebrewLookup
    }

    func makeEngine(
        configuration: VideoEngineConfiguration, progress: PreparationProgress = PreparationProgress()
    ) async throws -> YtDlpEngine {
        let (binary, deno) = try await withThrowingTaskGroup(of: PreparedTool.self) { group in
            group.addTask {
                let tool = ManagedTool.ytDlp(channel: configuration.channel)
                return .ytDlp(try await self.resolve(tool, homebrewName: "yt-dlp", progress: progress))
            }
            group.addTask {
                .deno(try await self.resolve(.deno, homebrewName: "deno", progress: progress))
            }
            group.addTask {
                do {
                    return .ffmpeg(.success(try await self.resolveFFmpeg(progress: progress)))
                } catch {
                    try Task.checkCancellation()
                    return .ffmpeg(.failure(error))
                }
            }
            var binary: URL?
            var deno: URL?
            var ffmpeg: Result<URL, any Error>?
            for try await tool in group {
                switch tool {
                case .ytDlp(let url): binary = url
                case .deno(let url): deno = url
                case .ffmpeg(let result): ffmpeg = result
                }
            }
            try Task.checkCancellation()
            guard let binary, let deno else { throw EngineError.binaryNotFound }
            switch ffmpeg {
            case .success(let url):
                ffmpegURL = url
                ffmpegPreparationError = nil
            case .failure(let error):
                ffmpegURL = nil
                ffmpegPreparationError = EngineStatusPresentation.errorMessage(error)
            case nil:
                throw EngineError.binaryNotFound
            }
            return (binary, deno)
        }
        try Task.checkCancellation()
        let engine = YtDlpEngine(
            stateDirectory: stateDirectory, binaryURL: binary, installer: installer,
            ffmpegURL: ffmpegURL, denoURL: deno,
            quality: configuration.quality, channel: configuration.channel,
            allowHomebrewFallback: allowHomebrewFallback,
            updatesEnabled: configuration.updateBeforeRetry
        )
        try await configuration.apply(to: engine)
        return engine
    }

    /// 两个工具保持在同一目录，yt-dlp 可由 ffmpeg 文件路径找到 ffprobe。
    func resolveFFmpeg(progress: PreparationProgress = PreparationProgress()) async throws -> URL {
        let ffmpeg = try await installer.installedURL(for: .ffmpeg)
        let ffprobe = try await installer.installedURL(for: .ffprobe)
        if let ffmpeg, ffprobe != nil { return ffmpeg }
        if ffmpeg == nil, ffprobe == nil, allowHomebrewFallback,
           let fallback = homebrewLookup("ffmpeg"), let probe = homebrewLookup("ffprobe"),
           fallback.deletingLastPathComponent() == probe.deletingLastPathComponent() {
            return fallback
        }
        return try await withThrowingTaskGroup(of: (ManagedTool, URL).self) { group in
            if ffmpeg == nil {
                group.addTask { (.ffmpeg, try await self.install(.ffmpeg, progress: progress)) }
            }
            if ffprobe == nil {
                group.addTask { (.ffprobe, try await self.install(.ffprobe, progress: progress)) }
            }
            var binary = ffmpeg
            for try await (tool, url) in group where tool == .ffmpeg { binary = url }
            guard let binary else { throw EngineError.binaryNotFound }
            return binary
        }
    }

    private func resolve(_ tool: ManagedTool, homebrewName: String, progress: PreparationProgress) async throws -> URL {
        if let installed = try await installer.installedURL(for: tool) { return installed }
        if allowHomebrewFallback, let fallback = homebrewLookup(homebrewName) { return fallback }
        return try await install(tool, progress: progress)
    }

    private func install(_ tool: ManagedTool, progress: PreparationProgress) async throws -> URL {
        do {
            return try await installer.install(tool) { progress.report($0, for: tool) }
        } catch {
            progress.remove(tool)
            throw error
        }
    }

    nonisolated private static func homebrew(_ name: String) -> URL? {
        let url = URL(filePath: "/opt/homebrew/bin/" + name)
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
}
