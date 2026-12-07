import CryptoKit
import Foundation
import MuleeCore
import Synchronization
import Testing
@testable import Mulee

@Suite @MainActor struct VideoEngineTests {
    @Test func videoLinksRouteToVideoEngineAndKeepDetailsAcrossSnapshots() async throws {
        let model = AppModel(tasks: [])
        let http = FakeEngine()
        let video = FakeEngine(kind: .video)
        let coordinator = DownloadCoordinator(model: model, engines: [http, video])
        let configuration = VideoEngineConfiguration(quality: .best, danmaku: false)
        await coordinator.start(
            options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")),
            videoConfiguration: configuration
        )
        let links = LinkParser.parse("https://www.bilibili.com/video/BV1xx411c7XX\nhttps://www.youtube.com/watch?v=fixture")

        await coordinator.add(links: links, autoExtract: false)
        await video.setSnapshots([
            EngineTaskSnapshot(
                engineTaskID: "task-1", name: "示例视频.mp4", totalBytes: 100,
                receivedBytes: 100, downloadRate: 0, uploadRate: 0, status: .completed,
                connections: 0, savePath: nil, sourceURL: nil, errorMessage: nil
            )
        ])
        await coordinator.poll()

        #expect(await video.addedLinks == links)
        #expect(await http.addedLinks.isEmpty)
        let first = try #require(model.tasks.first)
        #expect(first.detail == .video(site: .bilibili, quality: "画质优先", danmakuToASS: false))
        #expect(first.status == .completed)
        #expect(first.completedAt != nil)
        await coordinator.stop()
    }

    @Test func restoredVideoUsesSourceSiteAndGlobalQuality() throws {
        let source = try #require(URL(string: "https://www.youtube.com/watch?v=fixture"))
        let snapshot = EngineTaskSnapshot(
            engineTaskID: "restored", name: "示例视频.mkv", totalBytes: nil,
            receivedBytes: 20, downloadRate: 0, uploadRate: 0, status: .postProcessing,
            connections: 0, savePath: nil, sourceURL: source, errorMessage: nil
        )

        let tasks = EngineSnapshotMerger.merge(
            tasks: [], snapshots: [.video: [snapshot]], now: .now,
            videoConfiguration: VideoEngineConfiguration(quality: .best)
        )

        let task = try #require(tasks.first)
        #expect(task.detail == .video(site: .youtube, quality: "画质优先", danmakuToASS: true))
        #expect(TaskPresentation(task: task).progressText.contains("合并音视频"))
    }

    @Test func settingsMapEveryVideoOptionAndPersistCaptions() throws {
        let temporaryDefaults = try TemporaryDefaults(prefix: "mulee.video-options.")
        defer { temporaryDefaults.clean() }
        let defaults = temporaryDefaults.defaults
        let settings = SettingsModel(defaults: defaults)
        #expect(VideoEngineConfiguration.configuration(from: settings) == VideoEngineConfiguration())
        settings.videoQuality = .best
        settings.ytDlpChannel = .nightly
        settings.updateBeforeRetry = false
        settings.danmakuToASS = false
        settings.ccSubtitles = false

        let configuration = VideoEngineConfiguration.configuration(from: settings)

        #expect(configuration == VideoEngineConfiguration(
            quality: .best, channel: .nightly, updateBeforeRetry: false,
            danmaku: false, closedCaptions: false
        ))
        #expect(SettingsModel(defaults: defaults).ccSubtitles == false)
    }

    @Test func videoStatusExplainsPreparationFailureAndMissingFFmpeg() {
        #expect(EngineStatusPresentation.videoTitle(for: .running) == "就绪")
        #expect(EngineStatusPresentation.videoTitle(for: .preparing) == "正在准备")
        #expect(EngineStatusPresentation.videoTitle(for: .failed("工具下载失败")) == "启动失败：工具下载失败")
        let missing = EngineStatusPresentation.videoReadyState(ffmpegURL: nil)
        #expect(missing == .missingFFmpeg)
        #expect(EngineStatusPresentation.videoTitle(for: missing) == "缺少 ffmpeg，音视频合并不可用")
        #expect(EngineStatusPresentation.videoReadyState(ffmpegURL: URL(filePath: "/opt/homebrew/bin/ffmpeg")) == .running)
    }

    @Test func httpFailureDoesNotBlockVideoRouting() async {
        let model = AppModel(tasks: [])
        let video = FakeEngine(kind: .video)
        let coordinator = DownloadCoordinator(model: model, engines: [FakeEngine(startError: .binaryNotFound), video])

        await coordinator.start(options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)

        #expect(await video.isRunning)
        #expect(model.engineStates[.video] == .running)
        #expect(model.tasks.first?.status == .queued)
        await coordinator.stop()
    }

    @Test func preparingTaskAppearsImmediatelyAndIsSubmittedWhenReady() async throws {
        let model = AppModel(tasks: [])
        let video = FakeEngine(kind: .video)
        let gate = VideoEnginePreparationGate()
        let coordinator = DownloadCoordinator(model: model, engines: [], videoEngineFactory: { _ in
            await gate.wait()
            return video
        })
        await coordinator.start(options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")))
        let links = LinkParser.parse("https://www.youtube.com/watch?v=fixture")
        let directory = URL(filePath: "/tmp/Mulee-custom-video")

        await coordinator.add(links: links, autoExtract: true, directory: directory)

        let task = try #require(model.tasks.first)
        #expect(task.status == .queued)
        #expect(task.engineTaskID == nil)
        #expect(task.postDownload.autoExtract)
        #expect(TaskPresentation(task: task).statusSubtitle == "正在准备视频工具")
        #expect(await video.addedLinks.isEmpty)
        gate.release()
        try await waitUntil { model.tasks.first?.engineTaskID != nil }
        #expect(model.tasks.first?.id == task.id)
        #expect(model.tasks.first?.engineTaskID == "task-1")
        #expect(await video.addedLinks == links)
        #expect(await video.directories == [directory])
        #expect(TaskPresentation(task: model.tasks[0]).statusSubtitle == "等待空位")
        await coordinator.stop()
    }

    @Test func preparationFailureMarksWaitingTasksFailed() async throws {
        let model = AppModel(tasks: [])
        let gate = VideoEnginePreparationGate()
        let coordinator = DownloadCoordinator(model: model, engines: [], videoEngineFactory: { _ in
            await gate.wait()
            throw EngineError.invalidResponse("工具下载失败")
        })
        await coordinator.start(options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)

        gate.release()
        try await waitUntil { model.tasks.first?.status == .failed }

        #expect(model.tasks.first?.engineTaskID == nil)
        #expect(model.tasks.first?.errorMessage?.contains("工具下载失败") == true)
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture2"), autoExtract: false)
        #expect(model.tasks.allSatisfy { $0.status == .failed })
        await coordinator.stop()
    }

    @Test func deletingDuringPreparationDoesNotSubmitToEngine() async throws {
        let model = AppModel(tasks: [])
        let video = FakeEngine(kind: .video)
        let gate = VideoEnginePreparationGate()
        let coordinator = DownloadCoordinator(model: model, engines: [], videoEngineFactory: { _ in
            await gate.wait()
            return video
        })
        await coordinator.start(options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)
        let id = try #require(model.tasks.first?.id)

        await coordinator.remove(id)
        gate.release()
        try await waitUntil { model.engineStates[.video] == .running }
        // stop 等待完整的准备及提交循环，确保没有迟到的 add。
        await coordinator.stop()

        #expect(model.activeTasks.isEmpty)
        #expect(model.tasks.first?.deletedAt != nil)
        #expect(await video.addedLinks.isEmpty)
    }

    @Test(arguments: [false, true]) func pausedPreparationWaitsForUserToResume(resumeWhilePreparing: Bool) async throws {
        let model = AppModel(tasks: [])
        let video = FakeEngine(kind: .video)
        let gate = VideoEnginePreparationGate()
        let coordinator = DownloadCoordinator(model: model, engines: [], videoEngineFactory: { _ in
            await gate.wait()
            return video
        })
        await coordinator.start(options: EngineOptions(downloadDirectory: URL(filePath: "/tmp/Mulee")))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)
        let id = try #require(model.tasks.first?.id)

        await coordinator.pause(id)
        if resumeWhilePreparing {
            await coordinator.resume(id)
            #expect(model.tasks.first?.status == .queued)
            #expect(await video.addedLinks.isEmpty)
        }
        gate.release()
        if resumeWhilePreparing {
            try await waitUntil { model.tasks.first?.engineTaskID != nil }
        } else {
            try await waitUntil { model.engineStates[.video] == .running }
            #expect(model.tasks.first?.status == .paused)
            #expect(await video.addedLinks.isEmpty)
            await coordinator.resume(id)
        }

        #expect(model.tasks.first?.engineTaskID == "task-1")
        #expect(model.tasks.first?.status == .queued)
        #expect(await video.addedLinks.count == 1)
        await coordinator.stop()
    }

    @Test func waitingHistorySurvivesExitAndBecomesRetryableFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(tasks: [])
        model.loadTaskHistory(from: TaskHistoryStore(directory: root))
        let gate = VideoEnginePreparationGate()
        let video = FakeEngine(kind: .video)
        let coordinator = DownloadCoordinator(model: model, engines: [], videoEngineFactory: { _ in
            await gate.wait()
            return video
        })
        await coordinator.start(options: EngineOptions(downloadDirectory: root))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)
        let original = try #require(model.tasks.first)
        model.flushTaskHistory()
        let stopping = Task { await coordinator.stop() }
        await Task.yield()
        gate.release()
        await stopping.value

        let restored = AppModel(tasks: [])
        restored.loadTaskHistory(from: TaskHistoryStore(directory: root))
        #expect(restored.tasks.first?.id == original.id)
        #expect(restored.tasks.first?.sourceLink == original.sourceLink)
        let restarted = DownloadCoordinator(model: restored, engines: [])
        await restarted.start(options: EngineOptions(downloadDirectory: root))

        #expect(restored.tasks.first?.status == .failed)
        #expect(restored.tasks.first?.errorMessage?.contains("可以重新下载") == true)
        await restarted.stop()
    }

    @Test func managedVideoEngineUsesBothInstalledTools() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try seedTools(["yt-dlp-stable", "deno", "ffmpeg", "ffprobe"], in: bin)
        let bootstrap = VideoEngineBootstrap(directory: root, allowHomebrewFallback: false)

        let progress = VideoEngineBootstrap.PreparationProgress()
        let engine = try await bootstrap.makeEngine(configuration: VideoEngineConfiguration(), progress: progress)
        #expect(progress.snapshot == nil)
        try await engine.start(options: EngineOptions(downloadDirectory: root.appendingPathComponent("downloads")))
        #expect(try await engine.snapshots().isEmpty)
        #expect(await bootstrap.ffmpegURL == bin.appendingPathComponent("ffmpeg"))
        #expect(await bootstrap.ffmpegPreparationError == nil)
        await engine.stop()
    }

    @Test func fatalVideoToolFailureCancelsAllParallelDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-parallel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let started = Mutex<Set<URL>>([])
        let cancelled = Mutex<Set<URL>>([])
        let failYtDlp = AsyncStream<Void>.makeStream()
        let required = ManagedTool.ytDlp().downloadURL
        let otherTools = Set([ManagedTool.deno, .ffmpeg, .ffprobe].map(\.downloadURL))
        let installer = ManagedToolInstaller(directory: root.appendingPathComponent("bin")) { url, _, report in
            report(30_000_000, 62_500_000)
            started.withLock { _ = $0.insert(url) }
            if url == required {
                for await _ in failYtDlp.stream {}
                throw EngineError.invalidResponse("yt-dlp fixture failure")
            }
            do {
                try await Task.sleep(for: .seconds(30))
                Issue.record("附属工具的下载应该取消")
            } catch is CancellationError {
                cancelled.withLock { _ = $0.insert(url) }
                throw CancellationError()
            }
        }
        let model = AppModel(tasks: [])
        let bootstrap = VideoEngineBootstrap(directory: root, allowHomebrewFallback: false, installer: installer)
        let coordinator = DownloadCoordinator(model: model, engines: [], videoBootstrap: bootstrap)
        await coordinator.start(options: EngineOptions(downloadDirectory: root))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)

        do {
            try await waitUntil { started.withLock { $0 } == otherTools.union([required]) }
            try await waitUntil { model.videoPreparationProgress?.receivedBytes == 120_000_000 }
            let progress = try #require(model.videoPreparationProgress)
            #expect(progress.totalBytes == 250_000_000)
            #expect(progress.downloadingTools == ["deno", "ffmpeg", "ffprobe", "yt-dlp-stable"])
            #expect(model.engineStates[.video] == .preparing)
            let task = try #require(model.tasks.first)
            #expect(TaskPresentation(task: task, videoPreparationProgress: progress).statusSubtitle ==
                    EngineStatusPresentation.videoTitle(for: .preparing, progress: progress))

            failYtDlp.continuation.finish()
            try await waitUntil {
                if case .failed = model.engineStates[.video] { return true }
                return false
            }
            #expect(cancelled.withLock { $0 } == otherTools)
            #expect(model.videoPreparationProgress == nil)
            #expect(model.tasks.first?.status == .failed)
            #expect(model.tasks.first?.errorMessage?.contains("yt-dlp fixture failure") == true)
        } catch {
            failYtDlp.continuation.finish()
            await coordinator.stop()
            throw error
        }
        await coordinator.stop()
    }

    @Test func videoPreparationTitlesAndWaitingRowUseCurrentProgress() throws {
        let progress = VideoEngineBootstrap.PreparationProgress()
        let ytDlp = ManagedTool.ytDlp()
        let received = TaskPresentation.bytes(120_000_000)
        let total = TaskPresentation.bytes(250_000_000)

        #expect(EngineStatusPresentation.videoTitle(for: .preparing, progress: progress.snapshot) == "正在准备")
        progress.report(.downloading(receivedBytes: 120_000_000, totalBytes: nil), for: ytDlp)
        #expect(EngineStatusPresentation.videoTitle(for: .preparing, progress: progress.snapshot) == "正在下载视频工具 \(received)")
        progress.report(.downloading(receivedBytes: 120_000_000, totalBytes: 250_000_000), for: ytDlp)
        let downloading = try #require(progress.snapshot)
        #expect(EngineStatusPresentation.videoTitle(for: .preparing, progress: downloading) == "正在下载视频工具 \(received) / \(total)")

        progress.report(.verifying(downloadedBytes: 250_000_000), for: ytDlp)
        let verifying = try #require(progress.snapshot)
        #expect(verifying.downloadingTools.isEmpty)
        #expect(EngineStatusPresentation.videoTitle(for: .preparing, progress: verifying) == "正在校验视频工具")
        #expect(EngineStatusPresentation.videoTitle(for: .running, progress: verifying) == "就绪")

        var task = try #require(MockData.tasks.first)
        task.kind = .video
        task.status = .queued
        task.engineTaskID = nil
        let downloadRow = TaskRowView(presentation: TaskPresentation(task: task, videoPreparationProgress: downloading))
        let verifyRow = TaskRowView(presentation: TaskPresentation(task: task, videoPreparationProgress: verifying))
        #expect(downloadRow != verifyRow)
        #expect(verifyRow.presentation.statusSubtitle == "正在校验视频工具")
    }

    /// ffmpeg 准备失败不拖垮视频引擎：照常启动并接收任务，只是状态提示不能合并音视频。
    @Test func missingFFmpegIsReportedOnlyAfterManagedInstallationFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-missing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try seedTools(["yt-dlp-stable", "deno"], in: bin)
        let gate = VideoEnginePreparationGate()
        let installer = ManagedToolInstaller(directory: bin) { url, _ in
            if url == ManagedTool.ffmpeg.downloadURL {
                await gate.wait()
            } else {
                try await Task.sleep(for: .seconds(30))
            }
            throw EngineError.invalidResponse("ffmpeg 下载失败")
        }
        let bootstrap = VideoEngineBootstrap(directory: root, allowHomebrewFallback: false, installer: installer)
        let model = AppModel(tasks: [])
        let coordinator = DownloadCoordinator(model: model, engines: [], videoBootstrap: bootstrap)
        await coordinator.start(options: EngineOptions(downloadDirectory: root))
        await coordinator.add(links: LinkParser.parse("https://www.youtube.com/watch?v=fixture"), autoExtract: false)

        #expect(model.engineStates[.video] == .preparing)
        #expect(model.tasks.first?.status == .queued)
        gate.release()
        try await waitUntil { model.engineStates[.video] == .missingFFmpeg }

        try await waitUntil { model.tasks.first?.engineTaskID != nil }
        #expect(model.tasks.first?.errorMessage?.contains("ffmpeg") != true)
        await coordinator.stop()
    }

    @Test func ffmpegResolutionPrefersManagedPairToHomebrew() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-order-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try seedTools(["ffmpeg", "ffprobe"], in: bin)
        let bootstrap = VideoEngineBootstrap(directory: root, allowHomebrewFallback: true, homebrewLookup: { name in
            URL(filePath: "/fixture/homebrew/" + name)
        })

        #expect(try await bootstrap.resolveFFmpeg() == bin.appendingPathComponent("ffmpeg"))
    }

    @Test func ffmpegResolutionUsesDebugHomebrewBeforeDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-brew-\(UUID())")
        let installer = ManagedToolInstaller(directory: root) { _, _ in
            throw EngineError.invalidResponse("不应下载")
        }
        let bootstrap = VideoEngineBootstrap(allowHomebrewFallback: true, installer: installer, homebrewLookup: { name in
            URL(filePath: "/fixture/homebrew/" + name)
        })

        #expect(try await bootstrap.resolveFFmpeg() == URL(filePath: "/fixture/homebrew/ffmpeg"))
    }

    @Test func ffmpegResolutionDownloadsWhenHomebrewIsDisabledOrMissing() async throws {
        for allowFallback in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-download-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let pair = AsyncStream<URL>.makeStream()
            let installer = ManagedToolInstaller(directory: root) { url, _ in
                pair.continuation.yield(url)
                pair.continuation.finish()
                throw EngineError.invalidResponse("fixture download failure")
            }
            let bootstrap = VideoEngineBootstrap(
                allowHomebrewFallback: allowFallback, installer: installer,
                homebrewLookup: { name in allowFallback ? nil : URL(filePath: "/fixture/homebrew/" + name) }
            )

            await #expect(throws: EngineError.self) { try await bootstrap.resolveFFmpeg() }
            var iterator = pair.stream.makeAsyncIterator()
            let first = await iterator.next()
            #expect(first == ManagedTool.ffmpeg.downloadURL || first == ManagedTool.ffprobe.downloadURL)
        }
    }

    @Test func incompleteManagedPairInstallsProbeInSameDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mulee-video-probe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try seedTools(["ffmpeg"], in: root)
        let pair = AsyncStream<URL>.makeStream()
        let installer = ManagedToolInstaller(directory: root) { url, _ in
            pair.continuation.yield(url)
            pair.continuation.finish()
            throw EngineError.invalidResponse("fixture download failure")
        }
        let bootstrap = VideoEngineBootstrap(allowHomebrewFallback: true, installer: installer, homebrewLookup: { name in
            URL(filePath: "/fixture/homebrew/" + name)
        })

        await #expect(throws: EngineError.self) { try await bootstrap.resolveFFmpeg() }
        var iterator = pair.stream.makeAsyncIterator()
        #expect(await iterator.next() == ManagedTool.ffprobe.downloadURL)
    }

    private func seedTools(_ names: [String], in bin: URL) throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let binary = Data("#!/bin/sh\nexit 0\n".utf8)
        let digest = SHA256.hash(data: binary).map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
        for name in names {
            let file = bin.appendingPathComponent(name)
            try binary.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            let record: [String: Any] = ["version": "fixture", "updatedAt": 0, "sha256": digest]
            try JSONSerialization.data(withJSONObject: record).write(to: bin.appendingPathComponent(name + ".json"))
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
