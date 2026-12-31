import AppKit
import Carbon.HIToolbox

@MainActor
final class PasteShortcuts {
    private let watcher: ClipboardWatcher
    private let clipboard: ClipboardService
    private var tap: CFMachPort?
    private var retry: Timer?

    private struct Paste {
        let original: ClipboardSnapshot
        let changeCount: Int
        let alreadySeen: Bool
    }
    private var pending: Paste?
    private var restoreTimer: Timer?

    init(watcher: ClipboardWatcher) {
        self.watcher = watcher
        clipboard = ClipboardService(pasteboard: watcher.pasteboard)
    }

    /// A global NSEvent monitor can race the app reading the clipboard. This tap
    /// runs before the app gets ⌘V, on the main run loop with the clipboard watcher.
    func setEnabled(_ enabled: Bool) {
        retry?.invalidate()
        retry = nil
        guard enabled else {
            if let tap { CFMachPortInvalidate(tap) }
            tap = nil
            restore()
            return
        }
        guard tap == nil else { return }
        guard Paster.isTrusted, let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: 1 << CGEventType.keyDown.rawValue,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                MainActor.assumeIsolated {
                    let shortcuts = Unmanaged<PasteShortcuts>.fromOpaque(context).takeUnretainedValue()
                    if type == .tapDisabledByTimeout, let tap = shortcuts.tap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    } else if type == .keyDown {
                        shortcuts.handle(event)
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            // Start working as soon as the user grants Accessibility.
            retry = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.setEnabled(true) }
            }
            return
        }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    /// The receiving app gets one ordinary ⌘V. Option asks for the original clipboard.
    func handle(_ event: CGEvent) {
        guard event.type == .keyDown, event.flags.contains(.maskCommand),
              event.flags.isDisjoint(with: [.maskShift, .maskControl, .maskSecondaryFn]),
              event.getIntegerValueField(.eventSourceUserData) != Paster.eventTag,
              !HotKey.isPaused, !watcher.isPaused else { return }
        let v = Paster.keyCodeForV()
        guard event.getIntegerValueField(.keyboardEventKeycode) == Int64(v) else { return }
        let formatted = event.flags.contains(.maskAlternate)
        if formatted, AppSettings.shared.shortcuts.values.contains(where: {
            $0.keyCode == v && $0.modifiers == UInt32(optionKey | cmdKey)
        }) { return } // The user assigned ⌥⌘V to opening the panel or dictation.

        let board = watcher.pasteboard
        let count = board.changeCount
        if let pending, pending.changeCount == count {
            if formatted {
                restore()
                event.flags = .maskCommand
            } else {
                scheduleRestore() // A second ⌘V before the first paste finished.
            }
            return
        }

        guard let types = board.types, !ClipboardWatcher.isPrivate(types),
              !types.contains(.fileURL), types.contains(.string),
              formatted || !Set(types).isDisjoint(with: [.rtf, .rtfd, .html, .URL]),
              let items = board.pasteboardItems, items.count == 1,
              let text = items[0].string(forType: .string),
              !text.trimmingCharacters(in: ClipboardWatcher.blank).isEmpty
        else { return }
        // Document apps include a picture of their rich text. A URL next to a
        // picture is a browser's Copy Image, which should stay an image.
        if !Set(types).isDisjoint(with: [.png, .tiff, .pdf]),
           ClipboardWatcher.isLink(text) || (!types.contains(.rtf) && !types.contains(.html)) { return }
        if formatted {
            event.flags = .maskCommand
            return
        }

        // Clipboard owners can supply data lazily. Leave the original alone if any
        // representation went missing or a new copy arrived while we read it.
        let original = clipboard.snapshot()
        guard let saved = original.items.first, items[0].types.allSatisfy(saved.types.contains),
              board.changeCount == count else { return }
        let alreadySeen = watcher.hasSeenCurrentChange
        clipboard.setString(text)
        pending = Paste(original: original, changeCount: board.changeCount, alreadySeen: alreadySeen)
        watcher.skipCurrentChange()
        scheduleRestore()
    }

    private func scheduleRestore() {
        restoreTimer?.invalidate()
        let timer = Timer(fire: Date(timeIntervalSinceNow: 0.35), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.restore() }
        }
        restoreTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func restore() {
        restoreTimer?.invalidate()
        restoreTimer = nil
        guard let paste = pending else { return }
        pending = nil
        // For a quick ⌘C, ⌘V between watcher ticks the original still needs capturing.
        if clipboard.restore(paste.original, ifUnchangedSince: paste.changeCount), paste.alreadySeen {
            watcher.skipCurrentChange()
        }
    }
}
