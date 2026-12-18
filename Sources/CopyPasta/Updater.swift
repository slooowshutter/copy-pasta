import AppKit
import Sparkle

/// Self-updates, through Sparkle. Once a day CopyPasta reads the appcast (Info.plist `SUFeedURL`,
/// a file attached to the latest GitHub release) and offers a newer version if there is one;
/// "Check for Updates…" checks right away. Sparkle installs an update only if it's signed with
/// the private key matching Info.plist's `SUPublicEDKey`, and newer means a higher
/// `CFBundleVersion` (the commit count, see build.sh).
///
/// Builds without a real `SUPublicEDKey` (such as `swift run`)
/// leave the updater off and "Check for Updates…" disabled: README › Releasing sets the key up.
@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    /// Called when `pendingVersion` changes, to retitle the menu item.
    var onChange: (@MainActor () -> Void)?

    private var updater: SPUUpdater?
    private lazy var driver = UpdateDriver(hostBundle: .main, delegate: self)
    var pendingVersion: String? { isEnabled ? driver.pendingVersion : nil }
    var isEnabled: Bool { updater != nil }
    var canCheckForUpdates: Bool { updater?.canCheckForUpdates ?? false }

    /// "Check for Updates…", or "Update to 1.2.0…" once a background check found that version.
    var menuTitle: String {
        pendingVersion.map { "Update to \($0)…" } ?? "Check for Updates…"
    }

    func start() {
        guard updater == nil, Self.isConfigured(.main) else { return }
        driver.onChange = { [weak self] in self?.onChange?() }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
        do {
            try updater.start()
            self.updater = updater
        } catch {
            NSLog("CopyPasta: the updater didn't start: \(error.localizedDescription)")
        }
    }

    /// Checks now and shows the result, or brings forward the update a background check found.
    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true) // a menu bar app: the window would open behind
        guard let updater else { return explainUpdatesOff() }
        updater.checkForUpdates()
    }

    /// The status menu disables "Check for Updates…" in builds that can't update, but the
    /// panel's ••• menu calls it regardless: say why nothing happens.
    private func explainUpdatesOff() {
        let alert = NSAlert()
        alert.messageText = "This copy of CopyPasta doesn't update itself"
        alert.informativeText = "It was built without the key that verifies updates. The latest version is on GitHub."
        alert.addButton(withTitle: "Open GitHub Releases")
        alert.addButton(withTitle: "OK")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "https://github.com/slooowshutter/copy-pasta/releases/latest") {
            NSWorkspace.shared.open(url)
        }
    }

    /// A feed URL and a well-formed EdDSA public key (base64 of 32 bytes). Without them Sparkle
    /// can't verify updates, and starting it would only fail.
    nonisolated static func isConfigured(_ bundle: Bundle) -> Bool {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: feed)?.scheme == "https",
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32
        else { return false }
        return true
    }

    /// Return true when the installer takes over instead of opening the drawer.
    func offerPendingUpdate() -> Bool {
        guard pendingVersion != nil else { return false }
        let previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        let installing = driver.offerPendingUpdate()
        if !installing { previousApp?.activate() }
        return installing
    }
}

extension Updater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}

/// Keep Sparkle's manual checks, download UI and installer. Only the scheduled
/// offer waits for the next drawer opening. Sparkle persists .skip for this build.
@MainActor
final class UpdateDriver: SPUStandardUserDriver {
    var onChange: (() -> Void)?
    private var pending: (item: SUAppcastItem, reply: (SPUUserUpdateChoice) -> Void)? {
        didSet { onChange?() }
    }
    var pendingVersion: String? { pending?.item.displayVersionString }

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard !state.userInitiated, !appcastItem.isInformationOnlyUpdate, !appcastItem.isCriticalUpdate else {
            super.showUpdateFound(with: appcastItem, state: state, reply: reply)
            return
        }
        pending = (appcastItem, reply)
    }

    @discardableResult
    func offerPendingUpdate(confirm: @MainActor (SUAppcastItem) -> Bool = UpdateDriver.confirmUpdate) -> Bool {
        guard let offer = pending else { return false }
        pending = nil
        let install = confirm(offer.item)
        offer.reply(install ? .install : .skip)
        return install
    }

    private static func confirmUpdate(item: SUAppcastItem) -> Bool {
        let alert = NSAlert()
        alert.messageText = "CopyPasta \(item.displayVersionString) is available"
        let notes = item.itemDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hint = "If you skip this version, we’ll ask again when a newer one is available."
        alert.informativeText = notes.isEmpty ? hint : "\(notes)\n\n\(hint)"
        alert.addButton(withTitle: "Update Now")
        alert.addButton(withTitle: "Skip This Version").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    override func showUpdateInFocus() {
        if pending != nil { offerPendingUpdate() }
        else { super.showUpdateInFocus() }
    }

    override func dismissUpdateInstallation() {
        pending = nil
        super.dismissUpdateInstallation()
    }
}
