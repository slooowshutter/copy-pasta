import AppKit
import Foundation

private struct DeliveryOptions {
    let targetApplication: NSRunningApplication?
    let autoPaste: Bool
    let restoreClipboard: Bool
    /// Retried from its card in the panel: the card shows the progress and the transcript (⏎
    /// pastes it from there), so no Island, and nothing pasted or put on the clipboard.
    var inPanel = false
}

/// Owns the shortcut, one capture, and delivery. A live session can finish or leave
/// a recoverable recording. Only explicit Send/Retry or file mode can upload a file.
@MainActor
final class DictationController {
    private let appState = AppState()
    private let settings: SettingsStore
    private let permissions = PermissionsService()
    private let audioCapture: AudioCaptureService
    typealias LiveFactory = @MainActor (RecordingConfiguration, @escaping (String) -> Void) -> any LiveTranscriptionSession
    private let makeLiveSession: LiveFactory
    private let makeFileService: (DictationProvider) -> any RecordingTranscriptionService
    private let clipboard: ClipboardService
    private let screenshotCapture = ScreenshotCaptureService()
    private let recordingStore: RecordingStore
    private let microphonePermission: (() async throws -> Void)?
    private let historyStore: TranscriptHistoryStore
    private lazy var textInsertion = TextInsertionService(clipboard: clipboard)

    private var overlayController: OverlayWindowController?
    private var menuBarController: MenuBarController?

    /// The menu bar icon follows the dictation phase (set before `start()`).
    var onPhaseChange: ((DictationPhase) -> Void)?

    /// Dictation's section of CopyPasta's menu bar menu (empty before `start()`).
    var menuItems: [NSMenuItem] { menuBarController?.items ?? [] }

    /// Call from the host menu's `menuWillOpen`: refreshes recordings, history and checkmarks.
    func menuWillOpen(_ menu: NSMenu) { menuBarController?.menuWillOpen(menu) }

    private let recordingClock: () -> Date
    private var elapsedTimer: Timer?
    private var startedAt: Date?
    private var isStartingRecording = false
    private var hasDetectedMicrophoneSignal = false
    /// Either a speech-level meter reading or new words in the live transcript.
    private var lastSpeechAt: Date?
    private var isShowingMicrophoneWarning = false
    private var lastTranscript = ""
    private var targetApplication: NSRunningApplication?
    private var activeRecordingID: UUID?
    private var activeInputDevice: AudioInputDeviceInfo?
    private var realtimeSession: (any LiveTranscriptionSession)?
    private var realtimeStartTask: Task<Void, Never>?
    private var recordingConfiguration: RecordingConfiguration?
    private var liveCaptureContinuous = true
    private var savedCaptureContinuous = true
    private var liveFailure: String?
    private var nextMicrophoneRecoveryAt = Date.distantPast
    private var persistentMenuRefreshTask: Task<Void, Never>?

    private var processingTask: Task<Void, Never>?
    private var processingSessionID: UUID?
    private var activeOperationID: UUID?
    private var errorResetTask: Task<Void, Never>?
    private var recoverySessionID: UUID?

    init(
        settings: SettingsStore? = nil,
        recordingStore: RecordingStore? = nil,
        historyStore: TranscriptHistoryStore? = nil,
        audioCapture: AudioCaptureService? = nil,
        recordingClock: @escaping () -> Date = Date.init,
        microphonePermission: (() async throws -> Void)? = nil,
        clipboard: ClipboardService? = nil,
        makeLiveSession: @escaping LiveFactory = { $0.provider.makeLiveSession(languageHints: $0.languageHints, onSnapshot: $1) },
        makeFileService: @escaping (DictationProvider) -> any RecordingTranscriptionService = { $0.makeFileService() }
    ) {
        self.settings = settings ?? SettingsStore.shared
        self.recordingStore = recordingStore ?? RecordingStore()
        self.historyStore = historyStore ?? TranscriptHistoryStore()
        self.audioCapture = audioCapture ?? AudioCaptureService()
        self.recordingClock = recordingClock
        self.microphonePermission = microphonePermission
        self.clipboard = clipboard ?? ClipboardService()
        self.makeLiveSession = makeLiveSession
        self.makeFileService = makeFileService
    }

    func start() {
        configureOverlay()
        configureMenuBar()
        try? recordingStore.recoverInterruptedSessions()

        // No "Unsent recording found" alert at launch (SuperSamuel's): unsent and failed
        // recordings wait in the panel's Recordings tab.
        refreshPersistentMenus()
    }

    func shutdown() {
        errorResetTask?.cancel()
        activeOperationID = nil
        processingTask?.cancel()
        processingTask = nil

        if let processingSessionID {
            savePreview(processingSessionID)
            try? recordingStore.markReady(
                processingSessionID,
                message: "Processing stopped because CopyPasta quit."
            )
            self.processingSessionID = nil
        }

        preserveActiveRecording(
            message: "Recording saved because CopyPasta quit."
        )
        cancelActiveRealtimeTranscription()
        clearAttachedScreenshot()
    }

    private func configureOverlay() {
        let overlayController = OverlayWindowController(state: appState)
        overlayController.onStop = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleOverlayPrimaryAction()
            }
        }
        overlayController.onAttachScreenshot = { [weak self] in
            Task { @MainActor [weak self] in
                self?.captureScreenshot()
            }
        }
        overlayController.onClearScreenshot = { [weak self] in
            Task { @MainActor [weak self] in
                self?.clearAttachedScreenshot()
            }
        }
        overlayController.onRetry = { [weak self] in
            Task { @MainActor [weak self] in
                self?.retryRecoverableRecording()
            }
        }
        overlayController.onDelete = { [weak self] in
            Task { @MainActor [weak self] in
                self?.deleteRecoverableRecording()
            }
        }
        self.overlayController = overlayController
    }

    private func handleOverlayPrimaryAction() {
        if appState.phase == .idle {
            resetToIdle()
            return
        }
        if case .error = appState.phase {
            resetToIdle()
            return
        }
        if appState.phase == .recording {
            stopWithoutSending()
            return
        }

        toggleRecording()
    }

    /// The red button keeps audio and any live preview without finishing or pasting.
    func stopWithoutSending() {
        guard activeRecordingID != nil else { return }
        let message = recordingConfiguration?.live == true
            ? "Audio kept on this Mac. Send the recording for a new transcript when ready."
            : "Stopped without sending. Send it, or trash it."
        preserveActiveRecording(message: message, failed: false)
        resetToIdle()
    }

    private func configureMenuBar() {
        let menuBarController = MenuBarController(settings: settings)
        menuBarController.onToggleRecording = { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleRecording()
            }
        }
        menuBarController.onCopyLastTranscript = { [weak self] in
            Task { @MainActor [weak self] in
                self?.copyLastTranscript()
            }
        }
        menuBarController.onOpenAccessibilitySettings = { [weak self] in
            Task { @MainActor [weak self] in
                self?.openAccessibilitySettings()
            }
        }
        menuBarController.onMenuWillOpen = { [weak self] in
            self?.refreshPersistentMenus()
        }
        menuBarController.onSendPendingRecording = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.sendPendingRecording(id)
            }
        }
        menuBarController.onDeletePendingRecording = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.deletePendingRecording(id)
            }
        }
        menuBarController.onRevealPendingRecording = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.revealPendingRecording(id)
            }
        }
        menuBarController.onCopyHistoryTranscript = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.copyHistoryTranscript(id)
            }
        }
        menuBarController.onRevealHistoryTranscript = { [weak self] id in
            Task { @MainActor [weak self] in
                self?.revealHistoryTranscript(id)
            }
        }
        menuBarController.onClearTranscriptHistory = { [weak self] in
            Task { @MainActor [weak self] in
                self?.confirmAndClearTranscriptHistory()
            }
        }
        menuBarController.onPhaseChange = { [weak self] phase in
            self?.onPhaseChange?(phase)
        }
        self.menuBarController = menuBarController
    }

    /// The shortcut, the menu bar item, and the panel's ••• › Start Dictation.
    func toggleRecording() {
        switch appState.phase {
        case .idle, .error:
            Task { await startRecording() }
        case .recording:
            stopAndProcessRecording()
        case .transcribing:
            cancelProcessing()
        }
    }

    func startRecording() async {
        guard
            !isStartingRecording,
            activeRecordingID == nil,
            processingTask == nil
        else {
            return
        }

        isStartingRecording = true
        errorResetTask?.cancel()
        errorResetTask = nil
        defer { isStartingRecording = false }

        do {
            targetApplication = NSWorkspace.shared.frontmostApplication
            if let microphonePermission {
                try await microphonePermission()
            } else {
                try await permissions.ensureMicrophonePermission()
            }
            guard !Task.isCancelled, activeRecordingID == nil, processingTask == nil else { return }

            clearAttachedScreenshot()

            let configuration = RecordingConfiguration(settings: settings)
            recordingConfiguration = configuration
            liveCaptureContinuous = true
            savedCaptureContinuous = true
            liveFailure = nil
            let session = try recordingStore.createSession(
                transcriptionModel: configuration.model,
                vocabulary: configuration.vocabulary,
                liveTranscriptionModel: configuration.live ? configuration.provider.liveModel : nil,
                liveTranscriptionDelay: configuration.liveDelay,
                cleanup: configuration.cleanup
            )
            let chunkURL = try recordingStore.beginChunk(in: session.id)
            let liveKey = configuration.live ? configuration.provider.liveKey(in: settings) : ""
            if !liveKey.isEmpty {
                var lastPreview = ""
                realtimeSession = makeLiveSession(configuration) { [weak self] transcript in
                    guard let self, self.realtimeSession != nil,
                          self.activeRecordingID == session.id || self.processingSessionID == session.id
                    else { return }
                    // Quiet speech can be recognized below the meter threshold. A silent
                    // turn can also repeat the previous snapshot without any new speech.
                    let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, text != lastPreview else { return }
                    lastPreview = text
                    if self.activeRecordingID == session.id {
                        self.lastSpeechAt = self.recordingClock()
                    }
                    self.appState.setTranscriptPreview(fullText: text)
                }
            }

            do {
                let inputDevice: AudioInputDeviceInfo
                if let realtimeSession {
                    inputDevice = try audioCapture.start(
                        at: chunkURL, liveSampleRate: configuration.provider.sampleRate
                    ) { [weak realtimeSession] data in
                        realtimeSession?.appendAudio(data)
                    }
                } else {
                    inputDevice = try audioCapture.start(at: chunkURL)
                }
                try recordingStore.setInputDevice(
                    inputDevice,
                    for: session.id
                )
                activeInputDevice = inputDevice
            } catch {
                _ = audioCapture.stopIfNeeded()
                cancelActiveRealtimeTranscription()
                try? recordingStore.finishCurrentChunk(in: session.id, duration: audioCapture.recordedDuration)
                try? recordingStore.markFailed(session.id, message: error.localizedDescription)
                refreshPersistentMenus()
                throw error
            }

            recoverySessionID = nil
            activeRecordingID = session.id
            startedAt = recordingClock()
            lastSpeechAt = nil
            hasDetectedMicrophoneSignal = false
            isShowingMicrophoneWarning = false
            nextMicrophoneRecoveryAt = .distantPast
            startElapsedTimer()
            appState.resetForRecording(
                deviceName: activeInputDevice?.name ??
                    "System Default Microphone"
            )
            appState.supportsScreenContext = configuration.provider.supportsScreenContext
            overlayController?.show()
            menuBarController?.updateStatusTitle(for: .recording)
            if configuration.live {
                startLiveSession(configuration, apiKey: liveKey)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    func stopAndProcessRecording() {
        guard let sessionID = activeRecordingID, let configuration = recordingConfiguration else { return }

        if case .interrupted(let message) = audioCapture.checkHealth() {
            savedCaptureContinuous = false
            appState.captureStatusMessage = message
        }
        savePreview(sessionID)
        let pasteTarget = currentPasteTarget()
        do {
            try finishCurrentChunk(sessionID: sessionID)
            try recordingStore.prepareForProcessing(
                sessionID: sessionID,
                transcriptionModel: configuration.model,
                vocabulary: configuration.vocabulary,
                cleanup: configuration.cleanup,
                screenshotSourceURL: appState.attachedScreenshot?.fileURL
            )
        } catch {
            cancelActiveRealtimeTranscription()
            if case AudioCaptureError.emptyRecording = error,
               savedCaptureContinuous,
               let startedAt, recordingClock().timeIntervalSince(startedAt) < 0.15 {
                try? recordingStore.markReady(sessionID, message: "Recording was too short. The saved audio was kept.")
                activeRecordingID = nil
                resetToIdle()
                refreshPersistentMenus()
                return
            }
            try? recordingStore.markFailed(
                sessionID,
                message: error.localizedDescription
            )
            activeRecordingID = nil
            stopElapsedTimer()
            clearAttachedScreenshot()
            refreshPersistentMenus()
            recoverySessionID = sessionID
            showError(
                error.localizedDescription,
                recoverable: true
            )
            return
        }

        activeRecordingID = nil
        stopElapsedTimer()
        clearAttachedScreenshot()
        refreshPersistentMenus()

        processRecording(
            sessionID,
            configuration: configuration,
            delivery: DeliveryOptions(
                targetApplication: pasteTarget,
                autoPaste: settings.autoPaste,
                restoreClipboard: settings.restoreClipboard
            )
        )
    }

    private func finishCurrentChunk(sessionID: UUID) throws {
        var stopError: Error?
        if audioCapture.hasActiveRecording {
            do { _ = try audioCapture.stop() } catch { stopError = error }
            try recordingStore.finishCurrentChunk(
                in: sessionID,
                duration: audioCapture.recordedDuration
            )
        }
        // Stop drains the last microphone samples into both destinations before finish().
        if recordingConfiguration?.live == true && audioCapture.liveCaptureInterrupted {
            liveCaptureContinuous = false
        }
        try recordingStore.setCaptureContinuity(
            live: liveCaptureContinuous,
            saved: savedCaptureContinuous,
            for: sessionID
        )
        if let stopError { throw stopError }
    }

    private func startLiveSession(_ configuration: RecordingConfiguration, apiKey: String) {
        guard let service = realtimeSession else {
            liveInterrupted("Add your \(configuration.provider.title) API key in Settings.")
            return
        }
        guard !audioCapture.liveCaptureInterrupted else {
            liveInterrupted("Live audio unavailable.")
            return
        }
        appState.setProgressMessage("Listening…")
        realtimeStartTask = Task { @MainActor [weak self, weak service] in
            guard let service, !Task.isCancelled else { return }
            do {
                try await service.start(
                    apiKey: apiKey, transcriptionContext: "",
                    delay: configuration.delay, keywords: configuration.vocabulary
                )
            } catch {
                guard let self, self.realtimeSession === service, !Task.isCancelled else { return }
                self.liveInterrupted(error.localizedDescription)
            }
        }
    }

    private func savePreview(_ id: UUID) {
        if let realtimeSession {
            try? recordingStore.saveLivePartialTranscript(realtimeSession.currentTranscript, sessionID: id)
        }
    }

    private func liveInterrupted(_ reason: String) {
        guard liveFailure == nil else { return }
        liveCaptureContinuous = false
        liveFailure = reason
        if let activeRecordingID { savePreview(activeRecordingID) }
        cancelActiveRealtimeTranscription()
        appState.captureStatusMessage = "Live unavailable. Recording on this Mac for Retry."
    }

    private func cancelActiveRealtimeTranscription() {
        realtimeStartTask?.cancel()
        realtimeStartTask = nil
        realtimeSession?.cancel()
        realtimeSession = nil
    }

    /// `failed: false`: kept as unsent (you stopped it), not as an error.
    private func preserveActiveRecording(message: String, failed: Bool = true) {
        plog("dictation: preserving recording (\(activeRecordingID?.uuidString ?? "none active")): \(message)")
        guard let sessionID = activeRecordingID else {
            stopElapsedTimer()
            return
        }

        let configuration = recordingConfiguration ?? RecordingConfiguration(settings: settings)
        savePreview(sessionID)
        cancelActiveRealtimeTranscription()

        if audioCapture.hasActiveRecording {
            do {
                try finishCurrentChunk(sessionID: sessionID)
            } catch {
                plog("Could not finalize saved recording: \(error.localizedDescription)")
            }
        }

        do {
            try recordingStore.prepareForProcessing(
                sessionID: sessionID,
                transcriptionModel: configuration.model,
                vocabulary: configuration.vocabulary,
                cleanup: configuration.cleanup,
                screenshotSourceURL: appState.attachedScreenshot?.fileURL
            )
            try failed ? recordingStore.markFailed(sessionID, message: message)
                : recordingStore.markReady(sessionID, message: message)
        } catch {
            plog("Could not update saved recording metadata: \(error.localizedDescription)")
        }

        activeRecordingID = nil
        stopElapsedTimer()
        refreshPersistentMenus()
    }

    private func validateFileKeys(_ configuration: RecordingConfiguration) throws {
        if configuration.provider.fileKey(in: settings).isEmpty {
            throw configuration.provider.missingFileKeyError
        }
        if configuration.cleanup != nil && !settings.hasOpenRouterAPIKey {
            throw OpenRouterServiceError.missingAPIKey
        }
    }

    private func processRecording(
        _ sessionID: UUID, configuration: RecordingConfiguration, delivery: DeliveryOptions
    ) {
        guard processingTask == nil, activeRecordingID == nil else { return }
        do {
            if !configuration.live { try validateFileKeys(configuration) }
            try recordingStore.markProcessing(sessionID)
        } catch {
            cancelActiveRealtimeTranscription()
            processingFailed(sessionID, message: error.localizedDescription, inPanel: delivery.inPanel)
            return
        }

        let operationID = UUID()
        activeOperationID = operationID
        processingSessionID = sessionID
        appState.setPhase(.transcribing)
        if configuration.live {
            appState.processingStatusMessage = "Finishing live transcript…"
        } else {
            appState.setProgressMessage("Preparing saved recording…")
        }
        if !delivery.inPanel { overlayController?.show() }
        menuBarController?.updateStatusTitle(for: .transcribing)
        refreshPersistentMenus()

        processingTask = Task { [weak self] in
            await self?.process(
                sessionID: sessionID, configuration: configuration,
                delivery: delivery, operationID: operationID
            )
        }
    }

    private func finishLive(_ sessionID: UUID) async throws -> ProcessedRecording {
        guard liveCaptureContinuous, savedCaptureContinuous, let service = realtimeSession else {
            throw RecordingProcessingError.incompleteLiveCapture
        }
        // A short dictation can end before the connection has opened.
        await realtimeStartTask?.value
        try Task.checkCancellation()
        guard realtimeSession === service, service.failureMessage == nil else {
            throw RecordingProcessingError.incompleteLiveCapture
        }
        let text = try await service.finish()
        try Task.checkCancellation()
        appState.setTranscriptPreview(fullText: text)
        let processor = RecordingProcessor(recordingStore: recordingStore, historyStore: historyStore)
        return try await processor.finishLive(sessionID: sessionID, transcript: text)
    }

    private func process(
        sessionID: UUID, configuration: RecordingConfiguration,
        delivery: DeliveryOptions, operationID: UUID
    ) async {
        guard isCurrentOperation(operationID) else { return }
        do {
            let result: ProcessedRecording
            if configuration.live {
                result = try await finishLive(sessionID)
            } else {
                let processor = RecordingProcessor(
                    recordingStore: recordingStore, historyStore: historyStore,
                    transcriptionService: makeFileService(configuration.provider)
                )
                result = try await processor.process(
                    sessionID: sessionID, apiKey: configuration.provider.fileKey(in: settings),
                    cleanupAPIKey: configuration.cleanup == nil ? "" : settings.openRouterAPIKey
                ) { [weak self] progress in
                    guard self?.isCurrentOperation(operationID) == true else { return }
                    self?.showProcessingProgress(progress)
                }
            }

            try Task.checkCancellation()
            guard isCurrentOperation(operationID) else { return }
            cancelActiveRealtimeTranscription()
            completeOperation(
                transcript: result.transcript,
                captureWarning: result.captureWarning,
                delivery: delivery
            )
        } catch {
            guard isCurrentOperation(operationID) else { return }
            var message = error.localizedDescription
            if configuration.live {
                savePreview(sessionID)
                let reason = liveFailure ?? realtimeSession?.failureMessage ?? message
                message = "\(reason) Recording saved. Retry sends the audio for transcription."
                cancelActiveRealtimeTranscription()
            } else if case RecordingProcessingError.noSpeechDetected = error {
                try? recordingStore.markReady(sessionID, message: "No speech detected. The saved audio remains available.")
                resetToIdle()
                refreshPersistentMenus()
                return
            } else if isCancellation(error) {
                cancelProcessing()
                return
            }
            processingFailed(sessionID, message: message, inPanel: delivery.inPanel)
        }
    }

    private func processingFailed(_ sessionID: UUID, message: String, inPanel: Bool) {
        activeOperationID = nil
        processingTask = nil
        processingSessionID = nil
        try? recordingStore.markFailed(sessionID, message: message)
        if inPanel {
            resetToIdle()
        } else {
            recoverySessionID = sessionID
            showError(message, recoverable: true)
        }
        refreshPersistentMenus()
    }

    private func showProcessingProgress(
        _ progress: RecordingProcessingProgress
    ) {
        appState.setPhase(.transcribing)
        appState.processingStatusMessage = progress.stage == .cleaningUp ? "Cleaning up transcript..." : "Transcribing"
        appState.setProgressMessage(
            progress.stage == .cleaningUp ? "Cleaning up transcript..."
                : "Transcribing part \(progress.currentPart) of \(progress.totalParts)..."
        )
        if !progress.transcriptPreview.isEmpty {
            appState.setTranscriptPreview(fullText: progress.transcriptPreview)
        }
        menuBarController?.updateStatusTitle(for: .transcribing)
    }

    private func completeOperation(
        transcript: String,
        captureWarning: String?,
        delivery: DeliveryOptions
    ) {
        activeOperationID = nil
        processingTask = nil
        processingSessionID = nil
        targetApplication = nil
        lastTranscript = transcript
        appState.setTranscriptPreview(fullText: transcript)
        appState.captureStatusMessage = captureWarning
        appState.showsRecoveryActions = false

        if !delivery.inPanel {
            let canAutoPaste = delivery.autoPaste &&
                permissions.hasAccessibilityPermission(prompt: false)
            textInsertion.deliver(
                text: transcript,
                targetApplication: delivery.targetApplication,
                autoPaste: canAutoPaste,
                restoreClipboard: delivery.restoreClipboard
            )
        }

        appState.setPhase(.idle)
        appState.setElapsed(seconds: 0)
        if captureWarning != nil, !delivery.inPanel {
            overlayController?.show()
        } else {
            overlayController?.hide()
        }
        menuBarController?.updateStatusTitle(for: .idle)
        refreshPersistentMenus()
    }

    private func cancelProcessing() {
        let sessionID = processingSessionID
        activeOperationID = nil
        processingTask?.cancel()
        if let sessionID { savePreview(sessionID) }
        cancelActiveRealtimeTranscription()
        processingTask = nil
        processingSessionID = nil

        if let sessionID {
            try? recordingStore.markReady(
                sessionID,
                message: "Processing cancelled. The recording was kept."
            )
        }

        refreshPersistentMenus()
        resetToIdle()
    }

    private func retryRecoverableRecording() {
        guard let recoverySessionID else {
            return
        }

        self.recoverySessionID = nil
        appState.showsRecoveryActions = false
        resetToIdle()
        sendPendingRecording(recoverySessionID)
    }

    private func deleteRecoverableRecording() {
        guard let recoverySessionID else {
            return
        }
        deletePendingRecording(recoverySessionID)
    }

    /// False when it can't start now (dictating or transcribing something else).
    @discardableResult
    private func sendPendingRecording(
        _ sessionID: UUID,
        targetApplication: NSRunningApplication? = nil,
        inPanel: Bool = false
    ) -> Bool {
        guard !isStartingRecording, appState.phase == .idle || isErrorPhase else {
            return false
        }

        errorResetTask?.cancel()
        resetToIdle()
        let configuration = RecordingConfiguration(settings: settings, retry: true)
        do {
            try validateFileKeys(configuration)
            let saved = try recordingStore.load(sessionID)
            let resumesCleanup = configuration.cleanup != nil && saved.cleanup != nil
                && saved.resolvedTranscriptionModel == configuration.model && saved.transcriptSource != "live"
                && recordingStore.draftTranscript(sessionID: sessionID) != nil
            try recordingStore.prepareForProcessing(
                sessionID: sessionID,
                transcriptionModel: configuration.model,
                transcriptionContext: resumesCleanup ? (saved.resolvedTranscriptionContext ?? "") : "",
                vocabulary: resumesCleanup ? (saved.vocabulary ?? []) : configuration.vocabulary,
                forceRetranscription: !resumesCleanup,
                cleanup: configuration.cleanup,
                screenshotSourceURL: nil
            )
        } catch {
            processingFailed(sessionID, message: error.localizedDescription, inPanel: inPanel)
            return true
        }
        processRecording(
            sessionID, configuration: configuration,
            delivery: DeliveryOptions(
                targetApplication: targetApplication ?? currentPasteTarget(),
                autoPaste: settings.autoPaste,
                restoreClipboard: settings.restoreClipboard,
                inPanel: inPanel
            )
        )
        return true
    }

    private func deletePendingRecording(_ sessionID: UUID) {
        guard processingSessionID != sessionID, activeRecordingID != sessionID else {
            return
        }

        do {
            try recordingStore.trashSession(sessionID)
            refreshPersistentMenus()
            if recoverySessionID == sessionID, activeRecordingID == nil {
                resetToIdle()
            }
        } catch {
            if activeRecordingID != nil {
                appState.captureStatusMessage = "Could not move the older recording to Trash: \(error.localizedDescription)"
            } else {
                showError(error.localizedDescription)
            }
        }
    }

    private func revealPendingRecording(_ sessionID: UUID) {
        NSWorkspace.shared.activateFileViewerSelecting([
            recordingStore.directoryURL(for: sessionID)
        ])
    }

    private func copyHistoryTranscript(_ id: UUID) {
        do {
            guard let item = try historyStore.item(id: id) else {
                return
            }
            clipboard.setString(item.text)
            lastTranscript = item.text
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func revealHistoryTranscript(_ id: UUID) {
        guard let url = historyStore.artifactURL(for: id) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func confirmAndClearTranscriptHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear transcript history?"
        alert.informativeText =
            "This permanently deletes every archived recording, transcript, " +
            "and metadata file. Pending unsent recordings are not affected."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await historyStore.clear()
                lastTranscript = ""
                refreshPersistentMenus()
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    private func refreshPersistentMenus() {
        // Coalesce menu openings; the history store caches decoded entries and scans off-main.
        persistentMenuRefreshTask?.cancel()
        persistentMenuRefreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let history = try await historyStore.recent()
                try Task.checkCancellation()
                let pending = try recordingStore.summaries()
                let hiddenIDs = Set(
                    [activeRecordingID, processingSessionID].compactMap { $0 }
                )
                menuBarController?.updatePendingRecordings(
                    pending.filter { !hiddenIDs.contains($0.id) }
                )
                menuBarController?.updateTranscriptHistory(history)
                if lastTranscript.isEmpty, let mostRecent = history.first {
                    lastTranscript = mostRecent.text
                }
            } catch is CancellationError {
                return
            } catch {
                plog("Could not refresh saved data: \(error.localizedDescription)")
            }
        }
    }

    private var isErrorPhase: Bool {
        if case .error = appState.phase {
            return true
        }
        return false
    }

    private func resetToIdle() {
        activeOperationID = nil
        processingTask = nil
        processingSessionID = nil
        stopElapsedTimer()
        targetApplication = nil
        activeInputDevice = nil
        appState.recordingDeviceName = nil
        appState.captureStatusMessage = nil
        appState.liveInstructionsShortened = false
        recordingConfiguration = nil
        clearAttachedScreenshot()
        overlayController?.hide()
        appState.setProgressMessage("")
        appState.setPhase(.idle)
        appState.showsRecoveryActions = false
        recoverySessionID = nil
        appState.setElapsed(seconds: 0)
        menuBarController?.updateStatusTitle(for: .idle)
    }

    private func isCurrentOperation(_ operationID: UUID) -> Bool {
        activeOperationID == operationID
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }

        return (error as? URLError)?.code == .cancelled || Task.isCancelled
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(
            withTimeInterval: 0.1,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard
                    let self,
                    let startedAt = self.startedAt,
                    self.appState.phase == .recording
                else {
                    return
                }

                let now = self.recordingClock()
                self.appState.setElapsed(seconds: now.timeIntervalSince(startedAt))
                self.monitorCaptureHealth()
                let level = self.audioCapture.currentLevel()
                self.appState.pushLevel(level)
                self.updateMicrophoneSignalStatus(
                    level: level,
                    elapsed: self.appState.elapsedSeconds
                )
                self.stopForgottenRecordingIfNeeded(level: level, now: now)
            }
        }
    }

    private func monitorCaptureHealth() {
        guard let sessionID = activeRecordingID else { return }
        if let message = realtimeSession?.failureMessage {
            liveInterrupted(message)
        } else if realtimeSession != nil && audioCapture.liveCaptureInterrupted {
            liveInterrupted("Live audio was interrupted.")
        }

        guard Date() >= nextMicrophoneRecoveryAt else { return }
        let interruption: String
        if !audioCapture.hasActiveRecording {
            interruption = "The microphone is unavailable. Retrying capture..."
        } else if case .interrupted(let message) = audioCapture.checkHealth() {
            interruption = message
        } else {
            return
        }

        savedCaptureContinuous = false
        if realtimeSession != nil { liveInterrupted(interruption) }
        liveCaptureContinuous = false
        appState.captureStatusMessage = "\(interruption) The recorded parts will be kept."
        try? recordingStore.setCaptureContinuity(live: false, saved: false, for: sessionID)
        nextMicrophoneRecoveryAt = Date().addingTimeInterval(2)
        if audioCapture.hasActiveRecording {
            _ = audioCapture.stopIfNeeded()
            try? recordingStore.finishCurrentChunk(in: sessionID, duration: audioCapture.recordedDuration)
        }
        do {
            let url = try recordingStore.beginChunk(in: sessionID)
            let device = try audioCapture.start(at: url)
            try recordingStore.setInputDevice(device, for: sessionID)
            activeInputDevice = device
            appState.recordingDeviceName = device.name
        } catch {
            appState.captureStatusMessage = "Microphone capture interrupted. Recorded parts are safe. Retrying: \(error.localizedDescription)"
        }
    }

    private func updateMicrophoneSignalStatus(
        level: Float,
        elapsed: TimeInterval
    ) {
        if level >= 0.025 || lastSpeechAt != nil {
            hasDetectedMicrophoneSignal = true
            if isShowingMicrophoneWarning {
                isShowingMicrophoneWarning = false
                if liveCaptureContinuous && savedCaptureContinuous {
                    appState.captureStatusMessage = nil
                }
            }
            return
        }

        guard
            elapsed >= 5,
            !hasDetectedMicrophoneSignal,
            !isShowingMicrophoneWarning
        else {
            return
        }

        isShowingMicrophoneWarning = true
        guard appState.captureStatusMessage == nil else { return }
        appState.captureStatusMessage =
            "No recorded signal from \(activeInputDevice?.name ?? "the selected microphone") — check your input device."
    }

    // A recording nobody stopped kept the microphone on for 9.5 hours (Nov 2026: the
    // overlay was hidden behind the notch, and SuperSamuel had taken ⌥Space). Failsafe:
    // after 2 minutes without speech, or 30 minutes in all, stop and keep the audio
    // without uploading a file. The Island offers Retry or Trash.
    static let silenceLimit: TimeInterval = 120
    static let lengthLimit: TimeInterval = 30 * 60
    /// About -32 dB average. Also used when live transcription is off or unavailable.
    static let speechLevel: Float = 0.22

    private func stopForgottenRecordingIfNeeded(level: Float, now: Date) {
        guard appState.phase == .recording, let startedAt else { return }
        if level >= Self.speechLevel { lastSpeechAt = now }
        guard let reason = Self.forgottenRecordingReason(startedAt: startedAt, lastSpeechAt: lastSpeechAt, now: now)
        else { return }
        let sessionID = activeRecordingID
        preserveActiveRecording(message: reason)
        recoverySessionID = sessionID
        lastSpeechAt = nil
        showError(reason, recoverable: sessionID != nil)
    }

    /// Why a recording should stop by itself now, or nil while it's fine.
    static func forgottenRecordingReason(startedAt: Date, lastSpeechAt: Date?, now: Date) -> String? {
        let silent = now.timeIntervalSince(max(lastSpeechAt ?? startedAt, startedAt))
        if silent >= silenceLimit {
            return "Stopped after 2 minutes without speech. The recording is saved and wasn't sent: send it, or trash it."
        }
        if now.timeIntervalSince(startedAt) >= lengthLimit {
            return "Stopped at 30 minutes. The recording is saved and wasn't sent: send it, or trash it."
        }
        return nil
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        startedAt = nil
        hasDetectedMicrophoneSignal = false
        isShowingMicrophoneWarning = false
        activeInputDevice = nil
    }

    private func currentPasteTarget() -> NSRunningApplication? {
        let currentProcessIdentifier = ProcessInfo.processInfo.processIdentifier

        if let frontmostApplication = NSWorkspace.shared.frontmostApplication,
           frontmostApplication.processIdentifier != currentProcessIdentifier
        {
            return frontmostApplication
        }

        if let targetApplication,
           targetApplication.processIdentifier != currentProcessIdentifier
        {
            return targetApplication
        }

        return nil
    }

    private func copyLastTranscript() {
        let transcript = lastTranscript.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !transcript.isEmpty else {
            return
        }
        clipboard.setString(transcript)
    }

    private func openAccessibilitySettings() {
        _ = permissions.hasAccessibilityPermission(prompt: true)
        permissions.openAccessibilitySettings()
    }

    private func captureScreenshot() {
        guard appState.phase == .recording, appState.supportsScreenContext, !appState.isCapturingScreenshot else {
            return
        }

        appState.isCapturingScreenshot = true
        appState.screenshotStatusMessage = nil
        defer { appState.isCapturingScreenshot = false }

        do {
            try permissions.ensureScreenRecordingPermission(prompt: true)
        } catch {
            appState.screenshotStatusMessage =
                "\(error.localizedDescription) Enable it in System Settings, then retake."
            return
        }

        let currentProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        let candidates = [NSWorkspace.shared.frontmostApplication, targetApplication]
            .compactMap { $0 }
            .filter { $0.processIdentifier != currentProcessIdentifier }
            .reduce(into: [NSRunningApplication]()) { applications, application in
                if !applications.contains(where: {
                    $0.processIdentifier == application.processIdentifier
                }) {
                    applications.append(application)
                }
            }

        var lastError: Error?
        for application in candidates {
            do {
                let attachment = try screenshotCapture.captureWindow(for: application)
                let previousAttachment = appState.attachedScreenshot
                appState.attachedScreenshot = attachment
                screenshotCapture.remove(previousAttachment)
                updateRealtimeContext(for: attachment)
                return
            } catch {
                lastError = error
            }
        }

        appState.screenshotStatusMessage =
            lastError?.localizedDescription ?? "Could not attach a screenshot."
    }

    private func updateRealtimeContext(for attachment: AttachedScreenshot) {
        let attachmentID = attachment.id
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let visibleText = await ScreenshotContextExtractor.extractText(
                from: attachment.fileURL
            )
            guard
                self.activeRecordingID != nil,
                self.appState.attachedScreenshot?.id == attachmentID
            else {
                return
            }

            self.realtimeSession?.updateTranscriptionContext(visibleText.map { "Screenshot text:\n\($0)" } ?? "")
            self.appState.liveInstructionsShortened = self.realtimeSession?.usesShortenedInstructions ?? false
        }
    }

    private func clearAttachedScreenshot() {
        screenshotCapture.remove(appState.attachedScreenshot)
        appState.attachedScreenshot = nil
        appState.screenshotStatusMessage = nil
        appState.isCapturingScreenshot = false
        if activeRecordingID != nil {
            realtimeSession?.updateTranscriptionContext("")
        }
    }

    private func showError(
        _ message: String,
        recoverable: Bool = false
    ) {
        stopElapsedTimer()
        targetApplication = nil
        clearAttachedScreenshot()
        appState.setPhase(.error(message))
        if recoverable {
            appState.captureStatusMessage = message
            if let id = recoverySessionID,
               let partial = recordingStore.draftTranscript(sessionID: id)
                    ?? recordingStore.livePartialTranscript(sessionID: id) {
                appState.setTranscriptPreview(fullText: partial)
            }
        } else {
            appState.setProgressMessage(message)
        }
        appState.showsRecoveryActions = recoverable
        menuBarController?.updateStatusTitle(for: .error(message))
        overlayController?.show()

        errorResetTask?.cancel()
        guard !recoverable else {
            return
        }

        errorResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else {
                return
            }
            self?.resetToIdle()
        }
    }
}

// MARK: - The panel's Recordings tab

extension DictationController {
    /// The finished recordings, newest first, from Transcript History.
    /// ponytail: the latest 150 transcripts; page it if anyone wants to scroll further back.
    func archivedRecordingCards() async -> [RecordingCard] {
        let history = (try? await historyStore.recent(limit: 150)) ?? []
        return history.map { item -> RecordingCard in
            let meta = historyDetails(item.id)
            return RecordingCard(
                id: item.id, createdAt: item.createdAt, status: .transcribed, duration: meta.duration,
                text: item.text, audioBytes: meta.bytes, screenSource: meta.screen ? "Screen" : nil, archived: true
            )
        }
    }

    /// The recordings still in Recordings: live, transcribing, not sent, failed. A few
    /// small files, so quick: the panel shows these at once, before the history.
    func pendingRecordingCards() -> [RecordingCard] {
        let sessions = (try? recordingStore.pendingSessions()) ?? []
        let configuration = RecordingConfiguration(settings: settings, retry: true)
        let keyMissing = (try? validateFileKeys(configuration)) == nil
        return sessions.map { session -> RecordingCard in
            let summary = recordingStore.summary(for: session)
            let status: RecordingCard.Status
            switch session.status {
            case .recording where session.id == activeRecordingID: status = .recording
            case .processing where session.id == processingSessionID: status = .transcribing
            case .ready: status = .notSent
            default: status = .failed   // incl. recording/processing left over from a crash
            }
            // final || live: the live transcript stands in until there's a final one.
            let final = recordingStore.finalTranscript(sessionID: session.id)
                ?? recordingStore.draftTranscript(sessionID: session.id)
            let live = recordingStore.livePartialTranscript(sessionID: session.id)
            return RecordingCard(
                id: session.id, createdAt: session.createdAt, status: status,
                duration: status == .recording ? Date().timeIntervalSince(session.createdAt) : summary.estimatedDuration,
                text: final ?? live,
                textIsLive: final == nil && live != nil,
                message: status == .transcribing ? appState.processingStatusMessage
                    : session.lastError ?? (status == .notSent ? "Saved, not sent yet." : nil),
                audioBytes: summary.sizeBytes,
                screenSource: session.screenshotFilename == nil ? nil : "Screen",
                inputDevice: session.inputDevice?.name,
                keyMissing: (status == .failed || status == .notSent) && keyMissing,
                levels: status == .recording ? Array(appState.waveformSamples.suffix(34)) : []
            )
        }
    }

    /// A finished recording's length, size and screen context, read once: an archive never
    /// changes, and re-reading 150 files on every panel opening would hitch its slide.
    private static var historyDetailsCache: [UUID: (duration: TimeInterval, bytes: Int64, screen: Bool)] = [:]

    private func historyDetails(_ id: UUID) -> (duration: TimeInterval, bytes: Int64, screen: Bool) {
        if let cached = Self.historyDetailsCache[id] { return cached }
        let meta = try? historyStore.metadata(id: id)
        let audio = meta?.audio ?? []
        let details = (duration: audio.reduce(0) { $0 + ($1.durationSeconds ?? 0) },
                       bytes: audio.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) },
                       screen: meta?.workflow.usedScreenshotContext == true)
        Self.historyDetailsCache[id] = details
        return details
    }

    /// What the Island shows, for the Recordings tab's live card.
    var liveState: AppState { appState }

    /// A card's Retry / Send Audio: transcribes it again right in the card, panel open.
    /// False when it can't start now (dictating or transcribing something else).
    func retryInPanel(_ id: UUID) -> Bool { sendPendingRecording(id, inPanel: true) }

    /// A recognition mistake can be worth retrying even if the stream finished.
    /// Keep the original and let the user compare the two cards before pasting.
    func transcribeAgainInPanel(_ id: UUID) -> Bool {
        guard !isStartingRecording, appState.phase == .idle || isErrorPhase else { return false }
        let configuration = RecordingConfiguration(settings: settings, retry: true)
        do {
            try validateFileKeys(configuration)
            guard let metadata = try historyStore.metadata(id: id),
                  let folder = historyStore.artifactURL(for: id) else { throw RecordingStoreError.noAudio }
            let copyID = try recordingStore.copyAudioForTranscription(metadata, from: folder, configuration: configuration)
            errorResetTask?.cancel()
            resetToIdle()
            processRecording(
                copyID, configuration: configuration,
                delivery: DeliveryOptions(targetApplication: nil, autoPaste: false, restoreClipboard: false, inPanel: true)
            )
        } catch {
            showError(error.localizedDescription)
        }
        return true
    }

    func trashRecording(_ card: RecordingCard) {
        if card.archived {
            guard let url = historyStore.artifactURL(for: card.id) else { return }
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch { showError(error.localizedDescription) }
        } else {
            deletePendingRecording(card.id)
        }
    }

    /// The recording's audio, in order; empty when none is on disk (SuperSamuel's history
    /// can come over without its audio, see SuperSamuelImport.audioLimit).
    func audioFiles(for card: RecordingCard) -> [URL] {
        let urls: [URL]
        if card.archived {
            guard let folder = historyStore.artifactURL(for: card.id),
                  let meta = try? historyStore.metadata(id: card.id) else { return [] }
            urls = meta.audio.map { folder.appendingPathComponent($0.filename) }
        } else {
            guard let session = try? recordingStore.load(card.id) else { return [] }
            let folder = recordingStore.directoryURL(for: card.id)
            urls = session.chunks.map { folder.appendingPathComponent($0.filename) }
        }
        return urls.filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 }
    }

    func revealRecording(_ card: RecordingCard) {
        card.archived ? revealHistoryTranscript(card.id) : revealPendingRecording(card.id)
    }
}
