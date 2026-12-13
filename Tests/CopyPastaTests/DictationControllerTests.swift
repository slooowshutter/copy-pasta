import AVFoundation
import XCTest
@testable import CopyPasta

@MainActor
final class DictationControllerTests: XCTestCase {
    func testKeptRecordingDoesNotBlockStartingAnotherRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = TestSettings()
        defer {
            try? FileManager.default.removeItem(at: root)
            fixture.tearDown()
        }
        let settings = fixture.makeStore()
        settings.openRouterAPIKey = "test-key"
        settings.realtimeTranscriptionEnabled = false
        settings.cleanupEnabled = true
        let store = RecordingStore(rootDirectory: root)
        let kept = try store.createSession()
        let oldAudio = try store.beginChunk(in: kept.id)
        try Data([1, 2, 3]).write(to: oldAudio)
        try store.finishCurrentChunk(in: kept.id, duration: 1)
        try store.markReady(kept.id, message: "Kept for later")
        let capture = AudioCaptureService(makeRecorder: { RecoveryTestRecorder(url: $0) })
        var permissionRequests = 0
        let controller = DictationController(
            settings: settings,
            recordingStore: store,
            historyStore: TranscriptHistoryStore(rootDirectory: root),
            audioCapture: capture,
            microphonePermission: { permissionRequests += 1 }
        )
        defer { controller.shutdown() }

        await controller.startRecording()

        XCTAssertEqual(permissionRequests, 1)
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(try store.pendingSessions().count, 2)
        let active = try XCTUnwrap(store.pendingSessions().first { $0.id != kept.id })
        XCTAssertNil(active.resolvedTranscriptionContext)
        XCTAssertEqual(active.cleanup?.instructions, OpenRouterService.defaultCleanupInstruction)
        XCTAssertEqual(try store.load(kept.id).status, .ready)
        XCTAssertEqual(try Data(contentsOf: oldAudio), Data([1, 2, 3]))

        // An immediate Stop is harmless and preserves its file, then another start works.
        controller.stopAndProcessRecording()
        XCTAssertFalse(capture.hasActiveRecording)
        XCTAssertEqual(try store.pendingSessions().count, 2)
        await controller.startRecording()
        XCTAssertEqual(permissionRequests, 2)
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(try store.pendingSessions().count, 3)
    }

    /// The Island's red button: nothing transcribed or pasted, the audio kept as unsent.
    func testStopButtonKeepsRecordingWithoutSending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = TestSettings()
        defer {
            try? FileManager.default.removeItem(at: root)
            fixture.tearDown()
        }
        let settings = fixture.makeStore()
        settings.openRouterAPIKey = "test-key"
        settings.realtimeTranscriptionEnabled = false
        let store = RecordingStore(rootDirectory: root)
        let capture = AudioCaptureService(makeRecorder: { RecoveryTestRecorder(url: $0) })
        let controller = DictationController(
            settings: settings, recordingStore: store,
            historyStore: TranscriptHistoryStore(rootDirectory: root),
            audioCapture: capture, microphonePermission: {})
        defer { controller.shutdown() }

        await controller.startRecording()
        XCTAssertEqual(controller.liveState.phase, .recording)
        controller.stopWithoutSending()

        XCTAssertEqual(controller.liveState.phase, .idle)
        XCTAssertFalse(capture.hasActiveRecording)
        let kept = try XCTUnwrap(store.pendingSessions().first)
        XCTAssertEqual(kept.status, .ready)
        XCTAssertEqual(kept.lastError, "Stopped without sending. Send it, or trash it.")
    }

    /// A card's Retry runs in the panel: when it fails, the card says why. No Island error.
    func testRetryInPanelFailsInTheCardNotTheIsland() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = TestSettings()
        defer {
            try? FileManager.default.removeItem(at: root)
            fixture.tearDown()
        }
        let settings = fixture.makeStore()
        settings.dictationProvider = .openAI
        settings.openRouterAPIKey = "" // fails before anything is sent
        let store = RecordingStore(rootDirectory: root)
        let failed = try store.createSession()
        try Data([1, 2, 3]).write(to: try store.beginChunk(in: failed.id))
        try store.finishCurrentChunk(in: failed.id, duration: 1)
        try store.markFailed(failed.id, message: "The transcription service returned no text.")
        let controller = DictationController(
            settings: settings, recordingStore: store,
            historyStore: TranscriptHistoryStore(rootDirectory: root))

        XCTAssertTrue(controller.retryInPanel(failed.id))
        XCTAssertEqual(controller.liveState.phase, .idle)
        XCTAssertEqual(try store.load(failed.id).status, .failed)
        XCTAssertEqual(try store.load(failed.id).lastError, OpenRouterServiceError.missingAPIKey.localizedDescription)
    }
}

private final class RecoveryTestRecorder: AudioRecording {
    let url: URL
    var isRecording = false
    var currentTime: TimeInterval = 0
    var isMeteringEnabled = false
    var delegate: AVAudioRecorderDelegate?

    init(url: URL) { self.url = url }
    func record() -> Bool {
        try? Data([4, 5, 6]).write(to: url)
        isRecording = true
        return true
    }
    func stop() { isRecording = false }
    func updateMeters() {}
    func averagePower(forChannel channelNumber: Int) -> Float { -160 }
}
