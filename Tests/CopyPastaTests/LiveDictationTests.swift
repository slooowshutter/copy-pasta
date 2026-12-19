import AppKit
import XCTest
@testable import CopyPasta

@MainActor
final class LiveDictationTests: XCTestCase {
    func testQuietLiveSpeechKeepsRecordingPastTwoMinutes() async throws {
        let run = try DictationRun(.openAI)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000, amplitude: 0.004)
        // The live recognizer can hear speech below the waveform's display range.
        try await run.advance(to: 119)
        run.stream.preview("Bonjour")
        try await run.advance(to: 120)
        XCTAssertEqual(run.controller.liveState.phase, .recording)
        XCTAssertNil(run.controller.liveState.captureStatusMessage)

        run.stream.preview("Bonjour Marc")
        try await run.advance(to: 239)
        XCTAssertEqual(run.controller.liveState.phase, .recording)
        XCTAssertFalse(run.controller.liveState.showsRecoveryActions)
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        XCTAssertEqual(run.board.string(forType: .string), "Bonjour Marc.")
        XCTAssertTrue(run.fileProviders.isEmpty)
    }

    func testBlankAndRepeatedPreviewsDoNotExtendSilenceLimit() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000, amplitude: 0)
        run.stream.preview("First phrase")
        try await run.advance(to: 119)
        run.stream.preview("  ")
        XCTAssertEqual(run.controller.liveState.transcriptText, "First phrase")
        run.stream.preview(" First phrase\n")
        try await run.advance(to: 120)

        let saved = try XCTUnwrap(run.store.pendingSessions().first)
        XCTAssertTrue(saved.lastError?.contains("2 minutes without speech") == true)
        XCTAssertTrue(run.controller.liveState.showsRecoveryActions)
        XCTAssertEqual(try run.store.audioChunks(for: saved).count, 1)
        XCTAssertFalse(run.stream.finished)
        XCTAssertTrue(run.fileProviders.isEmpty)
    }

    func testRedStopKeepsPreviewAndMakesFileUploadAnExplicitChoice() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.stream.preview("Keep this")
        run.controller.stopWithoutSending()
        let card = try XCTUnwrap(run.controller.pendingRecordingCards().first)
        XCTAssertEqual(card.status, .notSent)
        XCTAssertEqual(card.text, "Keep this")
        XCTAssertFalse(card.message?.contains("without sending") ?? true)
        XCTAssertTrue(run.fileProviders.isEmpty)
        XCTAssertFalse(run.stream.finished)
        XCTAssertNil(run.board.string(forType: .string))
        run.settings.geminiAPIKey = ""
        XCTAssertEqual(run.controller.pendingRecordingCards().first?.primary?.action, .addKey)
    }

    func testQuittingKeepsTheLastPreviewAndTheLocalAudio() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.stream.preview("Before quit")
        run.controller.shutdown()
        let saved = try XCTUnwrap(run.store.pendingSessions().first)
        XCTAssertEqual(run.store.livePartialTranscript(sessionID: saved.id), "Before quit")
        XCTAssertEqual(try run.store.audioChunks(for: saved).count, 1)
        XCTAssertTrue(run.fileProviders.isEmpty)
    }

    func testMissingGeminiKeyRecordsLocallyAndNeverSendsToAnotherProvider() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        run.settings.openAIAPIKey = "other-live"
        run.settings.openRouterAPIKey = "other-file"
        run.settings.geminiAPIKey = ""
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        let saved = try XCTUnwrap(run.store.pendingSessions().first)
        XCTAssertEqual(try run.store.audioChunks(for: saved).count, 1)
        XCTAssertTrue(try XCTUnwrap(run.controller.pendingRecordingCards().first).keyMissing)
        XCTAssertTrue(run.fileProviders.isEmpty)
        XCTAssertNil(run.stream.snapshot)
        XCTAssertNil(run.board.string(forType: .string))
        run.settings.geminiAPIKey = "new-key"
        XCTAssertTrue(run.controller.retryInPanel(saved.id))
        try await run.waitUntilSettled()
        let keys = await run.files.keys
        XCTAssertEqual(keys, ["new-key"])
        XCTAssertEqual(run.fileProviders, [.gemini])
    }

    func testTurningOffLiveUsesOnlyTheSelectedFileService() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        run.settings.realtimeTranscriptionEnabled = false
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        XCTAssertNil(run.stream.snapshot)
        XCTAssertEqual(run.fileProviders, [.gemini])
        XCTAssertEqual(run.board.string(forType: .string), "Marc via file.")
    }

    func testRequestingAnotherTranscriptKeepsTheOriginalAndDoesNotPasteTwice() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        let cards = await run.controller.archivedRecordingCards()
        let original = try XCTUnwrap(cards.first)
        let audio = try XCTUnwrap(run.controller.audioFiles(for: original).first)
        let originalBytes = try Data(contentsOf: audio)
        XCTAssertTrue(run.fileProviders.isEmpty)

        XCTAssertTrue(run.controller.transcribeAgainInPanel(original.id))
        try await run.waitUntilSettled()
        let comparison = await run.controller.archivedRecordingCards()
        XCTAssertEqual(comparison.count, 2)
        let alternate = try XCTUnwrap(comparison.first { $0.id != original.id })
        XCTAssertEqual(alternate.text, "Marc via file.")
        XCTAssertEqual(run.fileProviders, [.gemini])
        XCTAssertEqual(try run.history.metadata(id: original.id)?.text, "Bonjour Marc.")
        XCTAssertEqual(try Data(contentsOf: audio), originalBytes)
        XCTAssertEqual(run.board.string(forType: .string), "Bonjour Marc.")
    }

    func testFailedLiveKeepsPreviewAndAudioUntilExplicitGeminiRetry() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        run.settings.cleanupEnabled = true
        await run.controller.startRecording()
        let id = try XCTUnwrap(run.store.pendingSessions().first?.id)
        run.input.speak(frames: 24_000)
        run.stream.preview("Bonjour Mar")
        run.stream.finishError = RealtimeTranscriptionError.completionTimedOut
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()

        let failed = try run.store.load(id)
        XCTAssertEqual(failed.status, .failed)
        let chunk = try XCTUnwrap(run.store.audioChunks(for: failed).first?.1)
        XCTAssertGreaterThan(try Data(contentsOf: chunk.fileURL).count, 0)
        XCTAssertEqual(run.store.livePartialTranscript(sessionID: id), "Bonjour Mar")
        XCTAssertNil(run.board.string(forType: .string))
        XCTAssertNil(try run.history.metadata(id: id))
        let requests = await run.files.keys
        XCTAssertTrue(requests.isEmpty)
        let card = try XCTUnwrap(run.controller.pendingRecordingCards().first)
        XCTAssertTrue(card.textIsLive)
        XCTAssertFalse(card.keyMissing)
        XCTAssertTrue(run.controller.liveState.showsRecoveryActions)

        try run.settings.setPersonalDictionary(["Marc", "Biarritz"])
        XCTAssertTrue(run.controller.retryInPanel(id))
        try await run.waitUntilSettled()
        let retry = await (run.files.keys, run.files.models, run.files.terms)
        XCTAssertEqual(retry.0, ["google-key"])
        XCTAssertEqual(retry.1, ["gemini-transcribe-1"])
        XCTAssertEqual(retry.2, [["Marc", "Biarritz"]])
        let metadata = try XCTUnwrap(run.history.metadata(id: id))
        XCTAssertEqual(metadata.text, "Marc via file.")
        XCTAssertEqual(metadata.workflow.transcriptionModel, "gemini-transcribe-1")
        XCTAssertEqual(metadata.workflow.transcriptSource, "saved-audio")
        XCTAssertNil(metadata.workflow.cleanup)
        XCTAssertNil(run.board.string(forType: .string), "Retry in the panel leaves the clipboard intact")
    }

    func testCouldNotConnectAndSwitchingBeforeRetryUsesOnlyTheNewProvider() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        run.stream.startError = URLError(.notConnectedToInternet)
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        XCTAssertFalse(run.stream.finished)
        let id = try XCTUnwrap(run.store.pendingSessions().first?.id)
        XCTAssertEqual(try run.store.load(id).status, .failed)
        run.settings.dictationProvider = .openAI
        XCTAssertTrue(try XCTUnwrap(run.controller.pendingRecordingCards().first).keyMissing)
        run.settings.openRouterAPIKey = "router-key"
        run.settings.transcriptionModel = "custom/model"
        XCTAssertTrue(run.controller.retryInPanel(id))
        try await run.waitUntilSettled()
        let requests = await (run.files.keys, run.files.models)
        XCTAssertEqual(requests.0, ["router-key"])
        XCTAssertEqual(requests.1, ["custom/model"])
        XCTAssertEqual(run.fileProviders, [.openAI])
        XCTAssertNil(run.board.string(forType: .string))
    }

    func testInterruptedAudioBlocksLiveDeliveryEvenIfTheServiceHasText() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 12_000)
        run.input.speak(frames: 12_000, startingAt: 48_000)
        run.stream.preview("Before the gap")
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        let saved = try XCTUnwrap(run.store.pendingSessions().first)
        XCTAssertEqual(saved.status, .failed)
        XCTAssertFalse(run.stream.finished)
        XCTAssertNil(run.board.string(forType: .string))
        XCTAssertTrue(run.fileProviders.isEmpty)
    }

    func testEmptyLiveResultAndFailedRetryNeverPasteAPartial() async throws {
        let run = try DictationRun(.openAI)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.stream.preview("Incomplete")
        run.stream.result = "  "
        run.controller.stopAndProcessRecording()
        try await run.waitUntilSettled()
        let id = try XCTUnwrap(run.store.pendingSessions().first?.id)
        XCTAssertEqual(try run.store.load(id).status, .failed)
        XCTAssertTrue(run.fileProviders.isEmpty)
        run.settings.openRouterAPIKey = "router-key"
        await run.files.simulateFailure()
        XCTAssertTrue(run.controller.retryInPanel(id))
        try await run.waitUntilSettled()
        XCTAssertEqual(try run.store.load(id).status, .failed)
        XCTAssertEqual(run.store.livePartialTranscript(sessionID: id), "Incomplete")
        XCTAssertEqual(run.controller.liveState.phase, .idle)
        XCTAssertNil(run.board.string(forType: .string))
        XCTAssertNil(try run.history.metadata(id: id))
    }

    func testCancelFinishingLiveKeepsAudioAndDoesNotTriggerRetry() async throws {
        let run = try DictationRun(.gemini)
        defer { run.cleanUp() }
        await run.controller.startRecording()
        run.input.speak(frames: 24_000)
        run.stream.preview("Partial")
        run.controller.stopAndProcessRecording()
        run.controller.toggleRecording()
        await Task.yield()
        let saved = try XCTUnwrap(run.store.pendingSessions().first)
        XCTAssertEqual(saved.status, .ready)
        XCTAssertEqual(run.store.livePartialTranscript(sessionID: saved.id), "Partial")
        XCTAssertTrue(run.stream.cancelled)
        XCTAssertTrue(run.fileProviders.isEmpty)
        XCTAssertNil(run.board.string(forType: .string))
    }

    func testLiveResultIsThePreviewClipboardAndArchiveWithoutAnotherRequest() async throws {
        for provider in DictationProvider.allCases {
            let run = try DictationRun(provider)
            defer { run.cleanUp() }
            run.settings.cleanupEnabled = true
            run.settings.transcriptionDelay = .high
            run.settings.liveLanguageHints = .englishAndFrench
            await run.controller.startRecording()
            let id = try XCTUnwrap(run.store.pendingSessions().first?.id)
            run.input.speak(frames: 24_000)
            run.stream.preview("Bonjour Mar")
            XCTAssertEqual(run.controller.liveState.transcriptText, "Bonjour Mar")
            // Changing the selection while speaking must not reroute any samples.
            run.settings.dictationProvider = provider == .gemini ? .openAI : .gemini
            run.settings.transcriptionDelay = .minimal
            run.settings.liveLanguageHints = .automatic
            run.controller.stopAndProcessRecording()
            try await run.waitUntilSettled()

            XCTAssertEqual(run.stream.key, provider == .gemini ? "google-key" : "openai-key")
            XCTAssertEqual(run.stream.keywords, ["Marc", "CopyPasta"])
            XCTAssertEqual(run.stream.languageHints, provider == .openAI ? .englishAndFrench : .automatic)
            XCTAssertEqual(Double(run.stream.bytes), provider.sampleRate, accuracy: 10)
            XCTAssertTrue(run.stream.finished)
            XCTAssertEqual(run.controller.liveState.transcriptText, "Bonjour Marc.")
            XCTAssertEqual(run.board.string(forType: .string), "Bonjour Marc.")
            let metadata = try XCTUnwrap(run.history.metadata(id: id))
            XCTAssertEqual(metadata.text, "Bonjour Marc.")
            XCTAssertEqual(metadata.workflow.transcriptSource, "live")
            XCTAssertEqual(metadata.workflow.transcriptionModel, provider.liveModel)
            XCTAssertEqual(metadata.workflow.liveTranscriptionDelay, provider == .openAI ? "high" : nil)
            XCTAssertNil(metadata.workflow.cleanup)
            XCTAssertTrue(run.controller.pendingRecordingCards().isEmpty)
            let count = await run.files.keys.count
            XCTAssertEqual(count, 0)
        }
    }
}

@MainActor
private final class DictationRun {
    private let start = Date()
    private final class Clock { var elapsed: TimeInterval = 0 }
    private let clock = Clock()
    let fixture = TestSettings()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    let input = SampleInput()
    let stream = TestStream()
    let files = FileRequests()
    private let requests = FileProviders()
    var fileProviders: [DictationProvider] { requests.providers }
    private final class FileProviders { var providers: [DictationProvider] = [] }
    let settings: SettingsStore
    let store: RecordingStore
    let history: TranscriptHistoryStore
    let controller: DictationController

    init(_ provider: DictationProvider) throws {
        settings = fixture.makeStore()
        settings.dictationProvider = provider
        settings.autoPaste = false
        if provider == .gemini {
            settings.geminiAPIKey = "google-key"
        } else {
            settings.openAIAPIKey = "openai-key"
        }
        try settings.setPersonalDictionary(["Marc", "CopyPasta"])
        store = RecordingStore(rootDirectory: root)
        history = TranscriptHistoryStore(rootDirectory: root)
        controller = DictationController(
            settings: settings, recordingStore: store, historyStore: history,
            audioCapture: AudioCaptureService(
                makeRecorder: { [input] url in
                    try RealtimeAudioCaptureService(url: url, input: input, sampleRate: 16_000) { _ in }
                },
                makeLiveInput: { [input] in input }
            ),
            recordingClock: { [clock, start] in start.addingTimeInterval(clock.elapsed) },
            microphonePermission: {}, clipboard: ClipboardService(pasteboard: board),
            makeLiveSession: { [stream] configuration, snapshot in
                XCTAssertEqual(configuration.provider, provider)
                stream.languageHints = configuration.languageHints
                stream.snapshot = snapshot
                return stream
            },
            makeFileService: { [files, requests] provider in
                requests.providers.append(provider)
                return files
            }
        )
    }

    func advance(to seconds: TimeInterval) async throws {
        clock.elapsed = seconds
        for _ in 0..<100 {
            if controller.liveState.elapsedSeconds >= seconds { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Recording timer did not reach \(seconds) seconds")
    }

    func waitUntilSettled() async throws {
        for _ in 0..<200 {
            if controller.liveState.phase != .transcribing { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Processing did not finish")
    }

    func cleanUp() {
        controller.shutdown()
        fixture.tearDown()
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class TestStream: LiveTranscriptionSession {
    var snapshot: ((String) -> Void)?
    var currentTranscript = ""
    var failureMessage: String?
    var usesShortenedInstructions = false
    var key = ""
    var keywords = [String]()
    var languageHints: LiveLanguageHints?
    var bytes = 0
    var finished = false
    var cancelled = false
    var startError: Error?
    var finishError: Error?
    var result = "Bonjour Marc."

    func preview(_ text: String) {
        currentTranscript = text
        snapshot?(text)
    }

    func start(apiKey: String, transcriptionContext: String, delay: TranscriptionDelay, keywords: [String]) async throws {
        if let startError { throw startError }
        key = apiKey
        self.keywords = keywords
    }
    func appendAudio(_ data: Data) { bytes += data.count }
    func updateTranscriptionContext(_ context: String) {}
    func finish() async throws -> String {
        finished = true
        if let finishError { throw finishError }
        if let failureMessage { throw RealtimeTranscriptionError.serverError(failureMessage) }
        preview(result)
        return result
    }
    func cancel() { cancelled = true }
}

private actor FileRequests: RecordingTranscriptionService {
    var shouldFail = false
    func simulateFailure() { shouldFail = true }
    var keys = [String]()
    var models = [String]()
    var terms = [[String]]()
    func transcribe(
        apiKey: String, model: String, transcriptionContext: String?, vocabulary: [String], audio: RecordedAudio
    ) async throws -> String {
        keys.append(apiKey)
        models.append(model)
        terms.append(vocabulary)
        if shouldFail { throw URLError(.notConnectedToInternet) }
        return "Marc via file."
    }
}
