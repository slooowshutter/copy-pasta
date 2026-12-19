import Foundation

/// A provider pairs a stream with the recognizer used when the user sends a saved file.
/// Audio capture and recording history do not depend on either provider's wire protocol.
enum DictationProvider: String, CaseIterable, Identifiable {
    case gemini, openAI

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gemini: return "Gemini"
        case .openAI: return "OpenAI"
        }
    }

    var liveModel: String {
        switch self {
        case .gemini: return "gemini-transcribe-live-1"
        case .openAI: return "gpt-live-transcribe"
        }
    }

    var liveDelays: [TranscriptionDelay] {
        switch self {
        case .openAI: return TranscriptionDelay.allCases
        case .gemini: return []
        }
    }

    var defaultFileModel: String {
        switch self {
        case .gemini: return "gemini-transcribe-1"
        case .openAI: return OpenRouterService.transcriptionModel
        }
    }

    var sampleRate: Double {
        switch self {
        case .gemini: return 16_000
        case .openAI: return 24_000
        }
    }
}

/// The stream owns its protocol, buffering while connecting, and the final flush.
/// The result of finish is the authoritative last snapshot, never an interim fragment.
@MainActor
protocol LiveTranscriptionSession: AnyObject {
    var currentTranscript: String { get }
    var failureMessage: String? { get }
    var usesShortenedInstructions: Bool { get }
    func start(apiKey: String, transcriptionContext: String, delay: TranscriptionDelay, keywords: [String]) async throws
    func appendAudio(_ data: Data)
    func updateTranscriptionContext(_ context: String)
    func finish() async throws -> String
    func cancel()
}

extension RealtimeTranscriptionService: LiveTranscriptionSession {}

extension DictationProvider {
    var supportsScreenContext: Bool {
        switch self {
        case .gemini: return false
        case .openAI: return true
        }
    }

    @MainActor
    func liveKey(in settings: SettingsStore) -> String {
        switch self {
        case .gemini: return settings.geminiAPIKey
        case .openAI: return settings.openAIAPIKey
        }
    }

    @MainActor
    func fileKey(in settings: SettingsStore) -> String {
        switch self {
        case .gemini: return settings.geminiAPIKey
        case .openAI: return settings.openRouterAPIKey
        }
    }

    var missingFileKeyError: Error {
        switch self {
        case .gemini: return GeminiTranscriptionError.missingKey
        case .openAI: return OpenRouterServiceError.missingAPIKey
        }
    }

    @MainActor
    func makeLiveSession(
        languageHints: LiveLanguageHints = .automatic, onSnapshot: @escaping (String) -> Void
    ) -> any LiveTranscriptionSession {
        switch self {
        case .gemini: return GeminiLiveTranscriptionService(model: liveModel, onSnapshot: onSnapshot)
        case .openAI: return RealtimeTranscriptionService(languageHints: languageHints, onSnapshot: onSnapshot)
        }
    }

    func makeFileService() -> any RecordingTranscriptionService {
        switch self {
        case .gemini: return GeminiTranscriptionService()
        case .openAI: return OpenRouterService()
        }
    }
}

/// Snapshot the selected route once. A change in Settings only affects the next recording
/// or an explicit retry. Credentials are read when needed and never written to a manifest.
struct RecordingConfiguration {
    let provider: DictationProvider
    let live: Bool
    let model: String
    let vocabulary: [String]
    let delay: TranscriptionDelay
    let languageHints: LiveLanguageHints
    let cleanup: TranscriptCleanupConfiguration?

    var liveDelay: String? { live && provider.liveDelays.contains(delay) ? delay.rawValue : nil }

    @MainActor
    init(settings: SettingsStore, retry: Bool = false) {
        provider = settings.dictationProvider
        let liveEnabled = settings.realtimeTranscriptionEnabled
        live = liveEnabled && !retry
        model = provider == .openAI ? settings.transcriptionModel : provider.defaultFileModel
        vocabulary = settings.personalDictionary
        delay = settings.transcriptionDelay
        languageHints = live && provider == .openAI ? settings.liveLanguageHints : .automatic
        cleanup = liveEnabled ? nil : settings.cleanupConfiguration
    }
}
