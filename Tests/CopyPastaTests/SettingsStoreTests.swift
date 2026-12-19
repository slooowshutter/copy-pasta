import Foundation
import XCTest
@testable import CopyPasta

/// A throwaway defaults suite and key folder, so tests never touch CopyPasta's real settings,
/// its key files, or SuperSamuel's keys.
@MainActor
final class TestSettings {
    let suite = "CopyPastaTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let keys = FileManager.default.temporaryDirectory.appendingPathComponent("CopyPastaTests-\(UUID().uuidString)")

    init() { defaults = UserDefaults(suiteName: suite)! }

    var openRouter: SharedAPIKey {
        SharedAPIKey(store: CredentialStore(service: suite, account: "openrouter-api-key", localDirectory: keys))
    }
    var openAI: SharedAPIKey {
        SharedAPIKey(store: CredentialStore(service: suite, account: "openai-api-key", localDirectory: keys))
    }
    var gemini: SharedAPIKey {
        SharedAPIKey(store: CredentialStore(service: suite, account: "gemini-api-key", localDirectory: keys))
    }

    func makeStore() -> SettingsStore {
        SettingsStore(defaults: defaults, credentials: openRouter, openAICredentials: openAI, geminiCredentials: gemini)
    }

    func tearDown() {
        SuperSamuelImport.removeDefaultsSuite(suite) // also deletes the empty plist it leaves
        try? FileManager.default.removeItem(at: keys)
    }
}

@MainActor
final class SettingsStoreTests: XCTestCase {
    func testGeminiIsDefaultAndProviderChangesKeepTheDictionaryAndOtherModel() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.dictationProvider, .gemini)
        XCTAssertTrue(settings.realtimeTranscriptionEnabled)
        try settings.setPersonalDictionary(["  Marc ", "marc", "Vercel"])
        settings.transcriptionModel = "custom/transcribe"
        settings.dictationProvider = .openAI
        settings.geminiAPIKey = "google-test"
        XCTAssertEqual(fixture.makeStore().dictationProvider, .openAI)
        settings.dictationProvider = .gemini
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.dictationProvider, .gemini)
        XCTAssertEqual(reloaded.personalDictionary, ["Marc", "Vercel"])
        XCTAssertEqual(reloaded.transcriptionModel, "custom/transcribe")
    }

    func testExistingKeysKeepTheirProviderUntilGeminiIsSetUp() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        try fixture.openRouter.write("router-test")
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.dictationProvider, .openAI)
        settings.openAIAPIKey = "openai-test"
        XCTAssertEqual(settings.dictationProvider, .openAI)
        settings.geminiAPIKey = "  google-test  "
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.dictationProvider, .gemini)
        XCTAssertEqual(reloaded.geminiAPIKey, "google-test")
        XCTAssertEqual(reloaded.openAIAPIKey, "openai-test")
        XCTAssertEqual(reloaded.openRouterAPIKey, "router-test")
        reloaded.geminiAPIKey = ""
        XCTAssertFalse(fixture.makeStore().hasGeminiAPIKey)
        XCTAssertEqual(fixture.makeStore().dictationProvider, .gemini, "Removing a key must not reroute audio")
    }

    func testClearingExistingGeminiKeyWithoutProviderPreferenceKeepsGemini() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        try fixture.gemini.write("google-test")
        try fixture.openAI.write("openai-test")
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.dictationProvider, .gemini)
        settings.geminiAPIKey = ""
        XCTAssertEqual(fixture.makeStore().dictationProvider, .gemini)
    }

    func testCleanupIsOptionalAndPersistsFullInstructions() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        XCTAssertNil(settings.cleanupConfiguration)
        XCTAssertEqual(settings.cleanupModel, "google/gemma-4-31b-it:nitro")
        XCTAssertEqual(settings.cleanupInstructions, OpenRouterService.defaultCleanupInstruction)
        settings.cleanupEnabled = true
        settings.cleanupInstructions = String(repeating: "Keep names. ", count: 200)
        settings.cleanupModel = "  google/gemini-3.8-flash  "
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.cleanupConfiguration, settings.cleanupConfiguration)
        XCTAssertEqual(reloaded.cleanupModel, "google/gemini-3.8-flash")
        reloaded.cleanupEnabled = false
        XCTAssertNil(reloaded.cleanupConfiguration)
        XCTAssertEqual(reloaded.cleanupInstructions, settings.cleanupInstructions)
    }

    func testTranscriptionModelCanBeChangedAndPersists() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.transcriptionModel, "openai/gpt-transcribe")
        settings.transcriptionModel = "custom/transcription-model"
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.transcriptionModel, "custom/transcription-model")
    }

    func testOldPromptsAreReplacedOnceAndSubsequentEditsSurviveRelaunch() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let defaults = fixture.defaults
        for key in ["openRouterCleanupPrompt", "openRouterTranscriptionContext", "transcriptCleanupInstructions"] {
            defaults.set("Old instructions that must no longer apply.", forKey: "dictation." + key)
        }
        defaults.set(true, forKey: "dictation.transcriptCleanupEnabled")
        defaults.set("custom/cleanup-model", forKey: "dictation.transcriptCleanupModel")
        defaults.set(["SuperSamuel"], forKey: "dictation.personalDictionary")

        let settings = fixture.makeStore()
        XCTAssertEqual(settings.cleanupInstructions, OpenRouterService.defaultCleanupInstruction)
        XCTAssertNil(defaults.object(forKey: "dictation.openRouterCleanupPrompt"))
        XCTAssertNil(defaults.object(forKey: "dictation.openRouterTranscriptionContext"))
        XCTAssertNil(defaults.object(forKey: "dictation.transcriptCleanupInstructions"))
        XCTAssertTrue(settings.cleanupEnabled)
        XCTAssertEqual(settings.cleanupModel, "custom/cleanup-model")
        XCTAssertEqual(settings.personalDictionary, ["SuperSamuel"])

        settings.cleanupInstructions = "My new editing instructions."
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.cleanupConfiguration?.instructions, "My new editing instructions.")
    }

    func testBlankCleanupInstructionsUseTheSameDefault() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        settings.cleanupEnabled = true
        settings.cleanupInstructions = "  \n "
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.cleanupConfiguration?.instructions, OpenRouterService.defaultCleanupInstruction)
    }

    func testGeminiCleanupMigratesOnceWithoutReplacingCustomInstructions() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let defaults = fixture.defaults
        defaults.set(true, forKey: "dictation.minimalCleanupPromptInstalled")
        defaults.set(true, forKey: "dictation.transcriptCleanupEnabled")
        defaults.set("  google/gemini-3.8-flash  ", forKey: "dictation.transcriptCleanupModel")
        defaults.set("Keep my custom editing rules.", forKey: "dictation.transcriptCleanupInstructions")

        let settings = fixture.makeStore()
        XCTAssertTrue(settings.cleanupEnabled)
        XCTAssertEqual(settings.cleanupModel, "google/gemma-4-31b-it:nitro")
        XCTAssertEqual(settings.cleanupInstructions, "Keep my custom editing rules.")

        settings.cleanupModel = "google/gemini-3.8-flash"
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.cleanupModel, "google/gemini-3.8-flash")
        XCTAssertEqual(reloaded.cleanupInstructions, "Keep my custom editing rules.")
    }

    /// The old default (Gemma pinned to Cerebras) now fails, so a saved copy of it moves to
    /// the new default once. Any other saved model is the user's choice and stays.
    func testPreviousGemmaDefaultMovesToNitroOnceAndOtherChoicesStay() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let defaults = fixture.defaults
        defaults.set(true, forKey: "dictation.gemmaCleanupDefaultInstalled")
        defaults.set("google/gemma-4-31b-it", forKey: "dictation.transcriptCleanupModel")
        XCTAssertEqual(fixture.makeStore().cleanupModel, "google/gemma-4-31b-it:nitro")

        // Chosen again after the move: kept.
        let settings = fixture.makeStore()
        settings.cleanupModel = "google/gemma-4-31b-it"
        XCTAssertEqual(fixture.makeStore().cleanupModel, "google/gemma-4-31b-it")

        let other = TestSettings()
        defer { other.tearDown() }
        other.defaults.set(true, forKey: "dictation.gemmaCleanupDefaultInstalled")
        other.defaults.set("openai/gpt-oss-120b:nitro", forKey: "dictation.transcriptCleanupModel")
        XCTAssertEqual(other.makeStore().cleanupModel, "openai/gpt-oss-120b:nitro")
    }

    func testRealtimeOpenAIKeyUsesSeparateEntry() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        settings.openRouterAPIKey = "sk-or-test"

        XCTAssertEqual(settings.openRouterAPIKey, "sk-or-test")
        XCTAssertFalse(settings.hasOpenAIAPIKey)

        settings.openAIAPIKey = "sk-openai-test"

        XCTAssertEqual(settings.openAIAPIKey, "sk-openai-test")
        XCTAssertEqual(settings.openRouterAPIKey, "sk-or-test")
        XCTAssertTrue(settings.realtimeTranscriptionEnabled)
        XCTAssertTrue(settings.hasOpenAIAPIKey)

        settings.transcriptionModel = "mistralai/voxtral-mini-transcribe"
        XCTAssertTrue(settings.hasOpenAIAPIKey)
    }

    func testDelayDefaultsAndEveryPresetPersists() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.transcriptionDelay, .xhigh)
        for delay in TranscriptionDelay.allCases {
            settings.transcriptionDelay = delay
            let reloaded = fixture.makeStore()
            XCTAssertEqual(reloaded.transcriptionDelay, delay)
        }
        fixture.defaults.set("unsupported", forKey: "dictation.realtimeTranscriptionDelay")
        XCTAssertEqual(settings.transcriptionDelay, .xhigh)
    }

    func testOpenAILiveSettingsSurviveProviderChangesAndStayOffForFiles() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        XCTAssertEqual(settings.liveLanguageHints, .automatic)
        XCTAssertEqual(DictationProvider.openAI.liveDelays, [.minimal, .low, .medium, .high, .xhigh])
        XCTAssertTrue(DictationProvider.gemini.liveDelays.isEmpty)
        settings.transcriptionDelay = .high
        for hints in LiveLanguageHints.allCases {
            settings.liveLanguageHints = hints
            XCTAssertEqual(fixture.makeStore().liveLanguageHints, hints)
        }
        settings.liveLanguageHints = .englishAndFrench
        settings.dictationProvider = .gemini
        let gemini = RecordingConfiguration(settings: settings)
        XCTAssertNil(gemini.liveDelay)
        XCTAssertEqual(gemini.languageHints, .automatic)

        settings.dictationProvider = .openAI
        let live = RecordingConfiguration(settings: fixture.makeStore())
        XCTAssertEqual(live.liveDelay, "high")
        XCTAssertEqual(live.languageHints, .englishAndFrench)
        let retry = RecordingConfiguration(settings: settings, retry: true)
        XCTAssertNil(retry.liveDelay)
        XCTAssertEqual(retry.languageHints, .automatic)
        settings.realtimeTranscriptionEnabled = false
        XCTAssertEqual(RecordingConfiguration(settings: settings).languageHints, .automatic)
        fixture.defaults.set("unknown", forKey: SettingsStore.Keys.liveLanguageHints)
        XCTAssertEqual(settings.liveLanguageHints, .automatic)
    }

    func testDictionaryNormalizesAndRejectsInvalidEditsWithoutLosingSavedTerms() throws {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        try settings.setPersonalDictionary(["  SuperSamuel  ", "", "supersamuel", "Café", "Cafe\u{301}", "GPT Live Transcribe"])
        XCTAssertEqual(settings.personalDictionary, ["SuperSamuel", "Café", "GPT Live Transcribe"])
        for invalid in ["<tag>", "a>b", "a\nb", "a\rb", "a\tb", "a\u{0}b", "a\u{2028}b"] {
            XCTAssertThrowsError(try settings.setPersonalDictionary(["New term", invalid]))
            XCTAssertEqual(settings.personalDictionary, ["SuperSamuel", "Café", "GPT Live Transcribe"])
        }
        let reloaded = fixture.makeStore()
        XCTAssertEqual(reloaded.personalDictionary, settings.personalDictionary)
    }

    /// Dictation's settings use their own "dictation." keys, never CopyPasta's.
    func testSettingsStayUnderTheDictationPrefix() {
        let fixture = TestSettings()
        defer { fixture.tearDown() }
        let settings = fixture.makeStore()
        settings.autoPaste = false
        settings.restoreClipboard = false
        settings.cleanupEnabled = true
        settings.transcriptionDelay = .low
        let keys = fixture.defaults.persistentDomain(forName: fixture.suite)?.keys.map { $0 } ?? []
        XCTAssertFalse(keys.isEmpty)
        for key in keys {
            XCTAssertTrue(key.hasPrefix("dictation."), "\(key) is outside the dictation prefix")
        }
    }
}
