import AVFoundation
import Foundation
import XCTest
@testable import CopyPasta

final class GeminiLiveTranscriptionServiceTests: XCTestCase {
    /// Opt in to two paid requests using generated speech only. This check deliberately
    /// has no access to the app's microphone, key store, or recording history.
    @MainActor
    func testGoogleLiveAndFileAPIsWithSyntheticSpeechWhenExplicitlyEnabled() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["COPYPASTA_GEMINI_TEST"] == "1",
              let key = environment["GEMINI_API_KEY"], !key.isEmpty else {
            throw XCTSkip("Set COPYPASTA_GEMINI_TEST=1 and GEMINI_API_KEY for the paid Gemini check.")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = [
            "-v", "Samantha", "-o", url.path, "--data-format=aac@16000", "--channels=1",
            "My name is Marc, and today I am testing dictation from the beginning to the very last word."
        ]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600))
        var previews: [String] = []
        let provider = DictationProvider.gemini
        let live = provider.makeLiveSession { previews.append($0) }
        defer { live.cancel() }
        try await live.start(apiKey: key, transcriptionContext: "", delay: .minimal, keywords: ["Marc"])
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            live.appendAudio(Data(bytes: buffer.int16ChannelData![0], count: Int(buffer.frameLength) * 2))
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(previews.isEmpty, "Speech should appear while recording")
        let result = try await live.finish()
        XCTAssertEqual(previews.last, result)
        let retry = try await provider.makeFileService().transcribe(
            apiKey: key, model: provider.defaultFileModel, transcriptionContext: nil, vocabulary: ["Marc"],
            audio: RecordedAudio(fileURL: url, format: "m4a", mimeType: "audio/mp4")
        )
        for text in [result, retry] {
            XCTAssertTrue(text.localizedCaseInsensitiveContains("my name"))
            XCTAssertTrue(text.localizedCaseInsensitiveContains("last word"))
        }
    }

    @MainActor
    func testOneLiveTurnSendsBufferedPCMAndPastesExactlyTheLastSnapshot() async throws {
        let socket = GeminiSocket()
        var previews: [String] = []
        let live = GeminiLiveTranscriptionService(model: "gemini-transcribe-live-1", makeSocket: { request in
            XCTAssertEqual(request.url?.host, "generativelanguage.googleapis.com")
            XCTAssertEqual(request.url?.scheme, "wss")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test")
            return socket
        }) { previews.append($0) }
        defer { live.cancel() }
        let first = Data(repeating: 1, count: 3_200)
        live.appendAudio(first)
        let start = Task {
            try await live.start(apiKey: "test", transcriptionContext: "", delay: .minimal, keywords: [" Marc ", "marc"])
        }
        try await waitUntil { !socket.events.isEmpty }
        XCTAssertEqual(socket.events.count, 1)
        let setup = try XCTUnwrap(socket.events[0]["setup"] as? NSDictionary)
        XCTAssertEqual(setup["model"] as? String, "models/gemini-transcribe-live-1")
        XCTAssertEqual(setup.value(forKeyPath: "generationConfig.responseModalities") as? [String], ["TEXT"])
        XCTAssertEqual(setup.value(forKeyPath: "realtimeInputConfig.automaticActivityDetection.disabled") as? Bool, true)
        XCTAssertEqual(setup.value(forKeyPath: "inputAudioTranscription.customVocabulary") as? [String], ["Marc"])
        XCTAssertEqual(setup.value(forKeyPath: "inputAudioTranscription.mode") as? String, "VERBATIM")
        socket.push(#"{"setupComplete":{}}"#)
        try await start.value
        try await waitUntil { socket.events.count >= 3 }
        XCTAssertNotNil(socket.events[1].value(forKeyPath: "realtimeInput.activityStart"))
        XCTAssertEqual(socket.events[2].value(forKeyPath: "realtimeInput.audio.mimeType") as? String, "audio/pcm;rate=16000")
        XCTAssertEqual(socket.events[2].value(forKeyPath: "realtimeInput.audio.data") as? String, first.base64EncodedString())
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"Hello Mark"}}}"#)
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"Hello Marc"}}}"#)
        try await waitUntil { live.currentTranscript == "Hello Marc" }
        XCTAssertEqual(previews, ["Hello Mark", "Hello Marc"])

        let tail = Data(repeating: 2, count: 80)
        live.appendAudio(tail)
        let finish = Task { try await live.finish() }
        try await waitUntil { socket.ended }
        XCTAssertEqual(socket.events[3].value(forKeyPath: "realtimeInput.audio.data") as? String, tail.base64EncodedString())
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"Hello Marc."}}}"#)
        // Dedicated transcription can send a final without a conversational turnComplete.
        let result = try await finish.value
        XCTAssertEqual(result, "Hello Marc.")
        XCTAssertEqual(previews.last, result)
        XCTAssertEqual(live.currentTranscript, result)
        XCTAssertTrue(socket.closed)
    }

    @MainActor
    func testEarlierFinalAndTurnCompleteCannotHideUnfinishedTail() async throws {
        let socket = GeminiSocket()
        socket.holdEnd = true
        let live = try await connected(socket)
        defer { live.cancel() }
        live.appendAudio(Data(repeating: 1, count: 3_200))
        live.appendAudio(Data(repeating: 1, count: 50))
        let finish = Task { try await live.finish() }
        try await waitUntil { socket.ended }
        // A previous segment may finalize while the last client write is still blocked.
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"First phrase."}}}"#)
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"La fin"}}}"#)
        try await waitUntil { live.currentTranscript == "First phrase. La fin" }
        socket.holdEnd = false
        try await waitUntil { socket.sentEnd }
        socket.push(#"{"serverContent":{"turnComplete":true}}"#)
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"La fin du"}}}"#)
        try await waitUntil { live.currentTranscript == "First phrase. La fin du" }
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"La fin du texte."}}}"#)
        let transcript = try await finish.value
        XCTAssertEqual(transcript, "First phrase. La fin du texte.")
    }

    @MainActor
    func testStopCollectsConsecutiveFinalsAndWaitsForALateInterimToFinish() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket)
        defer { live.cancel() }
        live.appendAudio(Data(repeating: 1, count: 3_200))
        let finish = Task { try await live.finish() }
        try await waitUntil { socket.sentEnd }
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"First phrase."}}}"#)
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"Deuxième phrase."}}}"#)
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"Last"}}}"#)
        try await Task.sleep(for: .milliseconds(150))
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"Last word."}}}"#)
        let result = try await finish.value
        XCTAssertEqual(result, "First phrase. Deuxième phrase. Last word.")
        XCTAssertEqual(live.currentTranscript, result)
    }

    @MainActor
    func testSessionExpiryWarningAllowsFinishingBeforeDeadline() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket)
        defer { live.cancel() }
        live.appendAudio(Data(repeating: 1, count: 3_200))
        let finish = Task { try await live.finish() }
        try await waitUntil { socket.ended }
        socket.push(#"{"goAway":{"timeLeft":"30s"}}"#)
        socket.push(#"{"serverContent":{"inputTranscription":{"text":"Done."}}}"#)
        let transcript = try await finish.value
        XCTAssertEqual(transcript, "Done.")
    }

    @MainActor
    func testExceedingTenMinutesFailsWithoutPastingAPrefix() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket)
        live.appendAudio(Data(repeating: 0, count: 600 * 32_000 + 2))
        do {
            _ = try await live.finish()
            XCTFail("An expired session needs a retry from the saved recording")
        } catch GeminiTranscriptionError.sessionExpired {}
        XCTAssertTrue(socket.closed)
        XCTAssertNotNil(live.failureMessage)
    }

    @MainActor
    func testMissingFinalTimesOutWithoutDeliveringOrErasingPreview() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket, timeout: .milliseconds(150))
        live.appendAudio(Data(repeating: 1, count: 3_200))
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"Still recording"}}}"#)
        try await waitUntil { live.currentTranscript == "Still recording" }
        do {
            _ = try await live.finish()
            XCTFail("An interim hypothesis cannot be used as a final")
        } catch RealtimeTranscriptionError.completionTimedOut {}
        XCTAssertTrue(socket.closed)
        XCTAssertNotNil(live.failureMessage)
        XCTAssertEqual(live.currentTranscript, "Still recording")
    }

    @MainActor
    func testServerFailureKeepsPartialAndDoesNotLeakDetails() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket)
        live.appendAudio(Data(repeating: 2, count: 3_200))
        socket.push(#"{"serverContent":{"interimInputTranscription":{"text":"Hello"}}}"#)
        socket.push(#"{"error":{"code":403,"message":"key=private-value"}}"#)
        try await waitUntil { socket.closed }
        do {
            _ = try await live.finish()
            XCTFail("Server failure should be recoverable from the saved audio")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("private-value"))
        }
        XCTAssertEqual(live.currentTranscript, "Hello")
    }

    @MainActor
    func testCancellationWhileWaitingForFinalClosesSocket() async throws {
        let socket = GeminiSocket()
        let live = try await connected(socket)
        live.appendAudio(Data(repeating: 1, count: 3_200))
        let task = Task { try await live.finish() }
        try await waitUntil { socket.ended }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled work must not produce text")
        } catch is CancellationError {}
        XCTAssertTrue(socket.closed)
    }

    @MainActor
    private func connected(_ socket: GeminiSocket, timeout: Duration = .seconds(2)) async throws -> GeminiLiveTranscriptionService {
        let live = GeminiLiveTranscriptionService(
            model: "gemini-transcribe-live-1", makeSocket: { _ in socket }, timeout: timeout
        ) { _ in }
        socket.push(#"{"setupComplete":{}}"#)
        try await live.start(apiKey: "test", transcriptionContext: "", delay: .minimal, keywords: [])
        return live
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for Gemini socket events")
        throw RealtimeTranscriptionError.connectionTimedOut
    }
}

@MainActor
private final class GeminiSocket: RealtimeWebSocketConnection {
    typealias Message = URLSessionWebSocketTask.Message
    private(set) var events: [NSDictionary] = []
    private(set) var closed = false
    var holdEnd = false
    private(set) var sentEnd = false
    var ended: Bool { events.last?.value(forKeyPath: "realtimeInput.activityEnd") != nil }
    private let input = AsyncStream<Message>.makeStream()
    private lazy var iterator = input.stream.makeAsyncIterator()

    func resume() {}
    func send(_ message: Message) async throws {
        guard case .string(let text) = message else { throw RealtimeTranscriptionError.invalidEvent }
        events.append(try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary))
        if ended {
            while holdEnd { try await Task.sleep(for: .milliseconds(1)) }
            sentEnd = true
        }
    }
    func receive() async throws -> Message {
        var cursor = iterator
        guard let next = await cursor.next() else { throw CancellationError() }
        iterator = cursor
        return next
    }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed = true
        input.continuation.finish()
    }
    func push(_ message: String) {
        input.continuation.yield(.data(Data(message.utf8)))
    }
}
