import Foundation
import XCTest
@testable import CopyPasta

final class GeminiTranscriptionServiceTests: XCTestCase {
    func testRetrySendsAudioAndDictionaryAndReadsEveryLanguagePartOnce() async throws {
        let recording = try fixture()
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        let service = GeminiTranscriptionService { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
            XCTAssertEqual(request.url?.absoluteString,
                           "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent")
            let body = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
            let config = try XCTUnwrap(payload.value(forKeyPath: "generationConfig.audioTranscriptionConfig") as? NSDictionary)
            XCTAssertEqual(config["mode"] as? String, "VERBATIM")
            XCTAssertEqual(config["languageCodes"] as? [String], [])
            XCTAssertEqual(config["customVocabulary"] as? [String], ["Marc", "CopyPasta"])
            let contents = try XCTUnwrap(payload["contents"] as? [NSDictionary])
            let parts = try XCTUnwrap(contents.first?["parts"] as? [NSDictionary])
            XCTAssertEqual(parts.count, 1)
            let audio = try XCTUnwrap(parts.first?["inlineData"] as? NSDictionary)
            XCTAssertEqual(audio["mimeType"] as? String, "audio/m4a")
            XCTAssertEqual(audio["data"] as? String, Data("audio".utf8).base64EncodedString())
            let result = """
            {"candidates":[{"finishReason":"STOP","content":{"parts":[
                {"text":"Bonjour Marc.","audioTranscription":{"text":"Bonjour Marc."}},
                {"text":"Open CopyPasta.","audioTranscription":{"text":"Open CopyPasta."}}
            ]}}]}
            """
            return (Data(result.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let text = try await service.transcribe(
            apiKey: " test-key ", model: "gemini-transcribe-1", transcriptionContext: nil,
            vocabulary: [" Marc ", "marc", "CopyPasta"], audio: recording
        )
        XCTAssertEqual(text, "Bonjour Marc. Open CopyPasta.")
    }

    func testTruncatedTranscriptCannotBePublishedAsComplete() async throws {
        let recording = try fixture()
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        let service = GeminiTranscriptionService { request in
            let result = """
            {"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"Truncated"}]}}]}
            """
            return (Data(result.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await service.transcribe(
                apiKey: "test", model: "gemini-transcribe-1", transcriptionContext: nil, vocabulary: [], audio: recording
            )
            XCTFail("Expected incomplete transcript")
        } catch GeminiTranscriptionError.incomplete {}
    }

    func testOversizedVocabularyIsRejectedBeforeUploading() async throws {
        let recording = try fixture()
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        let service = GeminiTranscriptionService { _ in
            XCTFail("No network request expected")
            throw URLError(.badServerResponse)
        }
        do {
            _ = try await service.transcribe(
                apiKey: "test", model: "gemini-transcribe-1", transcriptionContext: nil,
                vocabulary: (1...1_001).map { "Build \($0)" }, audio: recording
            )
            XCTFail("A large dictionary must not be silently truncated")
        } catch GeminiTranscriptionError.vocabularyTooLarge {}
    }

    private func fixture() throws -> RecordedAudio {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        try Data("audio".utf8).write(to: url)
        return RecordedAudio(fileURL: url, format: "m4a", mimeType: "audio/mp4")
    }
}
