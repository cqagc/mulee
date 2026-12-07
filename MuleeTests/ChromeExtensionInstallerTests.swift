import Foundation
import Testing
@testable import Mulee

@MainActor
struct ChromeExtensionInstallerTests {
    @Test func copiesBundledExtensionOnFirstInstall() throws {
        try withDirectories { installer in
            try writeExtension(to: installer.source, version: "1.0.0", script: "first")
            try installer.install()

            #expect(FileManager.default.contentsEqual(atPath: installer.source.path, andPath: installer.destination.path))
        }
    }

    @Test func leavesAnIdenticalInstallationInPlace() throws {
        try withDirectories { installer in
            try writeExtension(to: installer.source, version: "1.0.0", script: "first")
            try installer.install()
            let originalInode = try inode(at: installer.destination)

            try installer.install()

            #expect(try inode(at: installer.destination) == originalInode)
        }
    }

    @Test(arguments: ["1.1.0", "1.0.0"])
    func replacesInstalledDirectoryWhenContentsChange(version: String) throws {
        try withDirectories { installer in
            try writeExtension(to: installer.source, version: "1.0.0", script: "first")
            try installer.install()
            let originalInode = try inode(at: installer.destination)

            try writeExtension(to: installer.source, version: version, script: "later")
            try installer.install()

            let fileManager = FileManager.default
            #expect(try inode(at: installer.destination) != originalInode)
            #expect(fileManager.contentsEqual(atPath: installer.source.path, andPath: installer.destination.path))
            let siblings = try fileManager.contentsOfDirectory(atPath: installer.destination.deletingLastPathComponent().path)
            #expect(siblings == ["chrome"])
        }
    }

    @Test func throwsWhenTheBundledDirectoryIsMissing() throws {
        try withDirectories { installer in
            #expect(throws: ChromeExtensionInstaller.InstallError.missingSource) {
                try installer.install()
            }
            #expect(FileManager.default.fileExists(atPath: installer.destination.path) == false)
        }
    }

    private func withDirectories(_ test: (ChromeExtensionInstaller) throws -> Void) throws {
        let fileManager = FileManager.default
        let root = URL.temporaryDirectory.appending(path: "Mulee-chrome-install-\(UUID())", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: root) }
        let source = root.appending(path: "bundle/chrome", directoryHint: .isDirectory)
        let destination = root.appending(path: "BrowserExtensions/chrome", directoryHint: .isDirectory)
        try test(ChromeExtensionInstaller(source: source, destination: destination))
    }

    private func writeExtension(to directory: URL, version: String, script: String) throws {
        let assets = directory.appending(path: "assets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let manifest = #"{"manifest_version":3,"name":"Mulee","version":"\#(version)"}"#
        try Data(manifest.utf8).write(to: directory.appending(path: "manifest.json"))
        try Data(script.utf8).write(to: assets.appending(path: "background.js"))
    }

    private func inode(at directory: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        return try #require((attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
}
