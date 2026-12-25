import AppKit
import AVFoundation
import Foundation
import ImageIO
import os
import PDFKit
import UniformTypeIdentifiers
import Vision

public enum FileConversionError: Error { case unavailable(String), cancelled }

public struct FileConversionTarget: Identifiable, Hashable, Sendable {
    public enum Category: String, Hashable, CaseIterable, Sendable {
        case photo = "Photo"
        case icon = "Icon"
        case document = "Document"
        case pdf = "PDF"
        case data = "Data"
        case archive = "Archive"
        case music = "Music"
        case video = "Video"
    }

    public let id: String
    public let title: String
    public let outputExtension: String
    public let category: Category
    /// Preferred route for the representative source; per-file routes are
    /// re-resolved at convert time since shared targets may route differently.
    public let route: ConversionRoute

    public init(id: String, title: String, outputExtension: String, category: Category, route: ConversionRoute) {
        self.id = id
        self.title = title
        self.outputExtension = outputExtension
        self.category = category
        self.route = route
    }

    /// Convenience for tests/fixtures: single-edge route via a specific engine.
    public init(id: String, title: String, outputExtension: String, category: Category, engine: ConversionEngine) {
        self.init(id: id, title: title, outputExtension: outputExtension, category: category,
                  route: ConversionRoute(edges: [ConversionEdge(input: "*", output: outputExtension, engine: engine)]))
    }

    public var engines: [ConversionEngine] { route.engines }
    public var engineSummary: String { route.engineSummary }
    /// Engines needing an on-disk tool (used by capability assessment).
    public var externalEngines: [ConversionEngine] { route.engines.filter { $0.isNative == false } }
}

/// Which `ConversionOptions` fields actually affect this target's output —
/// drives which controls the UI shows.
public enum ConversionOptionKind: Hashable, Sendable, CaseIterable {
    case quality, maxPixelSize, dpiAndPages, audioBitrate, stripMetadata
}

extension FileConversionTarget {
    public var applicableOptions: Set<ConversionOptionKind> {
        var kinds = Set<ConversionOptionKind>()
        if FileConversionService.lossyImageExts.contains(outputExtension) {
            kinds.insert(.quality)
        }
        if ConversionGraph.videoExts.contains(outputExtension), route.engines.contains(.ffmpeg) {
            kinds.insert(.quality)
        }
        let rasterWrites = ConversionGraph.imageWriteExts.union(ConversionGraph.magickWriteExts).subtracting(["pdf"])
        if rasterWrites.contains(outputExtension),
           let producer = route.producingEngine, [.imageIO, .imageMagick].contains(producer) {
            kinds.insert(.maxPixelSize)
        }
        if route.engines.contains(.pdfKit) {
            kinds.insert(.dpiAndPages)
        }
        if ConversionGraph.audioExts.contains(outputExtension), route.engines.contains(.ffmpeg) {
            kinds.insert(.audioBitrate)
        }
        // Metadata stripping only where the producing engine honors it:
        // ImageIO re-encodes pixels (drops EXIF/XMP), ImageMagick gets -strip,
        // ffmpeg gets -map_metadata -1, PDFKit clears document attributes —
        // but only for pdf output, since its raster pages carry no metadata.
        switch route.producingEngine {
        case .imageIO, .imageMagick, .ffmpeg:
            kinds.insert(.stripMetadata)
        case .pdfKit where outputExtension == "pdf":
            kinds.insert(.stripMetadata)
        default:
            break
        }
        return kinds
    }
}

public enum FileConversionService {

    // MARK: - Route & Target caches

    private static let routeCache = OSAllocatedUnfairLock(initialState: [String: [String: ConversionRoute]]())
    private static let baseTargetsCache = OSAllocatedUnfairLock(initialState: [String: [FileConversionTarget]]())

    private static func cachedRoutes(from ext: String) -> [String: ConversionRoute] {
        if let cached = routeCache.withLock({ $0[ext] }) {
            return cached
        }
        let computed = ConversionGraph.routes(from: ext)
        routeCache.withLock { $0[ext] = computed }
        return computed
    }

    /// Targets for a normalized extension prior to per-file icon filtering.
    public static func baseTargets(forExtension ext: String) -> [FileConversionTarget] {
        if let cached = baseTargetsCache.withLock({ $0[ext] }) {
            return cached
        }
        var routes = cachedRoutes(from: ext)
        // "Extract" is only meaningful when the input itself is an archive —
        // the multi-hop chain file→zip→extract is legal but useless.
        if ConversionGraph.archiveExtractExts.contains(ext) == false {
            routes.removeValue(forKey: ConversionGraph.extractExt)
        }
        let targets = sortTargets(routes.map { outExt, route in
            FileConversionTarget(
                id: outExt,
                title: title(for: outExt),
                outputExtension: outExt,
                category: category(for: outExt),
                route: route
            )
        })
        baseTargetsCache.withLock { $0[ext] = targets }
        return targets
    }

    public static func isIconCandidate(for url: URL) -> Bool {
        guard let meta = imageMetadata(for: url) else { return true }
        return meta.isIconCandidate
    }

    // MARK: - Target discovery

    public static func availableTargets(for url: URL) -> [FileConversionTarget] {
        let ext = ConversionGraph.normalizedExtension(of: url)
        var targets = baseTargets(forExtension: ext)
        // Icon outputs only make sense for roughly-square, reasonably-sized art.
        if targets.contains(where: { $0.category == .icon }),
           isIconCandidate(for: url) == false {
            targets.removeAll { $0.category == .icon }
        }
        return targets
    }

    public static func defaultTargetID(for url: URL, in targets: [FileConversionTarget]) -> String? {
        let ext = ConversionGraph.normalizedExtension(of: url)
        let preferred: String?
        switch ext {
        case "png": preferred = "jpg"
        case "jpg", "jpeg", "heic", "heif", "heics", "tif", "tiff", "bmp", "webp", "avif", "jp2", "svg",
             "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "raf", "pef", "srw": preferred = "png"
        case "pdf": preferred = "png"
        case "doc", "docx", "odt", "rtf", "wordml", "html", "htm", "md", "markdown", "txt": preferred = "pdf"
        case "csv", "tsv": preferred = "json"
        case "json": preferred = "csv"
        case "plist": preferred = "json"
        case "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "tar.gz", "tar.bz2", "tar.xz":
            preferred = ConversionGraph.extractExt
        case "srt", "vtt", "ass", "ssa": preferred = "srt"
        default:
            if ConversionGraph.audioExts.contains(ext) { preferred = "mp3" }
            else if ConversionGraph.videoExts.contains(ext) { preferred = "mp4" }
            else { preferred = nil }
        }
        if let preferred, let match = targets.first(where: { $0.id == preferred }) {
            return match.id
        }
        return targets.first?.id
    }

    // MARK: - Capability assessment

    public static func assess(_ target: FileConversionTarget) async -> CapabilityState {
        await assess(target, locator: ExecutableLocator(), environment: ProcessInfo.processInfo.environment)
    }

    public static func assess(_ target: FileConversionTarget, locator: ExecutableLocator, environment: [String: String]) async -> CapabilityState {
        await assess(engines: target.route.engines, locator: locator, environment: environment)
    }

    /// Union assessment across several input extensions — used when the same
    /// output target is shared by differently-routed sources.
    public static func assess(target outputExt: String, forInputExts inputExts: [String], locator: ExecutableLocator = ExecutableLocator(),
        environment: [String: String] = ProcessInfo.processInfo.environment) async -> CapabilityState {
        var seenExts = Set<String>()
        var engines: [ConversionEngine] = []
        var seenEngines = Set<ConversionEngine>()
        for ext in inputExts where seenExts.insert(ext).inserted {
            guard let route = cachedRoutes(from: ext)[outputExt] else { continue }
            for engine in route.engines where seenEngines.insert(engine).inserted { engines.append(engine) }
        }
        return await assess(engines: engines, locator: locator, environment: environment)
    }

    /// Batch assessment across all targets for a source set: probes each
    /// distinct external engine and Homebrew at most once per call.
    public static func assess(targets: [FileConversionTarget], forInputExts inputExts: [String], locator: ExecutableLocator = ExecutableLocator(),
        environment: [String: String] = ProcessInfo.processInfo.environment) async -> [String: CapabilityState] {
        var seenExts = Set<String>()
        var uniqueExts: [String] = []
        for ext in inputExts where seenExts.insert(ext).inserted { uniqueExts.append(ext) }

        var targetEngines: [(String, [ConversionEngine])] = []
        targetEngines.reserveCapacity(targets.count)
        var uniqueExternals: [ConversionEngine] = []
        var seenExternals = Set<ConversionEngine>()

        for target in targets {
            var engines: [ConversionEngine] = []
            var seenForTarget = Set<ConversionEngine>()
            for ext in uniqueExts {
                guard let route = cachedRoutes(from: ext)[target.outputExtension] else { continue }
                for engine in route.engines where engine.isNative == false && seenForTarget.insert(engine).inserted {
                    engines.append(engine)
                    if seenExternals.insert(engine).inserted { uniqueExternals.append(engine) }
                }
            }
            targetEngines.append((target.id, engines))
        }

        let assessor = CapabilityAssessor(locator: locator, versionProbe: VersionProbe(), environment: environment)
        var engineStates: [ConversionEngine: CapabilityState] = [:]
        engineStates.reserveCapacity(uniqueExternals.count)
        for engine in uniqueExternals {
            engineStates[engine] = await assessExternalEngine(engine, assessor: assessor)
        }

        var brewPathResolved = false
        var cachedBrewPath: String?
        var results: [String: CapabilityState] = [:]
        results.reserveCapacity(targets.count)

        for (targetID, engines) in targetEngines {
            var missing: [ConversionEngine] = []
            var unavailableReason: String?
            for engine in engines {
                switch engineStates[engine] ?? .unavailable("Capability assessment failed") {
                case .ready: break
                case .setupRequired: missing.append(engine)
                case .unavailable(let reason), .degraded(let reason): unavailableReason = "\(engine.displayName): \(reason)"
                }
            }
            if let unavailableReason {
                results[targetID] = .unavailable(unavailableReason)
            } else if missing.isEmpty {
                results[targetID] = .ready
            } else {
                if !brewPathResolved {
                    brewPathResolved = true
                    cachedBrewPath = (BestEffort.attempt("locate homebrew", {
                        try locator.locate(name: "brew", candidates: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"], environment: environment)
                    }) ?? nil)?.path
                }
                if let brewPath = cachedBrewPath {
                    results[targetID] = .setupRequired(setupPlan(for: missing, homebrewPath: brewPath))
                } else {
                    let names = missing.map(\.displayName).joined(separator: ", ")
                    results[targetID] = .unavailable("Homebrew is required to install \(names)")
                }
            }
        }
        return results
    }

    private static func assessExternalEngine(_ engine: ConversionEngine, assessor: CapabilityAssessor) async -> CapabilityState {
        guard let exec = engine.executableName else { return .ready }
        let requirement = BestEffort.attempt("build capability requirement \(exec)") {
            try CapabilityRequirement(executableName: exec, explicitPaths: engine.candidatePaths)
        }
        guard let requirement else { return .unavailable("Missing dependency: \(engine.displayName)") }
        return await BestEffort.attempt("assess \(exec)") {
            try await assessor.assess(requirement)
        } ?? .unavailable("Capability assessment failed")
    }

    private static func assess(engines: [ConversionEngine], locator: ExecutableLocator, environment: [String: String]) async -> CapabilityState {
        var missing: [ConversionEngine] = []
        var unavailableReason: String?
        var seenEngines = Set<ConversionEngine>()
        let assessor = CapabilityAssessor(locator: locator, versionProbe: VersionProbe(), environment: environment)
        for engine in engines where engine.isNative == false && seenEngines.insert(engine).inserted {
            let state = await assessExternalEngine(engine, assessor: assessor)
            switch state {
            case .ready: break
            case .setupRequired: missing.append(engine)
            case .unavailable(let reason), .degraded(let reason): unavailableReason = "\(engine.displayName): \(reason)"
            }
        }
        if let unavailableReason { return .unavailable(unavailableReason) }
        guard missing.isEmpty == false else { return .ready }
        let brew = BestEffort.attempt("locate homebrew", {
            try locator.locate(name: "brew", candidates: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"], environment: environment)
        }) ?? nil
        guard let brew else {
            let names = missing.map(\.displayName).joined(separator: ", ")
            return .unavailable("Homebrew is required to install \(names)")
        }
        return .setupRequired(setupPlan(for: missing, homebrewPath: brew.path))
    }

    private static func setupPlan(for engines: [ConversionEngine], homebrewPath: String) -> SetupPlan {
        var commands: [ExactCommand] = []
        var seen = Set<String>()
        for engine in engines {
            if let formula = engine.brewFormula, seen.insert(formula).inserted {
                commands.append(ExactCommand(executable: homebrewPath, arguments: ["install", formula]))
            }
            if let cask = engine.brewCask, seen.insert(cask).inserted {
                commands.append(ExactCommand(executable: homebrewPath, arguments: ["install", "--cask", cask]))
            }
        }
        let names = engines.map(\.displayName).joined(separator: ", ")
        return SetupPlan(
            commands: commands,
            artifacts: [],
            mutationScope: "Homebrew installs the required tools for this user",
            cleanupOwnership: "Homebrew owns the installed packages",
            disclosure: "Installing \(names) requires network access to Homebrew; disk impact varies by package."
        )
    }

    // MARK: - Conversion

    public static func convert(sourceURL: URL, target: FileConversionTarget, outputFolderURL: URL,
        options: ConversionOptions = .standard) async -> Result<URL, Error> {
        do {
            try Task.checkCancellation()
            let inputExt = ConversionGraph.normalizedExtension(of: sourceURL)

            // Re-resolve the route for this file's actual extension — shared
            // targets carry the route of whichever source produced them.
            let route: ConversionRoute
            if let first = target.route.edges.first,
               (first.input == inputExt || first.input == "*"),
               target.route.edges.last?.output == target.outputExtension {
                route = target.route
            } else if let resolved = cachedRoutes(from: inputExt)[target.outputExtension] ?? ConversionGraph.route(from: inputExt, to: target.outputExtension) {
                route = resolved
            } else {
                throw FileConversionError.unavailable("No route from \(inputExt) to \(target.outputExtension)")
            }

            try FileManager.default.createDirectory(at: outputFolderURL, withIntermediateDirectories: true)

            if target.outputExtension == ConversionGraph.extractExt {
                let destination = try await extractArchive(sourceURL: sourceURL, into: outputFolderURL)
                return .success(destination)
            }

            let destination = uniqueDestination(for: sourceURL, ext: target.outputExtension, in: outputFolderURL, options: options)
            let artifactStore = ArtifactStore()
            let staged = try artifactStore.stage(for: destination)
            defer { artifactStore.discard(staged) }

            if route.hopCount == 1 {
                try await execute(edge: route.edges[0], input: sourceURL, output: staged.url, options: options)
            } else {
                try await executeMultiHop(route: route, source: sourceURL, staged: staged.url, options: options)
            }

            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: staged.url.path, isDirectory: &isDirectory)
            let folderDestination = isDirectory.boolValue
                ? uniqueDestination(for: sourceURL, ext: "", in: outputFolderURL, options: options)
                : nil
            let committed = try artifactStore.commit(staged, to: folderDestination) { url in
                (FileManager.default.attributesIfPresent(atPath: url.path)?[.size] as? NSNumber)?.intValue ?? 0 > 0
            }
            return .success(committed)
        } catch {
            return .failure(error)
        }
    }

    /// Runs a multi-hop route through a private temp directory; the last hop
    /// writes into the staged artifact which convert() then commits.
    private static func executeMultiHop(route: ConversionRoute, source: URL, staged: URL, options: ConversionOptions) async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var current = source
        for (index, edge) in route.edges.enumerated() {
            try Task.checkCancellation()
            let isLast = index == route.edges.count - 1
            let output = isLast
                ? staged
                : tempDir.appendingPathComponent("hop\(index).\(edge.output)")
            try await execute(edge: edge, input: current, output: output, options: options)
            guard FileManager.default.fileExists(atPath: output.path) else {
                throw FileConversionError.unavailable("\(edge.engine.displayName) produced no output")
            }
            current = output
        }
    }

    // MARK: - Edge executors

    private static func execute(edge: ConversionEdge, input: URL, output: URL, options: ConversionOptions) async throws {
        switch edge.engine {
        case .imageIO: try convertImageIO(input: input, output: output, ext: edge.output, options: options)
        case .textutil: try await run("/usr/bin/textutil", ["-convert", edge.output, "-output", output.path, input.path])
        case .avFoundation: try await convertAVFoundation(input: input, output: output, ext: edge.output, options: options)
        case .pdfKit:
            switch edge.output {
            case "txt": try convertPDFToText(input: input, output: output)
            case "pdf": try convertPDFPages(input: input, output: output, options: options)
            default: try convertPDFToImage(input: input, output: output, ext: edge.output, options: options)
            }
        case .plutil: try await run("/usr/bin/plutil", ["-convert", edge.output == "json" ? "json" : "xml1", "-o", output.path, input.path])
        case .structuredData: try convertStructured(input: input, output: output, from: edge.input, to: edge.output)
        case .archive: try await convertArchive(input: input, output: output, ext: edge.output)
        case .vision: try await convertVisionOCR(input: input, output: output)
        case .ffmpeg: try await convertFFmpeg(input: input, output: output, ext: edge.output, options: options)
        case .imageMagick: try await convertImageMagick(input: input, output: output, ext: edge.output, options: options)
        case .pandoc: try await convertPandoc(input: input, output: output, ext: edge.output)
        case .soffice: try await convertSoffice(input: input, output: output, ext: edge.output)
        }
    }

    /// ImageIO edge — in-process, honors quality + maxPixelSize.
    private static func convertImageIO(input: URL, output: URL, ext: String, options: ConversionOptions) throws {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil) else {
            throw FileConversionError.unavailable("Could not read image")
        }
        let uti = imageUTI(for: ext)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, uti as CFString, 1, nil) else {
            throw FileConversionError.unavailable("ImageIO cannot write \(ext.uppercased())")
        }
        var props: [CFString: Any] = [:]
        if let quality = options.quality, lossyImageExts.contains(ext) {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if let maxPixel = options.maxPixelSize {
            props[kCGImageDestinationImageMaxPixelSize] = maxPixel
        }
        if options.stripMetadata {
            // Re-encode pixels only — EXIF/XMP/GPS data never reaches the output.
            let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let orientation = sourceProperties?[kCGImagePropertyOrientation] as? Int ?? 1
            let longestEdge = max(sourceProperties?[kCGImagePropertyPixelWidth] as? Int ?? 0, sourceProperties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
            let image: CGImage?
            if orientation > 1 && longestEdge > 0 {
                let targetMax = options.maxPixelSize.map { $0 > 0 ? min($0, longestEdge) : longestEdge } ?? longestEdge
                let upright = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: targetMax
                ] as CFDictionary
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, upright)
            } else {
                image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            }
            guard let image else {
                throw FileConversionError.unavailable("Could not read image")
            }
            CGImageDestinationAddImage(destination, image, props as CFDictionary)
        } else {
            CGImageDestinationAddImageFromSource(destination, source, 0, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw FileConversionError.unavailable("Image conversion failed")
        }
    }

    private static func imageUTI(for ext: String) -> String {
        switch ext {
        case "jpg", "jpeg": return UTType.jpeg.identifier
        case "tif", "tiff": return UTType.tiff.identifier
        case "jp2": return "public.jpeg-2000"
        default:
            return UTType(filenameExtension: ext)?.identifier ?? "public.\(ext)"
        }
    }

    static let lossyImageExts: Set<String> = ["jpg", "jpeg", "heic", "jp2", "avif", "webp"]

    /// AVFoundation edge — mov/m4v→mp4 passthrough when codecs allow, else
    /// re-encode; audio extraction via AppleM4A preset.
    private static func convertAVFoundation(input: URL, output: URL, ext: String, options: ConversionOptions) async throws {
        let asset = AVURLAsset(url: input)
        let presets: [String]
        if ext == "m4a" {
            presets = [AVAssetExportPresetAppleM4A]
        } else {
            // Passthrough is a fast lossless remux; fall back to re-encode.
            presets = ["mp4", "mov", "m4v"].contains(ConversionGraph.normalizedExtension(of: input))
                ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
                : [AVAssetExportPresetHighestQuality]
        }
        var lastError: Error = FileConversionError.unavailable("Export failed")
        for preset in presets {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            // AVAssetExportSession is not Sendable; cancelExport is documented
            // thread-safe and the completion handler is where we read status.
            nonisolated(unsafe) let sessionRef = session
            try? FileManager.default.removeItem(at: output)
            session.outputURL = output
            session.outputFileType = ext == "m4a" ? .m4a : .mp4
            session.shouldOptimizeForNetworkUse = true
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        sessionRef.exportAsynchronously {
                            switch sessionRef.status {
                            case .completed: continuation.resume()
                            case .cancelled: continuation.resume(throwing: CancellationError())
                            default: continuation.resume(throwing: sessionRef.error ?? FileConversionError.unavailable("Export failed"))
                            }
                        }
                    }
                } onCancel: {
                    sessionRef.cancelExport()
                }
                return
            } catch {
                lastError = error
                if error is CancellationError { throw error }
                try? FileManager.default.removeItem(at: output)
            }
        }
        throw lastError
    }

    /// PDFKit edge — renders selected pages at `options.dpi` (default 144).
    /// A multi-page selection turns the staged output into a folder holding
    /// `page-N.<ext>`; a single page writes the staged file itself.
    private static func convertPDFToImage(input: URL, output: URL, ext: String, options: ConversionOptions) throws {
        guard let document = PDFDocument(url: input), document.pageCount > 0 else {
            throw FileConversionError.unavailable("Could not open PDF")
        }
        let indexes = parsePageSelection(options.pages, pageCount: document.pageCount)
        let scale = max(0.5, min((options.dpi ?? 144) / 72.0, 8))
        let isJPEG = ext == "jpg" || ext == "jpeg"
        let multiplePages = indexes.count > 1
        if multiplePages {
            try FileManager.default.removeItem(at: output)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let whiteColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let bitmapInfo = isJPEG ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        let uti = (isJPEG ? UTType.jpeg : UTType.png).identifier as CFString
        let props: CFDictionary? = (isJPEG && options.quality != nil)
            ? ([kCGImageDestinationLossyCompressionQuality: options.quality!] as CFDictionary)
            : nil

        for pageIndex in indexes {
            try autoreleasepool {
                try Task.checkCancellation()
                guard let page = document.page(at: pageIndex) else { return }
                let bounds = page.bounds(for: .mediaBox)
                let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
                guard width > 0, height > 0,
                      let context = CGContext(
                          data: nil, width: width, height: height,
                          bitsPerComponent: 8, bytesPerRow: 0,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else { throw FileConversionError.unavailable("Could not render page \(pageIndex + 1)") }
                context.setFillColor(whiteColor)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.translateBy(x: -bounds.minX * scale, y: -bounds.minY * scale)
                context.scaleBy(x: scale, y: scale)
                page.draw(with: .mediaBox, to: context)
                guard let image = context.makeImage() else { throw FileConversionError.unavailable("Could not render page \(pageIndex + 1)") }

                let pageOutput = multiplePages ? output.appendingPathComponent("page-\(pageIndex + 1).\(ext)") : output
                guard let destination = CGImageDestinationCreateWithURL(pageOutput as CFURL, uti, 1, nil) else {
                    throw FileConversionError.unavailable("Could not write page \(pageIndex + 1)")
                }
                CGImageDestinationAddImage(destination, image, props)
                guard CGImageDestinationFinalize(destination) else { throw FileConversionError.unavailable("Could not write page \(pageIndex + 1)") }
            }
        }
    }

    /// Parses "1-3", "2,4", "all"/nil into page indexes (clamped to pageCount,
    /// capped at 50 pages).
    private static func parsePageSelection(_ pages: String?, pageCount: Int) -> [Int] {
        let cap = min(pageCount, 50)
        guard let pages, pages.trimmingCharacters(in: .whitespaces).isEmpty == false else {
            return Array(0..<cap)
        }
        var result: [Int] = []
        for part in pages.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if let dash = trimmed.firstIndex(of: "-") {
                let start = Int(trimmed[..<dash]) ?? 0
                let end = Int(trimmed[trimmed.index(after: dash)...]) ?? 0
                let lower = max(start, 1)
                let upper = min(end, pageCount)
                if upper >= lower { result.append(contentsOf: lower...upper) }
            } else if let n = Int(trimmed) {
                result.append(n)
            }
        }
        let resolved = result.compactMap { n -> Int? in
            let i = n - 1
            return (i >= 0 && i < cap) ? i : nil
        }
        return resolved.isEmpty ? Array(0..<cap) : resolved
    }

    /// PDFKit edge — extracts text with `PDFDocument.string`.
    private static func convertPDFToText(input: URL, output: URL) throws {
        guard let document = PDFDocument(url: input), let text = document.string else {
            throw FileConversionError.unavailable("Could not read text from PDF")
        }
        try text.write(to: output, atomically: true, encoding: .utf8)
    }

    /// PDFKit edge — writes a subset of pages (`options.pages`, e.g. "1-3") as a
    /// new PDF; `stripMetadata` clears document attributes.
    private static func convertPDFPages(input: URL, output: URL, options: ConversionOptions) throws {
        guard let document = PDFDocument(url: input), document.pageCount > 0 else {
            throw FileConversionError.unavailable("Could not open PDF")
        }
        let indexes = parsePageSelection(options.pages, pageCount: document.pageCount)
        let reduced = PDFDocument()
        for (position, pageIndex) in indexes.enumerated() {
            guard let page = document.page(at: pageIndex) else { continue }
            reduced.insert(page, at: position)
        }
        guard reduced.pageCount > 0 else {
            throw FileConversionError.unavailable("No pages selected")
        }
        if options.stripMetadata { reduced.documentAttributes = [:] }
        guard reduced.write(to: output) else {
            throw FileConversionError.unavailable("Could not write PDF")
        }
    }

    /// Combines several sources into one PDF — PDF pages and/or image files
    /// (each image becomes one page at native size). Used when multiple
    /// sources share the pdf target.
    public static func mergeToPDF(sources: [URL], into output: URL, options: ConversionOptions) async throws {
        let merged = PDFDocument()
        var position = 0
        for source in sources {
            try autoreleasepool {
                try Task.checkCancellation()
                let ext = ConversionGraph.normalizedExtension(of: source)
                if ext == "pdf" {
                    guard let document = PDFDocument(url: source) else {
                        throw FileConversionError.unavailable("Could not open \(source.lastPathComponent)")
                    }
                    for pageIndex in parsePageSelection(options.pages, pageCount: document.pageCount) {
                        guard let page = document.page(at: pageIndex) else { continue }
                        merged.insert(page, at: position)
                        position += 1
                    }
                } else {
                    guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                        throw FileConversionError.unavailable("Could not read \(source.lastPathComponent)")
                    }
                    guard let page = PDFPage(image: NSImage(cgImage: image, size: .zero)) else { return }
                    merged.insert(page, at: position)
                    position += 1
                }
            }
        }
        guard merged.pageCount > 0 else {
            throw FileConversionError.unavailable("No pages to merge")
        }
        if options.stripMetadata { merged.documentAttributes = [:] }
        guard merged.write(to: output) else {
            throw FileConversionError.unavailable("Could not write merged PDF")
        }
    }

    /// Whether several sources should combine into one pdf rather than convert
    /// per-file: all pdfs/images sharing the pdf target.
    public static func shouldMergeForPDFTarget(sources: [URL], target: FileConversionTarget) -> Bool {
        guard target.outputExtension == "pdf", sources.count > 1 else { return false }
        let mergeable = Set(["pdf"]).union(imageReadExtsForMerge)
        return sources.allSatisfy { mergeable.contains(ConversionGraph.normalizedExtension(of: $0)) }
    }

    private static let imageReadExtsForMerge = ConversionGraph.imageReadExts

    /// CSV/TSV ↔ JSON, implemented in Foundation (no dependency).
    private static func convertStructured(input: URL, output: URL, from: String, to: String) throws {
        if to == "json" {
            let text = try String(contentsOf: input, encoding: .utf8)
            let delimiter: UInt8 = from == "tsv" ? 0x09 : 0x2C
            let rows = parseDelimited(text, delimiter: delimiter)
            guard let header = rows.first, rows.count > 1 else {
                // Header-only or empty file → empty array.
                try "[]\n".write(to: output, atomically: true, encoding: .utf8)
                return
            }
            let columnCount = header.count
            var objects: [[String: String]] = []
            objects.reserveCapacity(rows.count - 1)
            for rowIndex in 1..<rows.count {
                let row = rows[rowIndex]
                let limit = min(columnCount, row.count)
                var obj = Dictionary<String, String>(minimumCapacity: limit)
                for i in 0..<limit {
                    obj[header[i]] = row[i]
                }
                objects.append(obj)
            }
            let data = try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: output)
        } else {
            // json → csv/tsv
            let delimiter: UInt8 = to == "tsv" ? 0x09 : 0x2C
            let data = try Data(contentsOf: input)
            let json = try JSONSerialization.jsonObject(with: data)
            var columns: [String] = []
            var rows: [[String: Any]] = []
            if let array = json as? [[String: Any]] {
                rows = array
                var keySet = Set<String>()
                if let first = array.first { keySet.reserveCapacity(first.count) }
                for row in array {
                    for key in row.keys { keySet.insert(key) }
                }
                columns = keySet.sorted()
            } else if let dict = json as? [String: Any] {
                columns = ["key", "value"]
                rows = dict.sorted { $0.key < $1.key }.map { ["key": $0.key, "value": $0.value] }
            } else if let array = json as? [Any] {
                columns = ["value"]
                rows = array.map { ["value": $0] }
            } else {
                throw FileConversionError.unavailable("JSON must be an array or object")
            }
            var out = Data()
            out.reserveCapacity(max(data.count, 1024))
            for (index, col) in columns.enumerated() {
                if index > 0 { out.append(delimiter) }
                appendEscapedDelimited(col, delimiter: delimiter, to: &out)
            }
            for row in rows {
                out.append(0x0A)
                for (index, col) in columns.enumerated() {
                    if index > 0 { out.append(delimiter) }
                    guard let value = row[col], !(value is NSNull) else { continue }
                    if let string = value as? String {
                        appendEscapedDelimited(string, delimiter: delimiter, to: &out)
                    } else if let number = value as? NSNumber {
                        if CFGetTypeID(number) == CFBooleanGetTypeID() {
                            out.append(contentsOf: number.boolValue ? Self.trueBytes : Self.falseBytes)
                        } else {
                            appendEscapedDelimited(number.stringValue, delimiter: delimiter, to: &out)
                        }
                    } else if let nested = value as? [String: Any], let d = try? JSONSerialization.data(withJSONObject: nested) {
                        appendEscapedDelimited(d, delimiter: delimiter, to: &out)
                    } else if let arr = value as? [Any], let d = try? JSONSerialization.data(withJSONObject: arr) {
                        appendEscapedDelimited(d, delimiter: delimiter, to: &out)
                    } else {
                        appendEscapedDelimited(scalarText(value), delimiter: delimiter, to: &out)
                    }
                }
            }
            try out.write(to: output, options: .atomic)
        }
    }

    private static let trueBytes: [UInt8] = [0x74, 0x72, 0x75, 0x65]
    private static let falseBytes: [UInt8] = [0x66, 0x61, 0x6C, 0x73, 0x65]

    /// Minimal correct RFC-4180-style parser: quoted fields, "" escapes,
    /// embedded newlines, \r\n endings, operating directly on UTF-8 bytes.
    private static func parseDelimited(_ text: String, delimiter: UInt8) -> [[String]] {
        var copy = text
        return copy.withUTF8 { bytes in
            var rows: [[String]] = []
            var row: [String] = []
            var scratch: [UInt8] = []
            var expectedColumns = 0
            let count = bytes.count
            var i = 0
            if count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
                i = 3
            }

            var inQuotes = false
            var sliceStart = i
            var sliceEnd = i
            var hasSlice = false
            var usingScratch = false
            var fieldHasBytes = false

            @inline(__always)
            func emitField() -> String {
                defer {
                    scratch.removeAll(keepingCapacity: true)
                    usingScratch = false
                    hasSlice = false
                    fieldHasBytes = false
                    sliceStart = i + 1
                    sliceEnd = i + 1
                }
                if usingScratch {
                    return String(decoding: scratch, as: UTF8.self)
                }
                if hasSlice && sliceEnd > sliceStart {
                    return String(decoding: bytes[sliceStart..<sliceEnd], as: UTF8.self)
                }
                return ""
            }

            @inline(__always)
            func flushRow() {
                row.append(emitField())
                if row.count > 1 || row.first?.isEmpty == false {
                    if expectedColumns == 0 { expectedColumns = row.count }
                    rows.append(row)
                }
                row = []
                if expectedColumns > 0 { row.reserveCapacity(expectedColumns) }
            }

            @inline(__always)
            func appendByte(_ byte: UInt8) {
                if usingScratch {
                    scratch.append(byte)
                } else if !hasSlice {
                    sliceStart = i
                    sliceEnd = i + 1
                    hasSlice = true
                } else if sliceEnd == i {
                    sliceEnd = i + 1
                } else {
                    scratch.append(contentsOf: bytes[sliceStart..<sliceEnd])
                    scratch.append(byte)
                    usingScratch = true
                }
                fieldHasBytes = true
            }

            while i < count {
                let c = bytes[i]
                if inQuotes {
                    if c == 0x22 {
                        let next = i + 1
                        if next < count && bytes[next] == 0x22 {
                            appendByte(0x22)
                            i = next
                        } else {
                            inQuotes = false
                        }
                    } else {
                        appendByte(c)
                    }
                } else if c == 0x22 && !fieldHasBytes {
                    inQuotes = true
                } else if c == delimiter {
                    row.append(emitField())
                } else if c == 0x0A || c == 0x0D {
                    if c == 0x0D {
                        let next = i + 1
                        if next < count && bytes[next] == 0x0A { i = next }
                    }
                    flushRow()
                } else {
                    appendByte(c)
                }
                i += 1
            }

            if fieldHasBytes || row.isEmpty == false {
                flushRow()
            }
            return rows
        }
    }

    private static func scalarText(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        return "\(value)"
    }

    private static func appendEscapedDelimited(_ value: String, delimiter: UInt8, to out: inout Data) {
        let handled = value.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            appendEscapedDelimited(buffer, delimiter: delimiter, to: &out)
            return true
        }
        if handled != true {
            var copy = value
            copy.withUTF8 { appendEscapedDelimited($0, delimiter: delimiter, to: &out) }
        }
    }

    private static func appendEscapedDelimited(_ data: Data, delimiter: UInt8, to out: inout Data) {
        data.withUnsafeBytes { raw in
            appendEscapedDelimited(raw.bindMemory(to: UInt8.self), delimiter: delimiter, to: &out)
        }
    }

    private static func appendEscapedDelimited(_ bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8, to out: inout Data) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        var needsQuotes = false
        for byte in bytes {
            if byte == delimiter || byte == 0x22 || byte == 0x0A || byte == 0x0D {
                needsQuotes = true
                break
            }
        }
        if !needsQuotes {
            out.append(base, count: bytes.count)
            return
        }
        out.append(0x22)
        var chunkStart = 0
        for i in 0..<bytes.count where bytes[i] == 0x22 {
            out.append(base + chunkStart, count: i - chunkStart + 1)
            out.append(0x22)
            chunkStart = i + 1
        }
        if chunkStart < bytes.count {
            out.append(base + chunkStart, count: bytes.count - chunkStart)
        }
        out.append(0x22)
    }

    /// Archive edges: `* → zip/tar.gz` handled here; extraction routes through
    /// `extractArchive` (called directly from convert since output is a dir).
    private static func convertArchive(input: URL, output: URL, ext: String) async throws {
        if ext == "zip" {
            try await run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", input.path, output.path])
        } else {
            // tar.gz — run from the parent dir so the archive stores clean names.
            let parent = input.deletingLastPathComponent()
            try await run("/usr/bin/tar", ["-czf", output.path, "-C", parent.path, "./" + input.lastPathComponent])
        }
    }

    /// Extracts an archive into a unique sibling directory. Stages into a
    /// dotfile dir first, then moves — same contract as ArtifactStore.
    private static func extractArchive(sourceURL: URL, into folder: URL) async throws -> URL {
        let base = sourceURL.deletingPathExtensionIfCompound().lastPathComponent
        var index = 1
        var destination: URL
        repeat {
            let suffix = index == 1 ? "" : " \(index)"
            destination = folder.appendingPathComponent("\(base)-extracted\(suffix)", isDirectory: true)
            index += 1
        } while FileManager.default.fileExists(atPath: destination.path)

        let staged = folder.appendingPathComponent(".\(destination.lastPathComponent).foundry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)

        do {
            let ext = ConversionGraph.normalizedExtension(of: sourceURL)
            if ext == "zip" {
                try await run("/usr/bin/ditto", ["-x", "-k", sourceURL.path, staged.path])
            } else {
                try await run("/usr/bin/tar", ["-xf", sourceURL.path, "-C", staged.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        try FileManager.default.moveItem(at: staged, to: destination)
        return destination
    }

    /// Vision OCR edge — accurate recognition, language correction on.
    private static func convertVisionOCR(input: URL, output: URL) async throws {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw FileConversionError.unavailable("Could not read image for OCR")
        }
        let recognized = try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }.value
        try recognized.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
    }

    private static func convertFFmpeg(input: URL, output: URL, ext: String, options: ConversionOptions) async throws {
        let ffmpeg = try await locateExecutable(.ffmpeg)
        var args = ["-hide_banner", "-y", "-i", input.path]
        if let kbps = options.audioBitrateKbps, ConversionGraph.audioExts.contains(ext) {
            args += ["-b:a", "\(kbps)k"]
        }
        if let quality = options.quality, ConversionGraph.videoExts.contains(ext) {
            // 1.0 → CRF 18 (visually lossless), 0 → CRF 28 (small).
            args += ["-crf", String(Int((28.0 - quality * 10.0).rounded()))]
        }
        if options.stripMetadata { args += ["-map_metadata", "-1"] }
        if ext == "mp4" { args += ["-movflags", "+faststart"] }
        args.append(output.path)
        try await run(ffmpeg, args)
    }

    private static func convertImageMagick(input: URL, output: URL, ext: String, options: ConversionOptions) async throws {
        let magick = try await locateExecutable(.imageMagick)
        var args = [input.path]
        if let maxPixel = options.maxPixelSize { args += ["-resize", "\(maxPixel)x\(maxPixel)>"] }
        if options.stripMetadata { args += ["-auto-orient", "-strip"] }
        if let quality = options.quality, lossyImageExts.contains(ext) {
            args += ["-quality", String(Int((quality * 100).rounded()))]
        }
        args.append(output.path)
        try await run(magick, args)
    }

    private static func convertPandoc(input: URL, output: URL, ext: String) async throws {
        let pandoc = try await locateExecutable(.pandoc)
        var args = [input.path]
        // Format hints where extension detection is ambiguous.
        let inputExt = ConversionGraph.normalizedExtension(of: input)
        if ["docbook", "dbk"].contains(inputExt) { args += ["-f", "docbook"] }
        switch ext {
        case "txt": args += ["-t", "plain"]
        case "tex": args += ["-t", "latex"]
        default: break
        }
        if ["html", "epub", "docx", "odt"].contains(ext) { args.append("-s") }
        args += ["-o", output.path]
        try await run(pandoc, args)
    }

    private static func convertSoffice(input: URL, output: URL, ext: String) async throws {
        let soffice = try await locateExecutable(.soffice)
        let temporaryFolder = FileManager.default.temporaryDirectory.appendingPathComponent("Foundry-Conversion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryFolder) }
        try await run(soffice, ["--headless", "--convert-to", sofficeFormat(ext), "--outdir", temporaryFolder.path, input.path])
        let generated = temporaryFolder.appendingPathComponent(input.deletingPathExtension().lastPathComponent + "." + ext)
        guard FileManager.default.fileExists(atPath: generated.path) else {
            throw FileConversionError.unavailable("LibreOffice did not produce the expected output.")
        }
        try FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: generated, to: output)
    }

    private static func sofficeFormat(_ ext: String) -> String {
        switch ext {
        case "txt": return "txt:Text"
        case "csv": return "csv:Text - txt - csv (StarCalc)"
        default: return ext
        }
    }

    // MARK: - Helpers

    private static func locateExecutable(_ engine: ConversionEngine) async throws -> String {
        let locator = ExecutableLocator()
        if let found = try locator.locate(name: engine.executableName ?? "", candidates: engine.candidatePaths,
            environment: ProcessInfo.processInfo.environment) {
            return found.path
        }
        throw FileConversionError.unavailable("\(engine.displayName) is not installed")
    }

    private static func run(_ path: String, _ arguments: [String]) async throws {
        let result = try await ProcessRunner.run(path: path, arguments: arguments, timeout: 30 * 60)
        guard result.succeeded else {
            if result.timedOut {
                throw NSError(domain: "FoundryConversion", code: 124, userInfo: [NSLocalizedDescriptionKey: "Conversion timed out."])
            }
            let output = result.stderr.isEmpty ? result.stdout : result.stderr
            let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "FoundryConversion", code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "Conversion failed" : message])
        }
    }

    /// The collision-free output URL a conversion would write — also used by
    /// the merge path in FileConversionState.
    public static func destination(for sourceURL: URL, ext: String, in folder: URL, options: ConversionOptions = .standard) -> URL {
        uniqueDestination(for: sourceURL, ext: ext, in: folder, options: options)
    }

    private static func uniqueDestination(for sourceURL: URL, ext: String, in folder: URL, options: ConversionOptions) -> URL {
        let stem = renderNameTemplate(options.nameTemplate, source: sourceURL, ext: ext)
        let firstName = ext.isEmpty ? stem : "\(stem).\(ext)"
        let firstCandidate = folder.appendingPathComponent(firstName)
        if FileManager.default.fileExists(atPath: firstCandidate.path) == false {
            return firstCandidate
        }
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)).map(Set.init)
        var index = 2
        while true {
            let name = ext.isEmpty ? "\(stem) \(index)" : "\(stem) \(index).\(ext)"
            if existing?.contains(name) != true {
                let candidate = folder.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) == false { return candidate }
            }
            index += 1
        }
    }

    private static let nameStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static let invalidFilenameBytes: Set<UInt8> = [
        0x5C, 0x2F, 0x3A, 0x2A, 0x3F, 0x22, 0x3C, 0x3E, 0x7C,
    ]

    /// Renders `options.nameTemplate` — tokens `{name}`, `{date}`, `{ext}`.
    /// An empty or nameless template falls back to the source basename.
    public static func renderNameTemplate(_ template: String?, source: URL, ext: String, now: Date = Date()) -> String {
        let original = source.deletingPathExtensionIfCompound().lastPathComponent
        guard let template, template.contains("{name}") else { return original }
        var rendered = template.replacingOccurrences(of: "{name}", with: original)
        if rendered.contains("{date}") {
            rendered = rendered.replacingOccurrences(of: "{date}", with: nameStampFormatter.string(from: now))
        }
        if rendered.contains("{ext}") {
            rendered = rendered.replacingOccurrences(of: "{ext}", with: ext)
        }
        if rendered.utf8.contains(where: { invalidFilenameBytes.contains($0) }) {
            rendered = String(decoding: rendered.utf8.map { invalidFilenameBytes.contains($0) ? 0x2D : $0 }, as: UTF8.self)
        }
        rendered = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        return rendered.isEmpty ? original : rendered
    }

    static func title(for ext: String) -> String {
        switch ext {
        case "jpg": return "JPEG"
        case "txt": return "Plain Text"
        case "rtf": return "Rich Text"
        case "html": return "HTML"
        case "doc": return "Word .doc"
        case "docx": return "Word .docx"
        case "odt": return "OpenDocument"
        case "wordml": return "Word XML"
        case "md": return "Markdown"
        case "epub": return "EPUB"
        case "rst": return "reStructuredText"
        case "tex": return "LaTeX"
        case "jp2": return "JPEG 2000"
        case "mp3": return "MP3"
        case "plist": return "Property List"
        case "json": return "JSON"
        case "csv": return "CSV"
        case "tsv": return "TSV"
        case "zip": return "ZIP Archive"
        case "tar.gz": return "TAR.GZ Archive"
        case "extract": return "Extract contents"
        case "srt": return "SubRip Subtitle"
        case "vtt": return "WebVTT Subtitle"
        case "tar": return "TAR"
        default: return ext.uppercased()
        }
    }

    static func category(for ext: String) -> FileConversionTarget.Category {
        switch ext {
        case "ico", "icns": return .icon
        case "pdf": return .pdf
        case "zip", "tar.gz", "tar", ConversionGraph.extractExt: return .archive
        case "json", "plist", "csv", "tsv", "srt", "vtt": return .data
        case "png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "bmp", "webp", "avif", "jp2", "svg",
             "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "raf", "pef", "srw", "psd", "tga":
            return .photo
        case "mp3", "m4a", "wav", "aif", "aiff", "caf", "aac", "flac", "ogg", "opus", "wma", "m4b":
            return .music
        case "mp4", "mov", "m4v", "mkv", "webm", "avi", "mpg", "mpeg", "ts", "mts", "vob":
            return .video
        default: return .document
        }
    }

    private static func sortTargets(_ targets: [FileConversionTarget]) -> [FileConversionTarget] {
        targets.sorted { lhs, rhs in
            let left = categoryOrder[lhs.category] ?? 99
            let right = categoryOrder[rhs.category] ?? 99
            if left == right {
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            return left < right
        }
    }

    private static let categoryOrder: [FileConversionTarget.Category: Int] = [
        .photo: 0, .icon: 1, .document: 2, .pdf: 3, .data: 4, .archive: 5, .music: 6, .video: 7,
    ]

    private static func imageMetadata(for url: URL) -> ConversionImageMetadata? {
        guard ConversionGraph.imageReadExts.contains(ConversionGraph.normalizedExtension(of: url)),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
            return nil
        }
        return ConversionImageMetadata(width: width, height: height)
    }
}

private struct ConversionImageMetadata {
    let width: CGFloat
    let height: CGFloat
    var isIconCandidate: Bool { abs(width - height) < 0.5 && width <= 2048 && height <= 2048 }
}

private extension URL {
    /// Strip compound archive suffixes so "a.tar.gz" → base "a".
    func deletingPathExtensionIfCompound() -> URL {
        let lower = lastPathComponent.lowercased()
        if [".tar.gz", ".tar.bz2", ".tar.xz"].contains(where: { lower.hasSuffix($0) }) {
            return deletingPathExtension().deletingPathExtension()
        }
        return deletingPathExtension()
    }
}
