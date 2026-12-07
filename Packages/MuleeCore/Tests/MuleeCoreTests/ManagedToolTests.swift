import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import MuleeCore

struct ManagedToolTests {
    @Test func checksumFormats() throws {
        let digest = String(repeating: "a", count: 64)
        #expect(try ManagedToolInstaller.checksum(in: "\(digest)  yt-dlp_macos\n", filename: "yt-dlp_macos") == digest)
        #expect(try ManagedToolInstaller.checksum(in: "\(digest.uppercased()) *deno.zip", filename: "deno.zip") == digest)
        #expect(try ManagedToolInstaller.checksum(in: digest, filename: "deno.zip") == digest)
        #expect(throws: EngineError.self) {
            try ManagedToolInstaller.checksum(in: "\(digest)  other", filename: "yt-dlp_macos")
        }
    }

    @Test func verifiedInstallAndAtomicReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://tools.invalid/tool"))
        let sums = try #require(URL(string: "https://tools.invalid/sums"))
        let tool = ManagedTool(name: "test-tool", downloadURL: url, checksumURL: sums)
        let oldData = Data("#!/bin/sh\necho version-one\n".utf8)
        let newData = Data("#!/bin/sh\necho version-two\n".utf8)
        let old = ManagedToolInstaller(directory: root) { source, destination in
            let bytes = source == url ? oldData : Self.sums(oldData)
            try bytes.write(to: destination)
        }
        let binary = try await old.install(tool)
        #expect(try Data(contentsOf: binary) == oldData)
        #expect(try await old.record(for: tool)?.version == "version-one")
        let heldOpen = try FileHandle(forReadingFrom: binary)
        defer { try? heldOpen.close() }
        let updated = ManagedToolInstaller(directory: root) { source, destination in
            try (source == url ? newData : Self.sums(newData)).write(to: destination)
        }
        #expect(try await updated.install(tool, force: true) == binary)
        #expect(try Data(contentsOf: binary) == newData)
        // 已打开的旧 inode 仍完整，路径指向新文件，证明是 rename 替换。
        #expect(try heldOpen.readToEnd() == oldData)
        #expect(try await updated.record(for: tool)?.version == "version-two")
        #expect(try await updated.installedURL(for: tool) == binary)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["test-tool", "test-tool.json"])
    }

    @Test func progressReportsArchiveBytesAndSkipsAlreadyInstalledTool() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-progress-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = ManagedTool.ytDlp()
        let payload = Data("#!/bin/sh\necho progress-fixture\n".utf8)
        let bytes = Int64(payload.count)
        let updates = Mutex<[ManagedToolInstaller.Progress]>([])
        let installer = ManagedToolInstaller(directory: root) { source, destination, report in
            if source == tool.downloadURL {
                report(10, nil)
                report(bytes, bytes)
                try payload.write(to: destination)
            } else {
                report(99, 99)
                try Self.sums(payload, filename: tool.downloadURL.lastPathComponent).write(to: destination)
            }
        }

        let installed = try await installer.install(tool) { update in
            updates.withLock { $0.append(update) }
        }
        let progress = updates.withLock { $0 }
        #expect(progress == [
            .downloading(receivedBytes: 0, totalBytes: nil),
            .downloading(receivedBytes: 10, totalBytes: nil),
            .downloading(receivedBytes: bytes, totalBytes: bytes),
            .verifying(downloadedBytes: bytes)
        ])

        let reused = try await installer.install(tool) { _ in
            Issue.record("已安装的工具不应报告下载进度")
        }
        #expect(reused == installed)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingOneWaiterKeepsSharedDownloadRunning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-shared-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = ManagedTool.ytDlp()
        let payload = Data("#!/bin/sh\necho shared-fixture\n".utf8)
        let archiveRequests = Mutex(0)
        let release = AsyncStream<Void>.makeStream()
        let firstProgress = AsyncStream<ManagedToolInstaller.Progress>.makeStream()
        let secondProgress = AsyncStream<ManagedToolInstaller.Progress>.makeStream()
        defer { release.continuation.finish() }
        let installer = ManagedToolInstaller(directory: root) { source, destination, report in
            if source == tool.downloadURL {
                archiveRequests.withLock { $0 += 1 }
                report(12, 35)
                for await _ in release.stream {}
                try Task.checkCancellation()
                try payload.write(to: destination)
            } else {
                try Self.sums(payload, filename: tool.downloadURL.lastPathComponent).write(to: destination)
            }
        }
        let first = Task {
            try await installer.install(tool) { firstProgress.continuation.yield($0) }
        }
        defer { first.cancel() }
        let active = ManagedToolInstaller.Progress.downloading(receivedBytes: 12, totalBytes: 35)
        var firstUpdates = firstProgress.stream.makeAsyncIterator()
        #expect(await firstUpdates.next() == .downloading(receivedBytes: 0, totalBytes: nil))
        try #require(await firstUpdates.next() == active)
        let second = Task {
            try await installer.install(tool) { secondProgress.continuation.yield($0) }
        }
        defer { second.cancel() }
        var secondUpdates = secondProgress.stream.makeAsyncIterator()
        try #require(await secondUpdates.next() == active)

        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        release.continuation.finish()
        #expect(try await second.value.lastPathComponent == tool.name)
        #expect(archiveRequests.withLock { $0 } == 1)
    }

    @Test func checksumFailurePreservesExistingTool() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-bad-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = ManagedTool.ytDlp()
        let payload = Data("#!/bin/sh\necho original\n".utf8)
        let valid = ManagedToolInstaller(directory: root) { source, destination in
            let data = source == tool.downloadURL ? payload : Self.sums(payload, filename: "yt-dlp_macos")
            try data.write(to: destination)
        }
        let binary = try await valid.install(tool)
        let record = try await valid.record(for: tool)
        let invalid = ManagedToolInstaller(directory: root) { source, destination in
            let data = source == tool.downloadURL ? Data("bad payload".utf8) : Self.sums(payload, filename: "yt-dlp_macos")
            try data.write(to: destination)
        }
        await #expect(throws: EngineError.self) { try await invalid.install(tool, force: true) }
        #expect(try Data(contentsOf: binary) == payload)
        #expect(try await valid.record(for: tool) == record)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".install-") })
        let empty = ManagedToolInstaller(directory: root.appendingPathComponent("empty")) { _, destination in
            try Data("invalid".utf8).write(to: destination)
        }
        await #expect(throws: EngineError.self) { try await empty.install(tool) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("empty/" + tool.name).path))
    }

    @Test func zipInstallsOnlyNamedExecutable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-zip-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("deno")
        try Data("#!/bin/sh\necho deno-test-version\n".utf8).write(to: executable)
        let archive = root.appendingPathComponent("deno.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-j", archive.path, executable.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(process.terminationStatus == 0)
        let bytes = try Data(contentsOf: archive)
        let tool = try ManagedTool(
            name: "deno", downloadURL: #require(URL(string: "https://tools.invalid/deno.zip")),
            checksumURL: #require(URL(string: "https://tools.invalid/deno.zip.sha256sum")),
            extraction: .zip(entry: "deno")
        )
        let installer = ManagedToolInstaller(directory: root.appendingPathComponent("bin")) { url, destination in
            try (url == tool.downloadURL ? bytes : Self.sums(bytes, filename: "deno.zip")).write(to: destination)
        }
        let binary = try await installer.install(tool)
        #expect(try Data(contentsOf: binary) == Data(contentsOf: executable))
        #expect(FileManager.default.isExecutableFile(atPath: binary.path))
        #expect(try await installer.record(for: tool)?.version == "deno-test-version")
    }

    @Test func ffmpegDefinitionsPinArm64ReleaseAndArchiveDigests() {
        for tool in [ManagedTool.ffmpeg, .ffprobe] {
            #expect(tool.downloadURL.host == "ffmpeg.martin-riedl.de")
            #expect(tool.downloadURL.path.contains("/macos/arm64/1789931890_9.0.2/"))
            #expect(tool.downloadURL.lastPathComponent == tool.name + ".zip")
            #expect(tool.checksumURL.lastPathComponent == tool.name + ".zip.sha256")
            #expect(tool.extraction == .zip(entry: tool.name))
            #expect(tool.versionArguments == ["-version"])
        }
        #expect(ManagedTool.ffmpeg.sha256 == "c8ed4c4e6978a03c485edbfe4e0a5dc2380f8a30bba5150531b31b094492d924")
        #expect(ManagedTool.ffprobe.sha256 == "fcbe839537485eaee7a7a8bc5cbc0f90d53617e80943e8a5b2e31cb851197ea6")
    }

    @Test func pinnedVideoToolsExtractTogetherAndRejectTamperedArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ManagedTool-video-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        for definition in [ManagedTool.ffmpeg, .ffprobe] {
            let executable = root.appendingPathComponent(definition.name)
            let payload = Data("#!/bin/sh\necho fixture-\(definition.name)-$1\n".utf8)
            try payload.write(to: executable)
            let archive = root.appendingPathComponent(definition.name + ".zip")
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.arguments = ["-j", archive.path, executable.path]
            zip.standardOutput = FileHandle.nullDevice
            zip.standardError = FileHandle.nullDevice
            try zip.run()
            while zip.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            try #require(zip.terminationStatus == 0)
            let bytes = try Data(contentsOf: archive)
            let digest = try ManagedToolInstaller.checksum(
                in: String(decoding: Self.sums(bytes), as: UTF8.self), filename: "tool"
            )
            let tool = ManagedTool(
                name: definition.name, downloadURL: definition.downloadURL, checksumURL: definition.checksumURL,
                extraction: definition.extraction, versionArguments: definition.versionArguments, sha256: digest
            )
            let installer = ManagedToolInstaller(directory: bin) { url, destination in
                // 固定摘要不下载远程校验文件。
                guard url == tool.downloadURL else { throw EngineError.invalidResponse("unexpected checksum download") }
                try bytes.write(to: destination)
            }
            let installed = try await installer.install(tool)
            #expect(installed.deletingLastPathComponent().path == bin.path)
            #expect(try Data(contentsOf: installed) == payload)
            #expect(try await installer.record(for: tool)?.version == "fixture-\(tool.name)--version")
            let bad = ManagedToolInstaller(directory: bin) { _, destination in
                try Data("tampered archive".utf8).write(to: destination)
            }
            await #expect(throws: EngineError.self) { try await bad.install(tool, force: true) }
            #expect(try Data(contentsOf: installed) == payload)
        }
        #expect(FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("ffmpeg").path))
        #expect(FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("ffprobe").path))
    }

    private static func sums(_ data: Data, filename: String = "tool") -> Data {
        let hex = SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
        return Data("\(hex)  \(filename)\n".utf8)
    }
}
