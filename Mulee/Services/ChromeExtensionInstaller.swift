import Foundation
import OSLog

struct ChromeExtensionInstaller {
    static let installedDirectory = URL.applicationSupportDirectory.appending(
        path: "Mulee/BrowserExtensions/chrome", directoryHint: .isDirectory
    )
    private static let logger = Logger(subsystem: "com.cqagc.mulee", category: "ChromeExtension")

    let source: URL
    let destination: URL

    static func bundled() throws -> Self {
        guard let resources = Bundle.main.resourceURL else { throw InstallError.missingSource }
        let source = resources.appending(path: "BrowserExtensions/chrome", directoryHint: .isDirectory)
        return Self(source: source, destination: installedDirectory)
    }

    static func updateInstalledCopy() {
        guard FileManager.default.fileExists(atPath: installedDirectory.path) else { return }
        do {
            try bundled().install()
        } catch {
            logger.error("Could not synchronize the installed Chrome extension: \(error.localizedDescription)")
        }
    }

    func install() throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw InstallError.missingSource
        }

        let alreadyInstalled = fileManager.fileExists(atPath: destination.path)
        // The recursive comparison includes manifest.json and assets changed without a version bump.
        if alreadyInstalled, fileManager.contentsEqual(atPath: source.path, andPath: destination.path) { return }

        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appending(path: ".chrome-\(UUID())", directoryHint: .isDirectory)
        defer {
            if fileManager.fileExists(atPath: staged.path) {
                do {
                    try fileManager.removeItem(at: staged)
                } catch {
                    Self.logger.error("Could not remove the temporary Chrome extension directory: \(error.localizedDescription)")
                }
            }
        }
        try fileManager.copyItem(at: source, to: staged)
        if alreadyInstalled {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staged, options: .usingNewMetadataOnly)
        } else {
            try fileManager.moveItem(at: staged, to: destination)
        }
    }

    enum InstallError: LocalizedError {
        case missingSource

        var errorDescription: String? {
            String(localized: "此构建未包含 Chrome 扩展。")
        }
    }
}
