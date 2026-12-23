import Foundation

/// Which CopyPasta this process is, and so whose data it may open.
///
/// Only the installed app (a release, or `./build.sh install`) opens the real folder in Application
/// Support. Everything built from a branch gets its own: CopyPasta Dev (`./build.sh run`),
/// .build/debug/CopyPasta, `swift test`. An unfinished change to the database can't be undone in
/// someone's history, and nothing backs that up.
enum AppIdentity {
    /// Info.plist's CFBundleIdentifier. Never change it: with another one, everybody's app would
    /// open an empty history.
    static let installed = "com.marclamy.copypasta"
    /// CopyPasta Dev's, set by build.sh: with its own, it also has its own settings and permissions.
    static let dev = "com.marclamy.copypasta.dev"

    /// Bundle.main isn't the app when its binary is started through a symlink (a `CopyPasta`
    /// command in PATH), so follow it. A bare binary has no identifier: it's a dev build.
    static let id = Bundle.main.bundleIdentifier
        ?? Bundle.main.executableURL.flatMap { binary in
            // CopyPasta.app/Contents/MacOS/CopyPasta
            Bundle(url: binary.resolvingSymlinksInPath().appendingPathComponent("../../..").standardized)?.bundleIdentifier
        }
        ?? dev

    /// CopyPasta Dev itself, which runs beside the installed app and mustn't get in its way.
    static let isDevApp = Bundle.main.bundleIdentifier == dev

    /// The one folder everything is saved in: history, images, log, API keys, dictations.
    static let dataFolder: URL = {
        if let folder = dataFolder(for: id, environment: ProcessInfo.processInfo.environment) { return folder }
        FileHandle.standardError.write(Data("error: COPYPASTA_DATA_DIR is the installed CopyPasta's folder. Only that app opens it.\n".utf8))
        exit(1)
    }()

    static let installedFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CopyPasta", isDirectory: true)

    /// Nil for a dev build that COPYPASTA_DATA_DIR sends to the installed app's folder.
    static func dataFolder(for id: String, environment: [String: String], installedFolder: URL = installedFolder) -> URL? {
        // Whatever COPYPASTA_DATA_DIR says: `open` passes on the variables of the shell it's run in.
        if id == installed { return installedFolder }
        guard let path = environment["COPYPASTA_DATA_DIR"], !path.isEmpty else {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("CopyPasta-\(UUID().uuidString)", isDirectory: true)
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        // Resolved, it's the same path through a symlink or in other capitals.
        let theirs = installedFolder.resolvingSymlinksInPath().path + "/"
        return (folder.resolvingSymlinksInPath().path + "/").hasPrefix(theirs) ? nil : folder
    }
}
