import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import SwiftUI
import XCTest
@testable import Foundry
@testable import FoundryServices

@MainActor
final class FileConversionTests: XCTestCase {
    func testCapabilityAssessmentIsDynamicAndKeepsTargetsVisible() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let state = FileConversionState(
            assess: { target, _ in
                target.route.engines.contains(.ffmpeg) ? .setupRequired(testSetupPlan) : .ready
            }
        )
        state.setSource(url: folder.appendingPathComponent("movie.mov"))

        XCTAssertTrue(state.availableTargets.contains { $0.route.engines.contains(.ffmpeg) })
        await state.refreshCapabilities()
        XCTAssertTrue(state.availableTargets.allSatisfy { state.capability(for: $0) != nil })
        XCTAssertTrue(state.capability(for: state.availableTargets.first { $0.route.engines.contains(.ffmpeg) }!)!.isSetupRequired)
    }

    func testSecondReturnWhileConvertingDoesNotCancel() {
        XCTAssertEqual(FileConversionView.convertShortcut(isConverting: false), .defaultAction)
        XCTAssertEqual(FileConversionView.convertShortcut(isConverting: true), KeyboardShortcut(".", modifiers: .command))
    }

    func testStatusCarriesLevel() {
        let state = FileConversionState(assess: { _, _ in .ready })
        state.setSource(url: URL(fileURLWithPath: "/tmp/photo.png"))
        state.convert()
        XCTAssertEqual(state.status, "Checking converter readiness…")
        XCTAssertEqual(state.statusLevel, .warning)
        state.cancel()
        XCTAssertEqual(state.statusLevel, .info)
    }

    func testNameChipsShowTheRealOutputName() {
        let source = URL(fileURLWithPath: "/tmp/photo.png")
        XCTAssertEqual(FileConversionService.renderNameTemplate("{name}-converted", source: source, ext: "jpg"), "photo-converted")
        XCTAssertEqual(FileConversionService.renderNameTemplate(nil, source: source, ext: "jpg"), "photo")
    }

    func testRefusingSetupDoesNotProvisionOrConvert() async {
        let recorder = FileConversionRecorder()
        let state = FileConversionState(
            assess: { _, _ in .setupRequired(testSetupPlan) },
            provision: { _, _ in await recorder.recordProvision() },
            convert: { _, _, _, _ in
                await recorder.recordConversion()
                return .failure(FileConversionError.unavailable("unexpected"))
            }
        )
        state.setSource(url: URL(fileURLWithPath: "/tmp/movie.mov"))
        await state.refreshCapabilities()
        state.convert()
        state.cancelDependencySetup()

        let provisions = await recorder.provisions()
        let conversions = await recorder.conversions()
        XCTAssertEqual(provisions, 0)
        XCTAssertEqual(conversions, 0)
    }

    func testProvisioningRequiresTheExactDisplayedPlanFingerprint() async throws {
        let recorder = FileConversionRecorder()
        let state = FileConversionState(
            assess: { _, _ in .setupRequired(testSetupPlan) },
            provision: { _, fingerprint in await recorder.recordProvision(fingerprint: fingerprint) }
        )
        state.setSource(url: URL(fileURLWithPath: "/tmp/movie.mov"))
        await state.refreshCapabilities()
        state.convert()
        let fingerprint = try XCTUnwrap(state.dependencySetup?.plan.fingerprint)
        await state.installToolAndConvert()

        let approved = await recorder.approvedFingerprint()
        XCTAssertEqual(approved, fingerprint)
    }

    func testResetDuringProvisioningDoesNotStartConversionWithClearedSources() async {
        let gate = ConversionGate()
        let recorder = FileConversionRecorder()
        let state = FileConversionState(
            assess: { _, _ in .setupRequired(testSetupPlan) },
            provision: { _, _ in
                await recorder.recordProvision()
                await gate.wait()
            },
            convert: { _, _, _, _ in
                await recorder.recordConversion()
                return .success(URL(fileURLWithPath: "/tmp/unexpected-output"))
            }
        )
        state.setSource(url: URL(fileURLWithPath: "/tmp/movie.mov"))
        await state.refreshCapabilities()
        state.convert()
        let provisioning = Task { await state.installToolAndConvert() }

        while state.phase != .provisioning { await Task.yield() }
        state.reset()
        await gate.release()
        await provisioning.value

        XCTAssertTrue(state.sourceURLs.isEmpty)
        let conversions = await recorder.conversions()
        XCTAssertEqual(conversions, 0)
    }

    func testMultipleSourcesUseOnlyCommonConversionTargets() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let first = folder.appendingPathComponent("first.png")
        let second = folder.appendingPathComponent("second.png")
        let state = FileConversionState()

        state.setSources(urls: [first, second, first])

        XCTAssertEqual(state.sourceURLs, [first, second])
        XCTAssertTrue(state.availableTargets.contains { $0.id == "jpg" })
        XCTAssertEqual(state.selectedTargetID, "jpg")
    }

    func testMixedSourcesOfferOnlySharedOutputs() {
        // png→txt→doc chains via Vision OCR mean png+txt share document
        // outputs too; only image-only and audio/video outputs are excluded.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let image = folder.appendingPathComponent("image.png")
        let text = folder.appendingPathComponent("notes.txt")
        let state = FileConversionState()

        state.setSources(urls: [image, text])

        let exts = Set(state.availableTargets.map(\.outputExtension))
        XCTAssertTrue(exts.contains("pdf"))
        XCTAssertTrue(exts.contains("zip"))
        // Shared document outputs exist (png→txt OCR → docx chains); image
        // outputs are legitimately shared via pdf→image rasterization, but
        // audio/video targets must never appear for a text+image batch.
        XCTAssertFalse(exts.contains("mp3"))
        XCTAssertFalse(exts.contains("mp4"))
        XCTAssertEqual(state.status, "")
    }

    func testMissingConverterUsesConcreteHomebrewSetupPlan() async {
        let target = FileConversionTarget(id: "mp4", title: "MP4", outputExtension: "mp4", category: .video, engine: .ffmpeg)
        let capability = await FileConversionService.assess(target, locator: ExecutableLocator(fileInfo: { path in path == "/opt/homebrew/bin/brew" }), environment: [:])

        guard case let .setupRequired(plan) = capability else {
            return XCTFail("expected setup to be required")
        }
        XCTAssertEqual(plan.commands, [ExactCommand(executable: "/opt/homebrew/bin/brew", arguments: ["install", "ffmpeg"])])
    }

    func testMissingHomebrewMakesConverterUnavailable() async {
        let target = FileConversionTarget(id: "mp4", title: "MP4", outputExtension: "mp4", category: .video, engine: .ffmpeg)
        let capability = await FileConversionService.assess(target, locator: ExecutableLocator(fileInfo: { _ in false }), environment: [:])

        guard case let .unavailable(reason) = capability else {
            return XCTFail("expected converter to be unavailable")
        }
        XCTAssertTrue(reason.localizedCaseInsensitiveContains("homebrew"))
    }

    func testRetryFailedDoesNotOfferSetupWhenReadinessIsUnavailable() async throws {
        let assessment = AssessmentState(.ready)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let source = folder.appendingPathComponent("movie.mov")
        let state = FileConversionState(
            assess: { _, _ in await assessment.value() },
            convert: { _, _, _, _ in .failure(FileConversionError.unavailable("conversion failed")) }
        )
        state.setSource(url: source)
        await state.refreshCapabilities()
        state.convert()
        try await waitForConversionToFinish(state)

        await assessment.set(.unavailable("readiness assessment failed"))
        state.retryFailed()
        for _ in 0..<100 where state.status.contains("readiness assessment failed") == false {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNil(state.dependencySetup)
        XCTAssertTrue(state.status.contains("readiness assessment failed"))
        XCTAssertFalse(state.status.contains("/opt/homebrew/bin/brew"))
    }

    func testConversionSuccessReachesCommittingAndCompletedOperationPhases() async throws {
        let coordinator = OperationCoordinator()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let source = folder.appendingPathComponent("movie.mov")
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { _, _, _, _ in .success(folder.appendingPathComponent("movie.mp4")) },
            operations: coordinator
        )
        state.setSource(url: source)
        await state.refreshCapabilities()
        state.convert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.phase, OperationPhase.completed)
        XCTAssertEqual(state.currentOperationSnapshot?.phase, OperationPhase.completed)
    }

    func testRetryRetainsCompletedOutputsAndAggregatesStatus() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let first = folder.appendingPathComponent("first.png")
        let second = folder.appendingPathComponent("second.png")
        let firstOutput = folder.appendingPathComponent("first.jpg")
        let secondOutput = folder.appendingPathComponent("second.jpg")
        let attempts = ConversionAttempts()
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { source, _, _, _ in
                await attempts.record(source)
                if source == first { return .success(firstOutput) }
                if await attempts.count(for: second) == 1 { return .failure(FileConversionError.unavailable("second failed")) }
                return .success(secondOutput)
            }
        )
        state.setSources(urls: [first, second])
        await state.refreshCapabilities()
        state.convert()
        try await waitForConversionToFinish(state)
        state.retryFailed()
        while state.isConverting == false { await Task.yield() }
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.outputURLs, [firstOutput, secondOutput])
        XCTAssertEqual(state.itemOutcomes.filter { $0.state == .completed }.count, 2)
        XCTAssertEqual(state.status, "Created 2 files")
    }

    func testCancellationDoesNotGetOverwrittenByLateConversionCompletion() async throws {
        let gate = ConversionGate()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let source = folder.appendingPathComponent("movie.mov")
        let output = folder.appendingPathComponent("movie.mp4")
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { _, _, _, _ in await gate.wait(); return .success(output) }
        )
        state.setSource(url: source)
        await state.refreshCapabilities()
        state.convert()
        while state.isConverting == false { await Task.yield() }
        state.cancel()
        await gate.release()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(state.phase, .cancelled)
        XCTAssertTrue(state.outputURLs.isEmpty)
    }

    func testAddSourcesMergesAndDedupes() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let first = folder.appendingPathComponent("a.png")
        let second = folder.appendingPathComponent("b.png")
        let state = FileConversionState()

        state.setSource(url: first)
        state.addSources(urls: [second, first])

        XCTAssertEqual(state.sourceURLs, [first, second])
    }

    func testRemoveSourceRecomputesSharedTargets() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let image = folder.appendingPathComponent("a.png")
        let text = folder.appendingPathComponent("b.txt")
        let state = FileConversionState()
        state.setSources(urls: [image, text])
        let sharedExts = Set(state.availableTargets.map(\.outputExtension))
        XCTAssertFalse(sharedExts.contains("mp3"))

        state.removeSource(url: text)

        XCTAssertEqual(state.sourceURLs, [image])
        let imageExts = Set(state.availableTargets.map(\.outputExtension))
        XCTAssertTrue(imageExts.contains("jpg"))
        XCTAssertTrue(imageExts.contains("heic"))
    }

    func testRemoveLastSourceClearsBatch() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let image = folder.appendingPathComponent("a.png")
        let state = FileConversionState()
        state.setSource(url: image)

        state.removeSource(url: image)

        XCTAssertTrue(state.sourceURLs.isEmpty)
        XCTAssertTrue(state.availableTargets.isEmpty)
        XCTAssertTrue(state.outputURLs.isEmpty)
    }

    func testExternalEngineBatchCapsConcurrencyAtTwo() async throws {
        let probe = BatchConcurrencyProbe()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let sources = (1...5).map { folder.appendingPathComponent("clip\($0).mov") }
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { source, _, folder, _ in
                await probe.enter()
                try? await Task.sleep(for: .milliseconds(25))
                await probe.exit()
                return .success(folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".mp4"))
            }
        )
        state.setSources(urls: sources)
        await state.refreshCapabilities()
        guard let externalTarget = state.availableTargets.first(where: { $0.externalEngines.isEmpty == false }) else {
            return XCTFail("expected an external-engine target for .mov sources")
        }
        state.selectedTargetID = externalTarget.id
        state.convert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.phase, .completed)
        XCTAssertEqual(state.itemOutcomes.filter { $0.state == .completed }.count, 5)
        let externalPeak = await probe.peak
        XCTAssertEqual(externalPeak, 2)
    }

    func testNativeEngineBatchRunsSequentially() async throws {
        let probe = BatchConcurrencyProbe()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let sources = (1...3).map { folder.appendingPathComponent("shot\($0).png") }
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { source, _, folder, _ in
                await probe.enter()
                try? await Task.sleep(for: .milliseconds(25))
                await probe.exit()
                return .success(folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".jpg"))
            }
        )
        state.setSources(urls: sources)
        await state.refreshCapabilities()
        guard let nativeTarget = state.availableTargets.first(where: { $0.externalEngines.isEmpty }) else {
            return XCTFail("expected a native-engine target for .png sources")
        }
        state.selectedTargetID = nativeTarget.id
        state.convert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.phase, .completed)
        XCTAssertEqual(state.itemOutcomes.filter { $0.state == .completed }.count, 3)
        let nativePeak = await probe.peak
        XCTAssertEqual(nativePeak, 1)
    }

    func testExternalBatchPartialFailureKeepsCompletedOutputs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let sources = (1...4).map { folder.appendingPathComponent("clip\($0).mov") }
        let state = FileConversionState(
            assess: { _, _ in .ready },
            convert: { source, _, folder, _ in
                if source.lastPathComponent == "clip2.mov" {
                    return .failure(FileConversionError.unavailable("engine failed"))
                }
                try? await Task.sleep(for: .milliseconds(10))
                return .success(folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".mp4"))
            }
        )
        state.setSources(urls: sources)
        await state.refreshCapabilities()
        guard let externalTarget = state.availableTargets.first(where: { $0.externalEngines.isEmpty == false }) else {
            return XCTFail("expected an external-engine target for .mov sources")
        }
        state.selectedTargetID = externalTarget.id
        state.convert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.phase, .failed)
        XCTAssertEqual(state.outputURLs.count, 3)
        XCTAssertEqual(state.itemOutcomes.filter { $0.state == .failed }.count, 1)
    }

    func testInstallToolAndConvertSeedsItemOutcomes() async throws {
        let ready = ConversionReadyFlag()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        let source = folder.appendingPathComponent("movie.mov")
        let output = folder.appendingPathComponent("movie.mp4")
        let state = FileConversionState(
            assess: { _, _ in await ready.value ? .ready : .setupRequired(testSetupPlan) },
            provision: { _, _ in await ready.set(true) },
            convert: { _, _, _, _ in .success(output) }
        )
        state.setSource(url: source)
        await state.refreshCapabilities()
        state.convert()
        XCTAssertNotNil(state.dependencySetup)
        await state.installToolAndConvert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.itemOutcomes.count, 1)
        XCTAssertEqual(state.itemOutcomes.first?.state, .completed)
        XCTAssertEqual(state.outputURLs, [output])
        XCTAssertEqual(state.phase, .completed)
    }

    func testFiveHundredSourcesDeduplicateAndCompleteOutcomes() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Foundry-Conv500-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let sources = (0..<500).map { folder.appendingPathComponent("img-\($0).png") }
        let state = FileConversionState(
            assess: { _, exts in
                XCTAssertEqual(exts, ["png"])
                return .ready
            },
            convert: { source, _, outFolder, _ in
                .success(outFolder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".jpg"))
            }
        )
        state.setSources(urls: sources)
        XCTAssertEqual(state.sourceURLs.count, 500)
        await state.refreshCapabilities()
        state.selectedTargetID = "jpg"
        state.convert()
        try await waitForConversionToFinish(state)

        XCTAssertEqual(state.phase, .completed)
        XCTAssertEqual(state.itemOutcomes.count, 500)
        XCTAssertEqual(state.outputURLs.count, 500)
        XCTAssertEqual(state.outputURLs.first?.lastPathComponent, "img-0.jpg")
        XCTAssertEqual(state.outputURLs.last?.lastPathComponent, "img-499.jpg")
    }

    func testRapidSetSourcesCancelsPriorCapabilityRefresh() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Foundry-ConvRace-\(UUID().uuidString)")
        let state = FileConversionState(
            assess: { _, exts in
                if exts == ["mov"] {
                    try? await Task.sleep(for: .milliseconds(80))
                    return .unavailable("stale mov")
                }
                return .ready
            }
        )
        state.setSource(url: folder.appendingPathComponent("a.mov"))
        state.setSource(url: folder.appendingPathComponent("b.png"))
        try await Task.sleep(for: .milliseconds(120))

        let jpg = try XCTUnwrap(state.availableTargets.first { $0.id == "jpg" })
        XCTAssertEqual(state.capability(for: jpg)?.state, .ready)
    }

    func testQRDirectPNGEncodeAndCGImageDecodeParity() throws {
        let image = try XCTUnwrap(qrImage(for: "https://foundry.app/10wh"))
        let pngData = try XCTUnwrap(GenerateQRCodeAction.encodePNGData(from: image))
        let magic = Array(pngData.prefix(4))
        XCTAssertEqual(magic, [0x89, 0x50, 0x4E, 0x47])
        let decoded = try XCTUnwrap(cgImage(from: pngData))
        XCTAssertEqual(decoded.width, Int(image.size.width))
        XCTAssertEqual(decoded.height, Int(image.size.height))
    }

    private func waitForConversionToFinish(_ state: FileConversionState) async throws {
        for _ in 0..<100 where state.isConverting {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(state.isConverting)
    }
}

// MARK: - Router and engine coverage (service boundary)

final class ConversionGraphTests: XCTestCase {
    private func url(_ name: String) -> URL {
        URL(fileURLWithPath: "/tmp/\(name)")
    }

    func testNativeSingleHopPreferredForImages() {
        let route = ConversionGraph.route(from: "jpg", to: "png")
        XCTAssertEqual(route?.hopCount, 1)
        XCTAssertEqual(route?.producingEngine, .imageIO)
        XCTAssertEqual(route?.engineSummary, "Built in")
    }

    func testVideoToMP4PrefersAVFoundation() {
        let route = ConversionGraph.route(from: "mov", to: "mp4")
        XCTAssertEqual(route?.hopCount, 1)
        XCTAssertEqual(route?.producingEngine, .avFoundation)
    }

    func testAudioExtractionFromVideoIsNative() {
        let route = ConversionGraph.route(from: "mp4", to: "m4a")
        XCTAssertEqual(route?.hopCount, 1)
        XCTAssertEqual(route?.producingEngine, .avFoundation)
    }

    func testPDFToImageIsNativeWithPDFKit() {
        let route = ConversionGraph.route(from: "pdf", to: "png")
        XCTAssertEqual(route?.hopCount, 1)
        XCTAssertEqual(route?.producingEngine, .pdfKit)
    }

    func testMarkdownToPDFRoutesThroughTwoExternalEngines() {
        let route = ConversionGraph.route(from: "md", to: "pdf")
        XCTAssertNotNil(route)
        XCTAssertEqual(route?.hopCount, 2)
        XCTAssertEqual(route?.engines.first, .pandoc)
        XCTAssertEqual(route?.engines.last, .soffice)
        XCTAssertTrue(route?.engineSummary.contains("Pandoc") ?? false)
    }

    func testNoRouteExceedsThreeHops() {
        let reachable = ConversionGraph.routes(from: "epub")
        for (_, route) in reachable {
            XCTAssertLessThanOrEqual(route.hopCount, 3, "route to \(route.edges.last?.output ?? "?") exceeded cap")
        }
    }

    func testOCRAndArchiveTargetsExist() {
        let pngTargets = FileConversionService.availableTargets(for: url("a.png"))
        XCTAssertTrue(pngTargets.contains { $0.outputExtension == "txt" && $0.route.engines.contains(.vision) })
        XCTAssertTrue(pngTargets.contains { $0.outputExtension == "zip" })
        XCTAssertTrue(pngTargets.contains { $0.outputExtension == "pdf" })

        let zipTargets = FileConversionService.availableTargets(for: url("a.zip"))
        XCTAssertTrue(zipTargets.contains { $0.outputExtension == ConversionGraph.extractExt })
    }

    func testNewFormatCoverage() {
        // csv → json native
        XCTAssertEqual(ConversionGraph.route(from: "csv", to: "json")?.producingEngine, .structuredData)
        // plist ↔ json native
        XCTAssertEqual(ConversionGraph.route(from: "plist", to: "json")?.producingEngine, .plutil)
        // avif native write (verified on ImageIO)
        XCTAssertEqual(ConversionGraph.route(from: "png", to: "avif")?.producingEngine, .imageIO)
        // webp write stays on ImageMagick (sips fails on it)
        XCTAssertEqual(ConversionGraph.route(from: "png", to: "webp")?.producingEngine, .imageMagick)
        // svg read natively
        XCTAssertEqual(ConversionGraph.route(from: "svg", to: "png")?.producingEngine, .imageIO)
        // subtitles via ffmpeg
        XCTAssertEqual(ConversionGraph.route(from: "vtt", to: "srt")?.producingEngine, .ffmpeg)
        // xlsx → csv via soffice
        XCTAssertEqual(ConversionGraph.route(from: "xlsx", to: "csv")?.producingEngine, .soffice)
    }

    func testCompoundArchiveExtension() {
        XCTAssertEqual(ConversionGraph.normalizedExtension(of: url("backup.tar.gz")), "tar.gz")
        XCTAssertEqual(ConversionGraph.normalizedExtension(of: url("photo.PNG")), "png")
    }

    func testApplicableOptionsMatchOutputAndEngine() {
        // jpg output via ImageIO: quality + resize controls.
        let jpg = FileConversionService.availableTargets(for: url("a.png"))
            .first { $0.outputExtension == "jpg" }
        XCTAssertEqual(jpg?.applicableOptions, [.quality, .maxPixelSize, .stripMetadata])

        // pdf→png renders through PDFKit: DPI + page selection, no quality/resize.
        let pdfPNG = FileConversionService.availableTargets(for: url("a.pdf"))
            .first { $0.outputExtension == "png" }
        XCTAssertEqual(pdfPNG?.applicableOptions, [.dpiAndPages])

        // wav→mp3 routes through ffmpeg: bitrate control + metadata strip.
        let mp3 = FileConversionService.availableTargets(for: url("a.wav"))
            .first { $0.outputExtension == "mp3" }
        XCTAssertEqual(mp3?.applicableOptions, [.audioBitrate, .stripMetadata])

        // csv→json has no tunables.
        let json = FileConversionService.availableTargets(for: url("a.csv"))
            .first { $0.outputExtension == "json" }
        XCTAssertEqual(json?.applicableOptions, [])
    }
}

final class ConversionExecutorTests: XCTestCase {
    private var folder: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("Foundry-ConvExec-\(UUID().uuidString)")

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Renders a tiny PNG via ImageIO for use as a conversion source.
    private func makePNG(_ name: String = "pixel.png") throws -> URL {
        let url = folder.appendingPathComponent(name)
        let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0.3, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let image = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return url
    }

    private func makeWAV(_ name: String = "tone.wav") throws -> URL {
        let url = folder.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let frames = AVAudioFrameCount(11_025)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    func testImageIOConversionHonorsQualityAndResize() async throws {
        let source = try makePNG()
        let jpgTarget = FileConversionService.availableTargets(for: source).first { $0.outputExtension == "jpg" }!
        let result = await FileConversionService.convert(
            sourceURL: source, target: jpgTarget, outputFolderURL: folder,
            options: ConversionOptions(quality: 0.5, maxPixelSize: 2)
        )
        guard case let .success(out) = result else {
            return XCTFail("conversion failed: \(result)")
        }
        XCTAssertEqual(out.pathExtension, "jpg")
        // Resize option applied: longest edge should be 2px.
        if let src = CGImageSourceCreateWithURL(out as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 2)
        } else {
            XCTFail("output not a readable image")
        }
    }

    func testCSVToJSONRoundTrip() async throws {
        let csv = folder.appendingPathComponent("data.csv")
        try "name,age\n\"Ada, Lovelace\",36\nBob,28\n".write(to: csv, atomically: true, encoding: .utf8)
        let target = FileConversionService.availableTargets(for: csv).first { $0.outputExtension == "json" }!
        guard case let .success(jsonURL) = await FileConversionService.convert(sourceURL: csv, target: target, outputFolderURL: folder) else {
            return XCTFail("csv→json failed")
        }
        let objects = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [[String: String]]
        XCTAssertEqual(objects?.count, 2)
        XCTAssertEqual(objects?.first?["name"], "Ada, Lovelace")
        XCTAssertEqual(objects?.first?["age"], "36")

        // And back to CSV.
        let backTarget = FileConversionService.availableTargets(for: jsonURL).first { $0.outputExtension == "csv" }!
        guard case let .success(csvURL) = await FileConversionService.convert(sourceURL: jsonURL, target: backTarget, outputFolderURL: folder) else {
            return XCTFail("json→csv failed")
        }
        let text = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertTrue(text.contains("\"Ada, Lovelace\""), "comma-containing field should be quoted")
    }

    func testWAVToM4AExportsThroughAVFoundation() async throws {
        let source = try makeWAV()
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "m4a" })
        let result = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder)
        guard case let .success(out) = result else { return XCTFail("wav→m4a failed: \(result)") }
        XCTAssertEqual(out.pathExtension, "m4a")
        let size = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 0)
    }

    func testWAVToMP3ConvertsThroughFFmpegWhenInstalled() async throws {
        let installed = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile(atPath:))
        guard installed != nil else { throw XCTSkip("ffmpeg is not installed") }
        let source = try makeWAV()
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "mp3" })
        let result = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder)
        guard case let .success(out) = result else { return XCTFail("wav→mp3 failed: \(result)") }
        XCTAssertEqual(out.pathExtension, "mp3")
        let size = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 0)
    }

    func testCSVWithCRLFAndBOMParsesEveryRow() async throws {
        let csv = folder.appendingPathComponent("windows.csv")
        try "\u{FEFF}name,age\r\nAda,36\r\nBob,28\r\n".write(to: csv, atomically: true, encoding: .utf8)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: csv).first { $0.outputExtension == "json" })
        guard case let .success(jsonURL) = await FileConversionService.convert(sourceURL: csv, target: target, outputFolderURL: folder) else {
            return XCTFail("csv→json failed")
        }
        let objects = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [[String: String]]
        XCTAssertEqual(objects?.count, 2)
        XCTAssertEqual(objects?.first, ["name": "Ada", "age": "36"])
    }

    func testJSONToCSVIsDeterministicAndRendersNullAndBooleans() async throws {
        let json = folder.appendingPathComponent("rows.json")
        try "[{\"b\": true, \"a\": null, \"c\": 2}, {\"a\": \"x\", \"b\": false, \"c\": 3}]".write(to: json, atomically: true, encoding: .utf8)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: json).first { $0.outputExtension == "csv" })
        guard case let .success(csvURL) = await FileConversionService.convert(sourceURL: json, target: target, outputFolderURL: folder) else {
            return XCTFail("json→csv failed")
        }
        XCTAssertEqual(try String(contentsOf: csvURL, encoding: .utf8), "a,b,c\n,true,2\nx,false,3")
    }

    func testTarGzAcceptsANameWithALeadingDash() async throws {
        let source = folder.appendingPathComponent("-weird.txt")
        try "hello".write(to: source, atomically: true, encoding: .utf8)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "tar.gz" })
        guard case let .success(out) = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder) else {
            return XCTFail("tar.gz failed")
        }
        let size = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 0)
    }

    func testHugePageRangeDoesNotExpandBeforeClamping() async throws {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let document = PDFDocument()
        for index in 0..<2 { document.insert(try XCTUnwrap(PDFPage(image: image)), at: index) }
        let source = folder.appendingPathComponent("two.pdf")
        XCTAssertTrue(document.write(to: source))
        let out = folder.appendingPathComponent("merged.pdf")
        try await FileConversionService.mergeToPDF(sources: [source], into: out, options: ConversionOptions(pages: "1-99999999999"))
        XCTAssertEqual(PDFDocument(url: out)?.pageCount, 2)
    }

    private func makePDF(_ name: String, pages: Int) throws -> URL {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let document = PDFDocument()
        for index in 0..<pages { document.insert(try XCTUnwrap(PDFPage(image: image)), at: index) }
        let url = folder.appendingPathComponent(name)
        XCTAssertTrue(document.write(to: url))
        return url
    }

    func testMultiPagePDFToPNGWritesAFolderOfPages() async throws {
        let source = try makePDF("scan.pdf", pages: 3)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "png" })

        guard case let .success(out) = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder) else {
            return XCTFail("multi-page pdf to png failed")
        }

        XCTAssertEqual(out.lastPathComponent, "scan")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).sorted(), ["page-1.png", "page-2.png", "page-3.png"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["scan", "scan.pdf"])
    }

    func testSinglePagePDFToJPGStaysOneFile() async throws {
        let source = try makePDF("one.pdf", pages: 1)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "jpg" })

        guard case let .success(out) = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder) else {
            return XCTFail("single-page pdf to jpg failed")
        }

        XCTAssertEqual(out.lastPathComponent, "one.jpg")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["one.jpg", "one.pdf"])
    }

    func testFailedPDFConversionLeavesNothingHidden() async throws {
        let source = folder.appendingPathComponent("broken.pdf")
        try Data("not a pdf".utf8).write(to: source)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "png" })

        let result = await FileConversionService.convert(sourceURL: source, target: target, outputFolderURL: folder)

        guard case .failure = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["broken.pdf"])
    }

    func testStrippingMetadataBakesTheExifRotationIntoThePixels() async throws {
        let source = folder.appendingPathComponent("rotated.jpg")
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "png" })

        guard case let .success(out) = await FileConversionService.convert(
            sourceURL: source, target: target, outputFolderURL: folder, options: ConversionOptions(stripMetadata: true)
        ) else { return XCTFail("conversion failed") }

        let properties = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] })
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 2)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 4)
        XCTAssertNil(properties[kCGImagePropertyOrientation])
    }

    func testZipAndExtractRoundTrip() async throws {
        let source = folder.appendingPathComponent("note.txt")
        try "hello".write(to: source, atomically: true, encoding: .utf8)
        let zipTarget = FileConversionService.availableTargets(for: source).first { $0.outputExtension == "zip" }!
        guard case let .success(zipURL) = await FileConversionService.convert(sourceURL: source, target: zipTarget, outputFolderURL: folder) else {
            return XCTFail("zip failed")
        }
        let extractTarget = FileConversionService.availableTargets(for: zipURL).first { $0.outputExtension == ConversionGraph.extractExt }!
        guard case let .success(extractedDir) = await FileConversionService.convert(sourceURL: zipURL, target: extractTarget, outputFolderURL: folder) else {
            return XCTFail("extract failed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedDir.appendingPathComponent("note.txt").path))
        XCTAssertEqual(try String(contentsOf: extractedDir.appendingPathComponent("note.txt"), encoding: .utf8), "hello")
    }

    func testPlistJSONRoundTrip() async throws {
        let json = folder.appendingPathComponent("config.json")
        try "{\"key\": \"value\", \"n\": 3}".write(to: json, atomically: true, encoding: .utf8)
        let plistTarget = FileConversionService.availableTargets(for: json).first { $0.outputExtension == "plist" }!
        guard case let .success(plistURL) = await FileConversionService.convert(sourceURL: json, target: plistTarget, outputFolderURL: folder) else {
            return XCTFail("json→plist failed")
        }
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any]
        XCTAssertEqual(plist?["key"] as? String, "value")
        XCTAssertEqual(plist?["n"] as? Int, 3)
    }

    func testTxtToMarkdownRoutesViaTextutilThenPandoc() {
        // txt→md has no direct edge: textutil can't write md, pandoc doesn't
        // read txt. The router must hop txt→html(textutil)→md(pandoc).
        let route = ConversionGraph.route(from: "txt", to: "md")
        XCTAssertEqual(route?.hopCount, 2)
        XCTAssertEqual(route?.engines, [.textutil, .pandoc])
    }

    func testUnknownInputHasOnlyArchiveTargets() {
        let targets = FileConversionService.availableTargets(for: URL(fileURLWithPath: "/tmp/mystery.xyzzy"))
        XCTAssertEqual(Set(targets.map(\.outputExtension)), ["zip", "tar.gz"])
    }

    func testAdjacencyTableMatchesReferenceLinearEdgeScan() {
        let sources = Set(ConversionGraph.edges.map(\.input).filter { $0 != "*" }).union(["xyzzy", "png", "mp4", "md", "epub", "zip"])
        let mediaOrigins = Set(ConversionGraph.audioExts).union(ConversionGraph.videoExts).union(ConversionGraph.subtitleExts)

        func edgeAllowed(origin: String, edge: ConversionEdge) -> Bool {
            if ConversionGraph.audioExts.contains(edge.output) || ConversionGraph.subtitleExts.contains(edge.output) {
                return mediaOrigins.contains(origin)
            }
            return true
        }
        func routePreference(_ lhs: ConversionRoute, _ rhs: ConversionRoute) -> Bool {
            if lhs.hopCount != rhs.hopCount { return lhs.hopCount < rhs.hopCount }
            if lhs.externalEngineCount != rhs.externalEngineCount {
                return lhs.externalEngineCount < rhs.externalEngineCount
            }
            return lhs.engineSummary < rhs.engineSummary
        }
        func referenceRoutes(from input: String) -> [String: ConversionRoute] {
            var best: [String: ConversionRoute] = [:]
            var visited: Set<String> = [input]
            var frontier: [(String, ConversionRoute)] = [(input, ConversionRoute(edges: []))]
            for _ in 0..<3 where !frontier.isEmpty {
                var next: [(String, ConversionRoute)] = []
                for (ext, route) in frontier {
                    for edge in ConversionGraph.edges where (edge.input == ext || edge.input == "*") && edge.output != ext && edge.output != input {
                        guard edgeAllowed(origin: input, edge: edge) else { continue }
                        let newRoute = ConversionRoute(edges: route.edges + [edge])
                        if let existing = best[edge.output] {
                            if routePreference(newRoute, existing) { best[edge.output] = newRoute }
                        } else {
                            best[edge.output] = newRoute
                        }
                        if visited.insert(edge.output).inserted { next.append((edge.output, newRoute)) }
                    }
                }
                frontier = next
            }
            return best
        }

        for source in sources.sorted() {
            XCTAssertEqual(ConversionGraph.routes(from: source), referenceRoutes(from: source), "routes(from: \(source)) diverged")
        }
        XCTAssertNil(ConversionGraph.route(from: "png", to: "nonexistent_target"))
        XCTAssertNil(ConversionGraph.route(from: "png", to: "png"))
        XCTAssertEqual(ConversionGraph.route(from: "xyzzy", to: "zip")?.producingEngine, .archive)
    }

    func testFiftyPagePDFToPNGParity() async throws {
        let source = try makePDF("fifty.pdf", pages: 50)
        let target = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "png" })
        guard case let .success(out) = await FileConversionService.convert(
            sourceURL: source, target: target, outputFolderURL: folder, options: ConversionOptions(dpi: 72)
        ) else {
            return XCTFail("50-page pdf to png failed")
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: out.path)
        XCTAssertEqual(entries.count, 50)
        XCTAssertTrue(entries.contains("page-1.png"))
        XCTAssertTrue(entries.contains("page-50.png"))
    }

    func testOrientedImageStripMetadataAndMaxPixelSizeParity() async throws {
        let source = folder.appendingPathComponent("oriented-4k.jpg")
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 2048, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2048, height: 1024))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let meta: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SECRET-EXIF-COMMENT"]
        ]
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), meta as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))

        let jpgTarget = FileConversionTarget(id: "jpg", title: "JPEG", outputExtension: "jpg", category: .photo, engine: .imageIO)
        guard case let .success(out) = await FileConversionService.convert(
            sourceURL: source, target: jpgTarget, outputFolderURL: folder,
            options: ConversionOptions(quality: 0.85, maxPixelSize: 512, stripMetadata: true)
        ) else {
            return XCTFail("oriented image conversion failed")
        }
        let props = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] })
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 256)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 512)
        let outOrientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        XCTAssertEqual(outOrientation, 1)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifUserComment])

        let pngTarget = try XCTUnwrap(FileConversionService.availableTargets(for: source).first { $0.outputExtension == "png" })
        guard case let .success(pngOut) = await FileConversionService.convert(
            sourceURL: source, target: pngTarget, outputFolderURL: folder,
            options: ConversionOptions(maxPixelSize: 512, stripMetadata: true)
        ) else {
            return XCTFail("oriented jpg->png conversion failed")
        }
        let pngProps = try XCTUnwrap(CGImageSourceCreateWithURL(pngOut as CFURL, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] })
        XCTAssertEqual(pngProps[kCGImagePropertyPixelWidth] as? Int, 256)
        XCTAssertEqual(pngProps[kCGImagePropertyPixelHeight] as? Int, 512)
        XCTAssertNil(pngProps[kCGImagePropertyOrientation])
    }

    func testMergeTenImagesToPDFParity() async throws {
        var sources: [URL] = []
        for index in 0..<10 {
            sources.append(try makePNG("tile-\(index).png"))
        }
        let out = folder.appendingPathComponent("merged-images.pdf")
        try await FileConversionService.mergeToPDF(sources: sources, into: out, options: .standard)
        XCTAssertEqual(PDFDocument(url: out)?.pageCount, 10)
    }

    func testStructuredDataCSVJSONEdgeCases() async throws {
        let csv = folder.appendingPathComponent("edges.csv")
        let raw = "\u{FEFF}id,note,emoji\r\n1,\"say \"\"hi\"\", friend\",\"caf\u{00E9} \u{1F680}\"\r\n2,\"line1\nline2\",\r\n3,\"\",ok\n"
        try raw.write(to: csv, atomically: true, encoding: .utf8)

        let jsonTarget = try XCTUnwrap(FileConversionService.availableTargets(for: csv).first { $0.outputExtension == "json" })
        guard case let .success(jsonURL) = await FileConversionService.convert(sourceURL: csv, target: jsonTarget, outputFolderURL: folder) else {
            return XCTFail("csv->json edge cases failed")
        }
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [[String: String]])
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0], ["id": "1", "note": "say \"hi\", friend", "emoji": "caf\u{00E9} \u{1F680}"])
        XCTAssertEqual(decoded[1], ["id": "2", "note": "line1\nline2", "emoji": ""])
        XCTAssertEqual(decoded[2], ["id": "3", "note": "", "emoji": "ok"])

        let csvTarget = try XCTUnwrap(FileConversionService.availableTargets(for: jsonURL).first { $0.outputExtension == "csv" })
        guard case let .success(roundTripCSV) = await FileConversionService.convert(sourceURL: jsonURL, target: csvTarget, outputFolderURL: folder) else {
            return XCTFail("json->csv edge cases failed")
        }
        guard case let .success(roundTripJSON) = await FileConversionService.convert(
            sourceURL: roundTripCSV, target: jsonTarget, outputFolderURL: folder
        ) else {
            return XCTFail("csv->json roundtrip failed")
        }
        let redecoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: roundTripJSON)) as? [[String: String]])
        XCTAssertEqual(redecoded, decoded)
    }

    func testBatchUniqueDestinationAndArchiveDestinationCollisions() throws {
        let source = folder.appendingPathComponent("shot.png")
        try Data("x".utf8).write(to: source)
        try Data().write(to: folder.appendingPathComponent("shot.jpg"))
        try Data().write(to: folder.appendingPathComponent("shot.png.zip"))
        for i in 2...100 {
            try Data().write(to: folder.appendingPathComponent("shot \(i).jpg"))
            try Data().write(to: folder.appendingPathComponent("shot.png \(i).zip"))
        }

        let nextImage = FileConversionService.destination(for: source, ext: "jpg", in: folder)
        XCTAssertEqual(nextImage.lastPathComponent, "shot 101.jpg")

        let nextArchive = CompressFileAction.uniqueArchiveDestination(for: source)
        XCTAssertEqual(nextArchive.lastPathComponent, "shot.png 101.zip")
    }
}

private let testSetupPlan = SetupPlan(commands: [ExactCommand(executable: "/tmp/brew", arguments: ["install", "ffmpeg"])], artifacts: [], mutationScope: "test", cleanupOwnership: "test", disclosure: "test")

private actor AssessmentState {
    private var state: CapabilityState

    init(_ state: CapabilityState) { self.state = state }
    func set(_ state: CapabilityState) { self.state = state }
    func value() -> CapabilityState { state }
}

private actor FileConversionRecorder {
    private var provisionCount = 0
    private var conversionCount = 0
    private var recordedFingerprint: String?

    func recordProvision(fingerprint: String? = nil) {
        provisionCount += 1
        recordedFingerprint = fingerprint
    }

    func recordConversion() {
        conversionCount += 1
    }

    func provisions() -> Int { provisionCount }

    func conversions() -> Int { conversionCount }

    func approvedFingerprint() -> String? { recordedFingerprint }
}

private actor ConversionAttempts {
    private var values: [URL: Int] = [:]

    func record(_ source: URL) { values[source, default: 0] += 1 }
    func count(for source: URL) -> Int { values[source, default: 0] }
}

private actor BatchConcurrencyProbe {
    private(set) var peak = 0
    private var inFlight = 0

    func enter() {
        inFlight += 1
        peak = max(peak, inFlight)
    }

    func exit() { inFlight -= 1 }
}

private actor ConversionReadyFlag {
    private(set) var value = false
    func set(_ newValue: Bool) { value = newValue }
}

private actor ConversionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
