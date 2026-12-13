import Foundation

/// One shortcut press starts one manual speech turn. Only a final input transcription
/// after activityEnd can authorize delivery. The transcription endpoint can omit turnComplete.
@MainActor
final class GeminiLiveTranscriptionService: LiveTranscriptionSession {
    private enum Phase { case idle, connecting, streaming, draining, awaitingFinal, closed }
    private static let endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    private static let chunkBytes = 3_200 // 100 ms of 16 kHz mono PCM16.
    private let model: String
    private let makeSocket: (URLRequest) -> any RealtimeWebSocketConnection
    private let onSnapshot: (String) -> Void
    private let timeout: Duration
    private var socket: (any RealtimeWebSocketConnection)?
    private var receiver: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var phase: Phase = .idle
    private var failure: Error?
    private var receivedExpiryWarning = false
    private var committed = ""
    private var lastFinalAt: ContinuousClock.Instant?
    private(set) var currentTranscript = ""
    var failureMessage: String? { failure?.localizedDescription }

    // Queue at most 12 seconds while connecting or backpressured. A dropped chunk
    // invalidates this stream instead of silently omitting words.
    private let audio = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(120))
    private var remainder = Data()
    private var byteCount = 0

    init(
        model: String,
        urlSession: URLSession = .shared,
        makeSocket: ((URLRequest) -> any RealtimeWebSocketConnection)? = nil,
        timeout: Duration = .seconds(10),
        onSnapshot: @escaping (String) -> Void
    ) {
        self.model = model
        self.makeSocket = makeSocket ?? { urlSession.webSocketTask(with: $0) }
        self.timeout = timeout
        self.onSnapshot = onSnapshot
    }

    // Gemini receives dictionary terms at setup and has no free-form prompt update.
    var usesShortenedInstructions: Bool { false }
    func updateTranscriptionContext(_ context: String) {}

    func start(
        apiKey: String, transcriptionContext: String, delay: TranscriptionDelay, keywords: [String]
    ) async throws {
        guard phase == .idle else {
            if let failure { throw failure }
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
            let request = try GeminiTranscription.request(to: Self.endpoint, apiKey: apiKey)
            let setup = try Self.message(["setup": [
                "model": "models/\(model)",
                "generationConfig": ["responseModalities": ["TEXT"]],
                "inputAudioTranscription": try GeminiTranscription.configuration(vocabulary: keywords),
                "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]]
            ]])
            phase = .connecting
            let socket = makeSocket(request)
            self.socket = socket
            socket.resume()
            receiver = Task { [weak self] in
                do {
                    try await socket.send(setup)
                    while !Task.isCancelled {
                        let event = try await socket.receive()
                        guard let self, self.phase != .closed else { return }
                        try self.receive(event)
                    }
                } catch {
                    self?.fail(error as? GeminiTranscriptionError ?? .connectionFailed)
                }
            }
            try await waitForSetup()
        } catch {
            fail(error)
            throw error
        }
    }

    func appendAudio(_ data: Data) {
        guard phase == .idle || phase == .connecting || phase == .streaming else { return }
        byteCount += data.count
        guard byteCount <= 600 * 32_000 else { return fail(GeminiTranscriptionError.sessionExpired) }
        remainder.append(data)
        while remainder.count >= Self.chunkBytes {
            guard enqueue(remainder.prefix(Self.chunkBytes)) else { return }
            remainder.removeFirst(Self.chunkBytes)
        }
    }

    func finish() async throws -> String {
        defer { cancel() }
        try await waitForSetup()
        guard phase == .streaming else { throw CancellationError() }
        guard byteCount > 0 else { throw RealtimeTranscriptionError.noSpeechDetected }
        phase = .draining
        if !remainder.isEmpty { _ = enqueue(remainder) }
        audio.continuation.finish()
        // Google sends segment transcripts independently of turnComplete. Allow one
        // audio chunk's time for adjacent finals to arrive. Any new interim revokes
        // readiness until its own final arrives, subject to the same overall timeout.
        try await wait(until: {
            guard let lastFinalAt else { return false }
            return ContinuousClock.now - lastFinalAt >= .milliseconds(100)
        }, timeoutError: RealtimeTranscriptionError.completionTimedOut)
        return currentTranscript
    }

    func cancel() {
        guard phase != .closed else { return }
        phase = .closed
        sender?.cancel()
        receiver?.cancel()
        audio.continuation.finish()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        sender = nil
        receiver = nil
    }

    private func fail(_ error: Error) {
        guard phase != .closed else { return }
        if receivedExpiryWarning, case GeminiTranscriptionError.connectionFailed = error {
            failure = GeminiTranscriptionError.sessionExpired
        } else {
            failure = error
        }
        cancel()
    }

    private func waitForSetup() async throws {
        try await wait(until: { phase != .idle && phase != .connecting },
                       timeoutError: RealtimeTranscriptionError.connectionTimedOut)
    }

    private func wait(until ready: () -> Bool, timeoutError: Error) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            if let failure { throw failure }
            if phase == .closed { throw CancellationError() }
            if ready() { return }
            if ContinuousClock.now >= deadline {
                fail(timeoutError)
                throw timeoutError
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func message(_ event: [String: Any]) throws -> URLSessionWebSocketTask.Message {
        let json = try JSONSerialization.data(withJSONObject: event, options: .withoutEscapingSlashes)
        return .string(String(decoding: json, as: UTF8.self))
    }

    private func enqueue(_ chunk: Data) -> Bool {
        guard case .enqueued = audio.continuation.yield(chunk) else {
            fail(GeminiTranscriptionError.bufferedAudioLimit)
            return false
        }
        return true
    }

    private func beginSending() {
        guard let socket, phase == .connecting else { return }
        phase = .streaming
        sender = Task { [weak self, stream = audio.stream] in
            do {
                try await socket.send(Self.message(["realtimeInput": ["activityStart": [:]]]))
                for await chunk in stream {
                    try Task.checkCancellation()
                    try await socket.send(Self.message(["realtimeInput": ["audio": [
                        "data": chunk.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"
                    ]]]))
                }
                try Task.checkCancellation()
                try await socket.send(Self.message(["realtimeInput": ["activityEnd": [:]]]))
                // A pause earlier in the recording can finalize while this write is in flight.
                guard self?.phase == .draining else { return }
                self?.phase = .awaitingFinal
            } catch {
                self?.fail(GeminiTranscriptionError.connectionFailed)
            }
        }
    }

    private func receive(_ event: URLSessionWebSocketTask.Message) throws {
        let data: Data
        switch event {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: throw GeminiTranscriptionError.invalidResponse
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GeminiTranscriptionError.invalidResponse
        }
        if payload["error"] != nil { throw GeminiTranscriptionError.connectionFailed }
        // GoAway is an advance warning. The current utterance can still finish.
        if payload["goAway"] != nil { receivedExpiryWarning = true }
        if payload["setupComplete"] != nil { beginSending() }
        guard let content = payload["serverContent"] as? [String: Any] else { return }
        if content["interrupted"] as? Bool == true { throw GeminiTranscriptionError.incomplete }
        let final = content["inputTranscription"] as? [String: Any]
        let interim = content["interimInputTranscription"] as? [String: Any]
        guard let part = final ?? interim else { return }
        let text = (part["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if final != nil { throw GeminiTranscriptionError.incomplete }
            return
        }
        currentTranscript = committed.isEmpty ? text : committed + " " + text
        if final != nil { committed = currentTranscript }
        if phase == .awaitingFinal {
            lastFinalAt = final == nil ? nil : .now
        }
        onSnapshot(currentTranscript)
    }
}
