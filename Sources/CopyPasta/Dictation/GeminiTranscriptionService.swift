import Foundation

enum GeminiTranscriptionError: LocalizedError {
    case missingKey
    case vocabularyTooLarge
    case invalidResponse
    case incomplete
    case requestFailed(Int)
    case sessionExpired
    case connectionFailed
    case bufferedAudioLimit
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case .missingKey: return "Add your Gemini API key in Settings."
        case .vocabularyTooLarge: return "Gemini supports up to 1,000 dictionary terms."
        case .invalidResponse: return "Gemini returned an invalid transcription response."
        case .incomplete: return "Gemini did not finish transcribing the recording."
        case .requestFailed(let status): return "Gemini transcription failed (HTTP \(status))."
        case .sessionExpired: return "Gemini Live reached the end of its session. Retry with the saved recording."
        case .connectionFailed: return "Could not connect to Gemini Live. Check your API key and network."
        case .bufferedAudioLimit: return "The connection fell behind the audio. Retry with the saved recording."
        case .fileTooLarge: return "The recording exceeds Gemini’s 100 MB inline request limit."
        }
    }
}

enum GeminiTranscription {
    static let vocabularyLimit = 1_000

    static func request(to url: URL, apiKey: String) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw GeminiTranscriptionError.missingKey }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    static func configuration(vocabulary: [String]) throws -> [String: Any] {
        let terms = try PersonalDictionary.normalizedEntries(vocabulary)
        guard terms.count <= vocabularyLimit else { throw GeminiTranscriptionError.vocabularyTooLarge }
        // SMART mode can apply dictated editing instructions to earlier words.
        return ["mode": "VERBATIM", "languageCodes": [String](), "customVocabulary": terms]
    }
}

struct GeminiTranscriptionService: RecordingTranscriptionService {
    private static let inlineRequestLimit = 100_000_000
    private let send: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(urlSession: URLSession = .shared) {
        send = { try await urlSession.data(for: $0) }
    }

    init(send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.send = send
    }

    func transcribe(
        apiKey: String, model: String, transcriptionContext: String?,
        vocabulary: [String], audio: RecordedAudio
    ) async throws -> String {
        let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/")!
            .appendingPathComponent("\(model):generateContent")
        var request = try GeminiTranscription.request(to: endpoint, apiKey: apiKey)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let config = try GeminiTranscription.configuration(vocabulary: vocabulary)
        // Inline data avoids leaving a second copy of the recording in the Google Files API.
        let data = try Data(contentsOf: audio.fileURL, options: .mappedIfSafe)
        // Avoid allocating a base64 string when the audio alone will exceed the body limit.
        guard data.count <= Self.inlineRequestLimit * 3 / 4 else { throw GeminiTranscriptionError.fileTooLarge }
        let file = ["mimeType": audio.mimeType == "audio/mp4" ? "audio/m4a" : audio.mimeType,
                    "data": data.base64EncodedString()]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "contents": [["parts": [["inlineData": file]]]],
            "generationConfig": ["audioTranscriptionConfig": config]
        ], options: .withoutEscapingSlashes)
        guard (request.httpBody?.count ?? 0) <= Self.inlineRequestLimit else { throw GeminiTranscriptionError.fileTooLarge }
        try Task.checkCancellation()
        let (body, response) = try await send(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw GeminiTranscriptionError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw GeminiTranscriptionError.requestFailed(http.statusCode)
        }
        guard let result = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let candidate = (result["candidates"] as? [[String: Any]])?.first,
              candidate["finishReason"] as? String == "STOP",
              let content = candidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw GeminiTranscriptionError.incomplete
        }
        // A language switch can produce another part. Each part mirrors the same text twice.
        let text = try parts.map { part -> String in
            let transcript = part["audioTranscription"] as? [String: Any]
            guard let text = transcript?["text"] as? String ?? part["text"] as? String else {
                throw GeminiTranscriptionError.invalidResponse
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty else { throw RecordingProcessingError.emptyTranscript }
        return text
    }
}
