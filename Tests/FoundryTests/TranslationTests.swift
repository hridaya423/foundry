import XCTest
import FoundryDomain
@testable import Foundry

final class TranslationTests: XCTestCase {
    @MainActor
    func testDetectedSourceDrivesTheRequestAndSwapUsesIt() async throws {
        var sources: [String] = []
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, debounce: .zero, translator: { request in
            await MainActor.run { sources.append(request.source.displayName) }
            return .success("hello")
        })
        XCTAssertEqual(state.sourceLanguage, TranslatorState.detectLanguage)
        state.sourceText = "Bonjour tout le monde, comment allez-vous aujourd’hui ?"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.detectedLanguage, "French")
        XCTAssertEqual(sources, ["French"])
        state.swapLanguages()
        XCTAssertEqual(state.targetLanguage, "French")
    }

    @MainActor
    func testResetForgetsTheDetectedLanguage() async {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, debounce: .zero, translator: { _ in .success("") })
        state.sourceText = "Bonjour tout le monde, comment allez-vous aujourd’hui ?"
        await waitUntil { state.detectedLanguage == "French" }
        XCTAssertEqual(state.detectedLanguage, "French")
        state.reset()
        XCTAssertNil(state.detectedLanguage)
    }

    @MainActor
    func testLanguagePairPersists() {
        let localState = LocalStateStore()
        let first = TranslatorState(localState: localState, availability: .translationFramework, translator: { _ in .success("") })
        first.sourceLanguage = "French"
        first.targetLanguage = "German"
        first.reset()

        let second = TranslatorState(localState: localState, availability: .translationFramework, translator: { _ in .success("") })

        XCTAssertEqual(first.sourceLanguage, "French", "reset keeps the pair")
        XCTAssertEqual(second.sourceLanguage, "French")
        XCTAssertEqual(second.targetLanguage, "German")
    }

    @MainActor
    func testOnlyBackendFailuresOfferAppleIntelligence() async {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework,
            debounce: .zero, translator: { request in .failure(request.text.contains("again") ? .backend("timeout") : .asset) })
        state.sourceText = "hello"
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(state.translationError)
        XCTAssertFalse(state.offersAppleIntelligence, "a missing language is fixed in System Settings, not by another model")

        state.sourceText = "hello again"
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(state.offersAppleIntelligence)
    }

    @MainActor
    func testChoosingTheSourceLanguageAsTargetSwapsInsteadOfMatching() {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, translator: { _ in .success("") })
        state.sourceLanguage = "French"
        state.targetLanguage = "German"
        state.translate(into: "French")
        XCTAssertEqual(state.sourceLanguage, "German")
        XCTAssertEqual(state.targetLanguage, "French")
    }

    @MainActor
    func testLoadingStateWaitsForDebounce() async {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework,
            debounce: .milliseconds(200), translator: { request in .success(request.text) })
        state.sourceText = "hello"
        XCTAssertFalse(state.isTranslating, "typing does not flash a spinner")
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(state.isTranslating)
        XCTAssertEqual(state.result, "hello")
    }

    @MainActor
    func testEmptyInputCancelsRequestAndNeverSpins() async throws {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, translator: { _ in
            XCTFail("empty input must not invoke a translator")
            return .failure(.cancelled)
        })

        state.sourceText = "hello"
        state.sourceText = "   "
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertFalse(state.isTranslating)
        XCTAssertEqual(state.translationError, nil)
        XCTAssertNil(state.activeRequest)
    }

    @MainActor
    func testSameLanguageCompletesWithoutCallingBackend() async throws {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, translator: { _ in
            XCTFail("same-language translation must be resolved locally")
            return .failure(.cancelled)
        })

        state.sourceLanguage = "English"
        state.targetLanguage = "English"
        state.sourceText = "hello"
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(state.result, "hello")
        XCTAssertFalse(state.isTranslating)
    }

    @MainActor
    func testSwapFeedsTranslationBackAsSourceAndTranslatesOnce() async throws {
        var requests: [TranslationRequest] = []
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, debounce: .zero, translator: { request in
            await MainActor.run { requests.append(request) }
            return .success(request.target.identifier == "es" ? "hola" : "hello")
        })
        state.sourceText = "hello"
        for _ in 0..<50 where state.result.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.result, "hola")

        state.swapLanguages()
        XCTAssertEqual(state.sourceLanguage, "Spanish")
        XCTAssertEqual(state.targetLanguage, "English")
        XCTAssertEqual(state.sourceText, "hola")
        for _ in 0..<50 where state.result != "hello" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.result, "hello")
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testStaleResponseCannotReplaceNewerRequest() async throws {
        let first = XCTestExpectation(description: "first request")
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, debounce: .zero, translator: { request in
            if request.text == "first" {
                first.fulfill()
                try? await Task.sleep(for: .milliseconds(100))
                return .success("old")
            }
            return .success("new")
        })

        state.sourceText = "first"
        await fulfillment(of: [first], timeout: 1)
        state.sourceText = "second"
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(state.result, "new")
    }

    @MainActor
    func testMacOS14ReportsTypedUnavailableImmediately() {
        let state = TranslatorState(localState: LocalStateStore(), availability: .unavailable)
        state.sourceText = "hello"

        XCTAssertFalse(state.isTranslating)
        XCTAssertEqual(state.translationError, TranslationFailure.unavailable.message)
    }

    func testProviderReturnsOpenTranslatorActionWhenNoExecutableBackendExists() async throws {
        let provider = TranslationProvider()
        let results = await provider.search(CommandSearchRequest(query: "translate hello to es"))
        let result = try XCTUnwrap(results.first)

        XCTAssertEqual(result.primaryAction.behavior as? OpenTranslatorAction, OpenTranslatorAction(text: "hello", language: "es"))
        XCTAssertFalse(result.title.contains("failed"))
        XCTAssertFalse(result.title.contains("unavailable"))
    }

    func testProviderLabelsAppleTranslationSeparatelyFromAppleIntelligence() async {
        let provider = TranslationProvider(translator: { _ in .success("hola") })
        let result = await provider.search(CommandSearchRequest(query: "translate hello to es"))[0]

        XCTAssertEqual(result.subtitle, "Apple Translation • Translate to Spanish")
        XCTAssertTrue(result.secondaryActions.contains { $0.title == "Try Apple Intelligence" })
    }

    func testLanguageCatalogParsesNamesCodesCaseAndWhitespace() throws {
        XCTAssertEqual(TranslationLanguage.parse("  ES ")?.identifier, "es")
        XCTAssertEqual(TranslationLanguage.parse("FRENCH")?.identifier, "fr")
        XCTAssertEqual(TranslationLanguage.parse("zh-Hans")?.identifier, "zh-Hans")
        XCTAssertEqual(TranslationLanguage.parse("Spanish")?.displayName, "Spanish")
        XCTAssertNil(TranslationLanguage.parse("not-a-language"))
    }

    func testRequestIsImmutableAndContainsStableLanguageValues() throws {
        let request = try XCTUnwrap(TranslationRequest(text: " Hola ", source: " en ", target: " ES "))
        XCTAssertEqual(request.text, "Hola")
        XCTAssertEqual(request.source.identifier, "en")
        XCTAssertEqual(request.target.identifier, "es")
        XCTAssertFalse(request.id.uuidString.isEmpty)
    }

    func testRequestParserUsesTheLastToSeparatorAndRejectsUnknownTargets() throws {
        let request = try XCTUnwrap(TranslationProvider.request(from: "translate hello to the world to es"))
        XCTAssertEqual(request.text, "hello to the world")
        XCTAssertEqual(request.target.identifier, "es")
        XCTAssertNil(TranslationProvider.request(from: "translate hello to klingon"))
    }

    func testProviderFailureDoesNotBecomeCopyableTranslationText() async {
        let provider = TranslationProvider(translator: { _ in .failure(.offline) })
        let results = await provider.search(CommandSearchRequest(query: "translate hello to es"))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].primaryAction.behavior as? OpenTranslatorAction, OpenTranslatorAction(text: "hello", language: "es"))
        XCTAssertFalse(results[0].secondaryActions.contains { ($0.behavior as? CopyToClipboardAction) == CopyToClipboardAction("Translation failed") })
    }

    @MainActor
    func testFrameworkSessionHandoffKeepsRequestPendingForSwiftUIAdapter() async throws {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework, debounce: .zero, translator: { _ in .sessionRequired })
        state.sourceText = "hello"
        await waitUntil { state.activeRequest != nil }

        let request = try XCTUnwrap(state.activeRequest)
        state.finish(.sessionRequired, for: request)

        XCTAssertEqual(state.result, "")
        XCTAssertNil(state.translationError)
        XCTAssertTrue(state.isTranslating)
        XCTAssertFalse(state.needsAppleTranslationFallback)
    }

    @MainActor
    func testDetectionDefersUntilDebounceAndCapsLargeInputs() async {
        let state = TranslatorState(localState: LocalStateStore(), availability: .translationFramework,
            debounce: .milliseconds(150), translator: { .success($0.text) })
        let longFrench = String(repeating: "Bonjour tout le monde, comment allez-vous aujourd'hui ? ", count: 200)
        state.sourceText = longFrench
        XCTAssertNil(state.detectedLanguage, "detection must not block MainActor before debounce")
        await waitUntil(timeout: .seconds(2)) { state.detectedLanguage == "French" }
        XCTAssertEqual(state.detectedLanguage, "French")
    }

    func testLanguageParseHandlesPaddedLongAndMultiWordInputs() {
        XCTAssertEqual(TranslationLanguage.parse("   Chinese   (Simplified)   ")?.identifier, "zh-Hans")
        XCTAssertEqual(TranslationLanguage.parse("Chinese (Traditional)")?.identifier, "zh-Hant")
        XCTAssertEqual(TranslationLanguage.parse("      english      ")?.identifier, "en")
        XCTAssertNil(TranslationLanguage.parse("this is a normal sentence to ignore"))
        XCTAssertNil(TranslationLanguage.parse("   "))
    }
}
