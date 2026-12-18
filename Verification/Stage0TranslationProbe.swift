import AppKit
import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import Foundation
import OutputAndCloudKit
import Translation
import TranslationKit
import Vision
import VisionIntelKit

private struct Stage0Fixture {
    let name: String
    let image: CGImage
    let expectedTokens: [String]
    let expectedCells: [[String]]?

    init(name: String, image: CGImage, expectedTokens: [String], expectedCells: [[String]]? = nil) {
        self.name = name
        self.image = image
        self.expectedTokens = expectedTokens
        self.expectedCells = expectedCells
    }
}

private struct Stage0RecognitionMetrics {
    let durationsMs: [Double]
    let recall: Double?
    let orderAccuracy: Double?
    let confidenceMin: Float
    let confidenceMean: Float
    let confidenceMax: Float
    let observationCount: Int
    let tokenCount: Int
    let tokenLosslessRatio: Double
    let tableCount: Int
    let tableCellAccuracy: Double?
}

private func stage0Ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

private func stage0DrawLine(_ context: CGContext, _ text: String, x: CGFloat, y: CGFloat, size: CGFloat, color: CGColor) {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular),
        .foregroundColor: color
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, context)
}

@MainActor
private func stage0Image(
    name: String,
    width: Int,
    height: Int,
    dark: Bool = false,
    p3: Bool = false,
    tableCells: Bool = false,
    painter: (CGContext, [String]) -> Void
) -> Stage0Fixture? {
    let space = p3 ? CGColorSpace(name: CGColorSpace.displayP3)! : CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.setFillColor(dark ? CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1) : CGColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let lines = [
        "Save file 1 using Swift", "打开 Preferences 窗口", "Run swift test --disable-sandbox",
        "Branch main 已推送", "Background Tasks 后台任务", "Read https://example.com/a/b/c",
        "let value = renderPixelBuffer()", "编号 12 个附件", "Version 2.4.1 已发布", "撤销 last edit",
        "Settings 与 Privacy", "Merge feature branch", "OCR 文本识别", "Copy translated output", "完成 final review"
    ]
    painter(context, lines)
    guard let image = context.makeImage() else { return nil }
    let expected = ["Save", "Preferences", "swift", "Branch", "Background", "example.com", "renderPixelBuffer", "12", "2.4.1", "Settings", "Merge", "OCR", "Copy", "final"]
    let cells: [[String]]? = tableCells ? (0..<4).map { row in
        (0..<4).map { column in
            let index = row * 4 + column
            guard lines.indices.contains(index), let first = lines[index].split(separator: " ").first else { return "" }
            return String(first)
        }
    } : nil
    return Stage0Fixture(name: name, image: image, expectedTokens: expected, expectedCells: cells)
}

@MainActor
private func stage0Fixtures() -> [Stage0Fixture] {
    var result: [Stage0Fixture] = []
    let ink = CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 1)
    if let dark = stage0Image(name: "darkIDE12pt", width: 1200, height: 900, dark: true, painter: { context, lines in
        for (index, line) in lines.enumerated() {
            stage0DrawLine(context, line, x: 32, y: 860 - CGFloat(index) * 54, size: 12, color: ink)
        }
    }) {
        result.append(dark)
    }
    if let columns = stage0Image(name: "twoColumnWeb", width: 1200, height: 900, painter: { context, lines in
        for (index, line) in lines.enumerated() {
            let x: CGFloat = index.isMultiple(of: 2) ? 40 : 630
            let row = index / 2
            stage0DrawLine(context, line, x: x, y: 850 - CGFloat(row) * 100, size: 15, color: CGColor(srgbRed: 0.05, green: 0.07, blue: 0.1, alpha: 1))
        }
    }) {
        result.append(columns)
    }
    if let sidebar = stage0Image(name: "sidebarBadges", width: 1000, height: 800, painter: { context, lines in
        for (index, line) in lines.enumerated() {
            let y = 750 - CGFloat(index) * 45
            stage0DrawLine(context, line, x: 30, y: y, size: 14, color: CGColor(srgbRed: 0.08, green: 0.08, blue: 0.1, alpha: 1))
            stage0DrawLine(context, "\(index + 1)", x: 900, y: y, size: 12, color: CGColor(srgbRed: 0.2, green: 0.2, blue: 0.22, alpha: 1))
        }
    }) {
        result.append(sidebar)
    }
    if let table = stage0Image(name: "table", width: 1000, height: 700, tableCells: true, painter: { context, lines in
        context.setStrokeColor(CGColor(srgbRed: 0.45, green: 0.45, blue: 0.48, alpha: 1))
        for row in 0...4 {
            let y = CGFloat(80 + row * 110)
            context.stroke(CGRect(x: 30, y: y, width: 900, height: 1))
        }
        for column in 0...4 {
            let x = CGFloat(30 + column * 225)
            context.stroke(CGRect(x: x, y: 80, width: 1, height: 550))
        }
        for (index, line) in lines.prefix(16).enumerated() {
            let row = index / 4
            let column = index % 4
            stage0DrawLine(context, line, x: CGFloat(40 + column * 225), y: CGFloat(560 - row * 110), size: 11, color: CGColor(srgbRed: 0.05, green: 0.05, blue: 0.08, alpha: 1))
        }
    }) {
        result.append(table)
    }
    if let p3 = stage0Image(name: "displayP3Gradient", width: 1024, height: 1024, p3: true, painter: { context, lines in
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
            colors: [CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 0.8), CGColor(srgbRed: 0.8, green: 0.2, blue: 0.5, alpha: 0.8)] as CFArray,
            locations: nil
        ) else { return }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1024, y: 1024), options: [])
        for (index, line) in lines.enumerated() {
            stage0DrawLine(context, line, x: 30, y: 970 - CGFloat(index) * 60, size: 14, color: CGColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1))
        }
    }) {
        result.append(p3)
    }
    if let mixed = stage0Image(name: "mixed15Lines", width: 1400, height: 1000, painter: { context, lines in
        for (index, line) in lines.enumerated() {
            stage0DrawLine(context, line, x: 40, y: 940 - CGFloat(index) * 60, size: 17, color: CGColor(srgbRed: 0.04, green: 0.05, blue: 0.08, alpha: 1))
        }
    }) {
        result.append(mixed)
    }
    return result
}

private func stage0MapObservations(_ raw: [RecognizedTextObservation]) -> [OCRTextObservation] {
    raw.compactMap { item in
        guard let candidate = item.topCandidates(1).first else { return nil }
        let rect = item.boundingBox.cgRect
        let normalized = CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
        let tokens = OCRService.tokenSubranges(in: candidate.string).compactMap { range -> OCRTextToken? in
            guard let tokenRect = candidate.boundingBox(for: range)?.boundingBox.cgRect else { return nil }
            return OCRTextToken(
                text: String(candidate.string[range]),
                normalizedRect: CGRect(x: tokenRect.minX, y: 1 - tokenRect.maxY, width: tokenRect.width, height: tokenRect.height)
            )
        }
        return OCRTextObservation(text: candidate.string, normalizedRect: normalized, tokens: tokens, confidence: candidate.confidence)
    }
}

private func stage0RecognizedText(_ observations: [OCRTextObservation]) -> String {
    TextLayoutAnalyzer.analyze(observations: observations).orderedPlainText.lowercased()
}

private func stage0Metrics(
    durations: [Duration],
    text: String,
    observations: [OCRTextObservation],
    expected: [String],
    tableCount: Int = 0,
    tableCellAccuracy: Double? = nil
) -> Stage0RecognitionMetrics {
    let expected = expected.map { $0.lowercased() }
    let recalled = expected.filter { text.contains($0) }.count
    var cursor = text.startIndex
    var ordered = 0
    for token in expected {
        guard let range = text.range(of: token, range: cursor..<text.endIndex) else { continue }
        ordered += 1
        cursor = range.upperBound
    }
    let lossless = observations.filter { observation in
        let source = OCRService.tokenSubranges(in: observation.text)
            .map { String(observation.text[$0]) }
            .joined()
        let tokens = observation.tokens.map(\.text).joined()
        return source == tokens
    }.count
    let confidences = observations.map(\.confidence)
    return Stage0RecognitionMetrics(
        durationsMs: durations.map(stage0Ms),
        recall: expected.isEmpty ? nil : Double(recalled) / Double(expected.count),
        orderAccuracy: expected.isEmpty ? nil : Double(ordered) / Double(expected.count),
        confidenceMin: confidences.min() ?? 0,
        confidenceMean: confidences.isEmpty ? 0 : confidences.reduce(0, +) / Float(confidences.count),
        confidenceMax: confidences.max() ?? 0,
        observationCount: observations.count,
        tokenCount: observations.reduce(0) { $0 + $1.tokens.count },
        tokenLosslessRatio: observations.isEmpty ? 0 : Double(lossless) / Double(observations.count),
        tableCount: tableCount,
        tableCellAccuracy: tableCellAccuracy
    )
}

private func stage0DocumentObservations(_ documents: [DocumentObservation], fixture: Stage0Fixture) -> ([OCRTextObservation], Int, Double?) {
    var raw: [RecognizedTextObservation] = []
    var tables = 0
    var cellAccuracy: Double?
    for document in documents {
        raw.append(contentsOf: document.document.text.lines)
        for table in document.document.tables {
            tables += 1
            for row in table.rows {
                for cell in row {
                    raw.append(contentsOf: cell.content.text.lines)
                }
            }
        }
        if let expectedCells = fixture.expectedCells, let table = document.document.tables.first {
            var total = 0
            var correct = 0
            for (row, expectedRow) in expectedCells.enumerated() {
                for (column, expected) in expectedRow.enumerated() where !expected.isEmpty {
                    total += 1
                    let actual = table.cell(row: row, col: column)?.content.text.transcript.lowercased() ?? ""
                    if actual.contains(expected.lowercased()) {
                        correct += 1
                    }
                }
            }
            cellAccuracy = total == 0 ? nil : Double(correct) / Double(total)
        }
    }
    var seen = Set<String>()
    raw = raw.filter { observation in
        let rect = observation.boundingBox.cgRect
        let key = "\(observation.uuid)|\(rect)"
        return seen.insert(key).inserted
    }
    return (stage0MapObservations(raw), tables, cellAccuracy)
}

private func stage0PrintRecognition(_ log: (String) -> Void, fixture: String, method: String, metrics: Stage0RecognitionMetrics) {
    let durations = metrics.durationsMs.map { String(format: "%.3f", $0) }
    let recall = metrics.recall.map { String(format: "%.4f", $0) } ?? "n/a"
    let order = metrics.orderAccuracy.map { String(format: "%.4f", $0) } ?? "n/a"
    let tokenLossless = String(format: "%.4f", metrics.tokenLosslessRatio)
    let tableAccuracy = metrics.tableCellAccuracy.map { String($0) } ?? "n/a"
    let header = "A fixture=\(fixture) method=\(method) durations_ms=\(durations)"
    let quality = " recall=\(recall) order=\(order) confidence=[min:\(metrics.confidenceMin),mean:\(metrics.confidenceMean),max:\(metrics.confidenceMax)]"
    let counts = " observations=\(metrics.observationCount) tokens=\(metrics.tokenCount) token_lossless=\(tokenLossless)"
    log(header + quality + counts + " tables=\(metrics.tableCount) table_cell_accuracy=\(tableAccuracy)")
}

@MainActor
private func stage0RunRecognitionProbe(_ log: @escaping (String) -> Void) async {
    let defaultDocument = RecognizeDocumentsRequest()
    let defaultText = RecognizeTextRequest()
    log("A defaults RecognizeDocumentsRequest.minimumTextHeightFraction=\(defaultDocument.textRecognitionOptions.minimumTextHeightFraction) RecognizeTextRequest.minimumTextHeightFraction=\(defaultText.minimumTextHeightFraction)")

    for fixture in stage0Fixtures() {
        for method in ["text-default", "text-0.006", "documents-default", "documents-0.006"] {
            var durations: [Duration] = []
            var observations: [OCRTextObservation] = []
            var tables = 0
            var cellAccuracy: Double?
            for _ in 0..<3 {
                let start = ContinuousClock.now
                do {
                    if method == "text-default" || method == "text-0.006" {
                        var request = RecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.recognitionLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
                        if method == "text-0.006" {
                            request.minimumTextHeightFraction = 0.006
                        }
                        observations = stage0MapObservations(try await request.perform(on: fixture.image))
                    } else {
                        var request = RecognizeDocumentsRequest()
                        request.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
                        if method == "documents-0.006" {
                            request.textRecognitionOptions.minimumTextHeightFraction = 0.006
                        }
                        let result = try await request.perform(on: fixture.image)
                        (observations, tables, cellAccuracy) = stage0DocumentObservations(result, fixture: fixture)
                    }
                } catch {
                    log("A ERROR fixture=\(fixture.name) method=\(method) error=\(error)")
                }
                durations.append(start.duration(to: .now))
            }
            let text = stage0RecognizedText(observations)
            let measuredCellAccuracy = method.hasPrefix("text-") && fixture.expectedCells != nil ? 0.0 : cellAccuracy
            stage0PrintRecognition(log, fixture: fixture.name, method: method, metrics: stage0Metrics(durations: durations, text: text, observations: observations, expected: fixture.expectedTokens, tableCount: tables, tableCellAccuracy: measuredCellAccuracy))
        }
    }

    do {
        let snapshots = try await CaptureService.captureAllDisplays()
        for snapshot in snapshots {
            let fixture = Stage0Fixture(name: "real-display-\(snapshot.displayID)", image: snapshot.image, expectedTokens: [])
            var durations: [Duration] = []
            var observations: [OCRTextObservation] = []
            for _ in 0..<3 {
                let start = ContinuousClock.now
                var request = RecognizeTextRequest()
                request.recognitionLevel = .accurate
                observations = stage0MapObservations(try await request.perform(on: snapshot.image))
                durations.append(start.duration(to: .now))
            }
            stage0PrintRecognition(log, fixture: fixture.name, method: "text-default-real-only", metrics: stage0Metrics(durations: durations, text: stage0RecognizedText(observations), observations: observations, expected: fixture.expectedTokens))
        }
    } catch {
        log("A real-screen ERROR=\(error)")
    }
}

@MainActor
private func stage0TranslationAvailability() async -> LanguageAvailability.Status {
    await LanguageAvailability(preferredStrategy: .highFidelity).status(
        from: Locale.Language(identifier: "en-US"),
        to: Locale.Language(identifier: "zh-Hans")
    )
}

@MainActor
private func stage0RunBatchProbe(_ log: (String) -> Void) async {
    let lines = (0..<15).map { "保存 file \($0) using Swift" }
    let availability = await stage0TranslationAvailability()
    log("B availability_en_zh_highFidelity=\(availability)")
    guard availability == .installed else { return }
    var serial: [Double] = []
    var batch: [Double] = []
    var serialSummary = "not-run"
    var batchSummary = "not-run"
    for _ in 0..<3 {
        TranslationService.clearCache()
        let serialStart = ContinuousClock.now
        do {
            let current = try await TranslationService.translateBlocks(lines, direction: .chineseToEnglish)
            let unchanged = zip(lines, current.translatedTexts).filter { $0 == $1 }.count
            serialSummary = "count=\(current.translatedTexts.count) unchanged=\(unchanged) first=\(current.translatedTexts.first ?? "")"
        } catch {
            log("B serial ERROR=\(error)")
        }
        serial.append(stage0Ms(serialStart.duration(to: .now)))

        let batchStart = ContinuousClock.now
        do {
            let responses = try await Task.detached {
                let session = TranslationSession(
                    installedSource: Locale.Language(identifier: "zh-Hans"),
                    target: Locale.Language(identifier: "en-US"),
                    preferredStrategy: .highFidelity
                )
                let requests = lines.map { TranslationSession.Request(sourceText: $0, clientIdentifier: $0) }
                return try await session.translations(from: requests)
            }.value
            let unchanged = zip(lines, responses).filter { $0 == $1.targetText }.count
            batchSummary = "count=\(responses.count) unchanged=\(unchanged) first=\(responses.first?.targetText ?? "")"
        } catch {
            log("B batch ERROR=\(error)")
        }
        batch.append(stage0Ms(batchStart.duration(to: .now)))
    }
    log("B mixed_lines=15 current_service_ms=\(serial) one_batch_ms=\(batch)")
    log("B current_summary=\(serialSummary)")
    log("B batch_summary=\(batchSummary)")
}

@MainActor
private func stage0SerialUniqueBlocks(_ lines: [String]) async throws -> [String] {
    try await Task.detached {
        var outputs: [String] = []
        for line in lines {
            let session = TranslationSession(
                installedSource: Locale.Language(identifier: "zh-Hans"),
                target: Locale.Language(identifier: "en-US"),
                preferredStrategy: .highFidelity
            )
            let request = TranslationSession.Request(sourceText: line, clientIdentifier: "0")
            let responses = try await session.translations(from: [request])
            outputs.append(responses.first?.targetText ?? line)
        }
        return outputs
    }.value
}

@MainActor
private func stage0RunControlledBatchProbe(_ log: (String) -> Void) async {
    let lines = (0..<15).map { "第\($0)项 保存 document\($0) 到 folder\($0)" }
    let availability = await stage0TranslationAvailability()
    log("B2 availability_zh_en_highFidelity=\(availability)")
    guard availability == .installed else { return }
    var serial: [Double] = []
    var unified: [Double] = []
    for iteration in 0..<3 {
        TranslationService.clearCache()
        let serialStart = ContinuousClock.now
        var serialOutputs: [String] = []
        do {
            serialOutputs = try await stage0SerialUniqueBlocks(lines)
        } catch {
            log("B2 serial ERROR=\(error)")
        }
        serial.append(stage0Ms(serialStart.duration(to: .now)))

        TranslationService.clearCache()
        let unifiedStart = ContinuousClock.now
        var unifiedOutputs: [String] = []
        do {
            unifiedOutputs = try await TranslationService.translateBlocks(lines, direction: .chineseToEnglish).translatedTexts
        } catch {
            log("B2 unified ERROR=\(error)")
        }
        unified.append(stage0Ms(unifiedStart.duration(to: .now)))
        let equal = serialOutputs == unifiedOutputs
        log("B2 iteration=\(iteration) outputs_equal=\(equal) serial_first=\(serialOutputs.first ?? "") unified_first=\(unifiedOutputs.first ?? "")")
    }
    log("B2 unique_mixed_lines=15 serial_block_ms=\(serial) unified_dedup_batch_ms=\(unified)")
}

@MainActor
private func stage0RunPipelineAndP3Probe(_ log: @escaping (String) -> Void) async {
    guard let fixture = stage0Fixtures().last else { return }
    let availability = await stage0TranslationAvailability()
    log("C availability_en_zh_highFidelity=\(availability)")
    guard availability == .installed else { return }
    for iteration in 0..<3 {
        OCRService.clearCache()
        TranslationService.clearCache()
        let ocrStart = ContinuousClock.now
        do {
            let ocr = try await OCRService.recognize(image: fixture.image)
            let ocrMs = stage0Ms(ocrStart.duration(to: .now))
            let blocks = ocr.blocks.map(\.sourceText)
            let translationStart = ContinuousClock.now
            let batch = try await TranslationService.translateBlocks(blocks, direction: .englishToChinese)
            let translationMs = stage0Ms(translationStart.duration(to: .now))
            let samplingStart = ContinuousClock.now
            _ = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: fixture.image, rects: ocr.blocks.map(\.normalizedRect))
            let samplingMs = stage0Ms(samplingStart.duration(to: .now))

            TranslationService.clearCache()
            let parallelStart = ContinuousClock.now
            async let profiles = TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: fixture.image, rects: ocr.blocks.map(\.normalizedRect))
            _ = try await TranslationService.translateBlocks(blocks, direction: .englishToChinese)
            _ = await profiles
            let parallelMs = stage0Ms(parallelStart.duration(to: .now))
            log("C iteration=\(iteration) ocr_ms=\(ocrMs) translation_ms=\(translationMs) sampling_ms=\(samplingMs) serial_translate_plus_sampling_ms=\(translationMs + samplingMs) async_let_wall_ms=\(parallelMs) requiresDownload=\(batch.requiresDownload)")
        } catch {
            log("C pipeline ERROR=\(error)")
        }
    }

    guard let srgb = stage0Image(name: "sRGB-timing", width: 1024, height: 1024, painter: { context, _ in
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    }), let p3 = stage0Image(name: "P3-timing", width: 1024, height: 1024, p3: true, painter: { context, _ in
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    }) else { return }
    let rects = (0..<10).map { CGRect(x: 0.05, y: 0.05 + Double($0) * 0.08, width: 0.4, height: 0.06) }
    for (name, image) in [("sRGB", srgb.image), ("displayP3", p3.image)] {
        var durations: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            _ = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
            durations.append(stage0Ms(start.duration(to: .now)))
        }
        log("C zero_copy_probe colorSpace=\(name) bits=\(image.bitsPerComponent)/\(image.bitsPerPixel) bitmapInfo=\(image.bitmapInfo.rawValue) durations_ms=\(durations)")
    }
}

@MainActor
private func stage0RunTerminologyProbe(_ log: (String) -> Void) async {
    log("D retired=static_glossaries_removed")
}

@MainActor
private func stage2HighDensityFixtures() -> [Stage0Fixture] {
    var fixtures = stage0Fixtures()
    if let retina = stage0Image(name: "retina4KIDESidebar", width: 3840, height: 2160, dark: true, painter: { context, lines in
        for index in 0..<36 {
            let column = index % 2
            let row = index / 2
            stage0DrawLine(context, lines[index % lines.count], x: CGFloat(40 + column * 1800), y: 2080 - CGFloat(row) * 110, size: 9, color: CGColor(srgbRed: 0.9, green: 0.92, blue: 0.95, alpha: 1))
        }
    }) {
        fixtures.append(retina)
    }
    if let denseTable = stage0Image(name: "denseStatusTable", width: 2560, height: 1600, painter: { context, lines in
        context.setStrokeColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.55, alpha: 1))
        for row in 0..<30 {
            let y = CGFloat(30 + row * 50)
            context.stroke(CGRect(x: 20, y: y, width: 2500, height: 1))
            stage0DrawLine(context, lines[row % lines.count], x: 30, y: y + 8, size: 10, color: CGColor(srgbRed: 0.08, green: 0.08, blue: 0.1, alpha: 1))
            stage0DrawLine(context, "\(row)", x: 2480, y: y + 8, size: 9, color: CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        }
    }) {
        fixtures.append(denseTable)
    }
    if let badgedWeb = stage0Image(name: "badgedWeb", width: 2560, height: 1440, painter: { context, lines in
        for index in 0..<32 {
            let column = index % 2
            let row = index / 2
            let y = 1360 - CGFloat(row) * 80
            stage0DrawLine(context, lines[index % lines.count], x: CGFloat(35 + column * 1250), y: y, size: 10, color: CGColor(srgbRed: 0.06, green: 0.07, blue: 0.1, alpha: 1))
            stage0DrawLine(context, "\(index)", x: CGFloat(1200 + column * 1250), y: y, size: 8, color: CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        }
    }) {
        fixtures.append(badgedWeb)
    }
    return fixtures
}

@MainActor
private func stage2RunA3Probe(_ log: @escaping (String) -> Void) async {
    var fixtures = stage2HighDensityFixtures()
    do {
        let snapshots = try await CaptureService.captureAllDisplays()
        fixtures.append(contentsOf: snapshots.map {
            Stage0Fixture(name: "real-display-\($0.displayID)", image: $0.image, expectedTokens: [])
        })
    } catch {
        log("A3 real-screen ERROR=\(error)")
    }
    for fixture in fixtures {
        for method in ["default", "0.006"] {
            for round in -1..<3 {
                var request = RecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
                if method == "0.006" {
                    request.minimumTextHeightFraction = 0.006
                }
                let start = ContinuousClock.now
                do {
                    let raw = try await request.perform(on: fixture.image)
                    let observations = stage0MapObservations(raw)
                    let elapsed = stage0Ms(start.duration(to: .now))
                    if round < 0 {
                        log("A3 fixture=\(fixture.name) method=\(method) warmup_ms=\(elapsed)")
                        continue
                    }
                    let metrics = stage0Metrics(durations: [], text: stage0RecognizedText(observations), observations: observations, expected: fixture.expectedTokens)
                    let lowConfidence = observations.filter { $0.confidence < 0.5 }.count
                    let singleCharacters = observations.filter { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count == 1 }.count
                    let recall = metrics.recall.map { String($0) } ?? "n/a"
                    let order = metrics.orderAccuracy.map { String($0) } ?? "n/a"
                    log("A3 fixture=\(fixture.name) method=\(method) iteration=\(round) duration_ms=\(elapsed) observations=\(observations.count) low_confidence=\(lowConfidence) single_character=\(singleCharacters) recall=\(recall) order=\(order)")
                } catch {
                    log("A3 fixture=\(fixture.name) method=\(method) iteration=\(round) ERROR=\(error)")
                }
            }
        }
    }
}

@MainActor
private func stage2NativeSkipTranslationOutputs(_ lines: [String]) async throws -> [String] {
    try await Task.detached {
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: "zh-Hans"),
            target: Locale.Language(identifier: "en-US"),
            preferredStrategy: .highFidelity
        )
        let requests = lines.enumerated().map { index, line in
            let attributed = TranslationTerminology.attributedSourceForTranslation(line, targetIsChinese: false)
                ?? AttributedString(line)
            return TranslationSession.Request(sourceText: attributed, clientIdentifier: String(index))
        }
        let responses = try await session.translations(from: requests)
        return responses.map(\.targetText)
    }.value
}

@MainActor
private func stage2RunC2Probe(_ log: @escaping (String) -> Void) async {
    let unique = (0..<15).map { "第\($0)项 保存 document\($0) 到 folder\($0)" }
    let software = [
        "Open README.md in AirCap",
        "Run swift test --disable-sandbox",
        "使用 RenderLayerMask 渲染文本",
        "保存 CaptureStore.swift 到 Desktop",
        "打开 https://example.com/a/b",
        "Upload AirCap.png using UploadTask",
        "请用 Terminal 执行 git status",
        "将 OutputAndCloudKit.framework 放入 Build 目录",
        "点击 Settings 后打开 Privacy & Security",
        "把 main 分支推送到 origin"
    ]
    let lines = unique + software
    let availability = await LanguageAvailability(preferredStrategy: .highFidelity).status(
        from: Locale.Language(identifier: "zh-Hans"),
        to: Locale.Language(identifier: "en-US")
    )
    log("C2 availability_zh_en_highFidelity=\(availability)")
    guard availability == .installed else { return }
    var path1Durations: [Double] = []
    var path2Durations: [Double] = []
    for iteration in 0..<3 {
        TranslationService.clearCache()
        let firstStart = ContinuousClock.now
        var path1: [String] = []
        do {
            path1 = try await TranslationService.translateBlocks(lines, direction: .chineseToEnglish).translatedTexts
        } catch {
            log("C2 iteration=\(iteration) path1 ERROR=\(error)")
        }
        path1Durations.append(stage0Ms(firstStart.duration(to: .now)))

        TranslationService.clearCache()
        let secondStart = ContinuousClock.now
        var path2: [String] = []
        do {
            path2 = try await stage2NativeSkipTranslationOutputs(lines)
        } catch {
            log("C2 iteration=\(iteration) path2 ERROR=\(error)")
        }
        path2Durations.append(stage0Ms(secondStart.duration(to: .now)))
        var tokenCount = 0
        var preservedCount = 0
        for (index, line) in lines.enumerated() {
            let tokens = TranslationTerminology.protectedSpans(in: line).map { String(line[$0]) }
            let output = path2.indices.contains(index) ? path2[index] : ""
            let preserved = tokens.filter { output.contains($0) }.count
            tokenCount += tokens.count
            preservedCount += preserved
            log("C2 iteration=\(iteration) index=\(index) SOURCE=\(line)")
            log("C2 PATH1=\(path1.indices.contains(index) ? path1[index] : "")")
            log("C2 PATH2=\(output)")
            log("C2 PROTECTED=\(tokens) preserved=\(preserved)/\(tokens.count)")
        }
        let napeInPath1 = path1.contains(where: { $0.contains("Nape of the neck") })
        let napeInPath2 = path2.contains(where: { $0.contains("Nape of the neck") })
        let ratio = tokenCount == 0 ? 0 : Double(preservedCount) / Double(tokenCount)
        log("C2 iteration=\(iteration) path1_ms=\(path1Durations[iteration]) path2_ms=\(path2Durations[iteration]) protected_exact=\(preservedCount)/\(tokenCount) ratio=\(ratio) nape_path1=\(napeInPath1) nape_path2=\(napeInPath2)")
    }
    log("C2 path1_ms=\(path1Durations) path2_ms=\(path2Durations)")
}

@MainActor
func runStage2TranslationProbe() async {
    var lines: [String] = []
    func log(_ line: String) {
        print(line)
        lines.append(line)
    }
    log("Stage2 probe macOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
    await stage2RunA3Probe(log)
    await stage2RunC2Probe(log)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let output = root.appendingPathComponent("Build/Stage2TranslationProbe.log")
    do {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
        print("Stage2 probe log=\(output.path)")
    } catch {
        print("Stage2 probe log write ERROR=\(error)")
    }
    NSApp.terminate(nil)
}

@MainActor
func runStage0TranslationProbe() async {
    var lines: [String] = []
    func log(_ line: String) {
        print(line)
        lines.append(line)
    }
    log("Stage0 probe macOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
    await stage0RunRecognitionProbe(log)
    await stage0RunBatchProbe(log)
    await stage0RunControlledBatchProbe(log)
    await stage0RunPipelineAndP3Probe(log)
    await stage0RunTerminologyProbe(log)
    let output = VerificationPaths.outputURL(filename: "stage0-translation-probe.log")
    do {
        try lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
        print("Stage0 probe log=\(output.path)")
    } catch {
        print("Stage0 probe log write ERROR=\(error)")
    }
    NSApp.terminate(nil)
}


private let stage3EnglishSources = [
    "Artifacts",
    "Terminal",
    "Running background tasks.",
    "Open Terminal to inspect logs",
    "Open Settings and push main to origin",
    "Run swift test --disable-sandbox in Terminal",
    "Put OutputAndCloudKit.framework into Build",
    "已启用 CaptureStore.shared",
    "CaptureStore.swift — 123",
    "Open Sources/AirCapCore/CaptureStore.swift in AirCap",
    "Inspect https://github.com/haixinhu/AirCap with RenderLayerMask",
    "Save AirCap.png using ImageOutputService",
    "Run git -C /Users/huhaixin/AirCap status",
    "Enable .lightHighlighters for TranslationOverlayRenderer",
    "Upload Build/AirCap.app to https://example.com/releases"
]

private let stage3ChineseSources = [
    "第0项 保存 document0 到 folder0",
    "请用 Terminal 执行 git status",
    "把 main 分支推送到 origin",
    "使用 RenderLayerMask 渲染文本",
    "保存 CaptureStore.swift 到 Desktop",
    "打开 https://example.com/a/b",
    "将 OutputAndCloudKit.framework 放入 Build 目录",
    "点击 Settings 后打开 Privacy & Security",
    "请检查 Sources/AirCapCore/CaptureStore.swift 并运行 swift test",
    "把 AirCap.png 上传到 https://example.com/releases"
]

nonisolated private func stage3Availability(
    source: Locale.Language,
    target: Locale.Language,
    strategy: TranslationSession.Strategy
) async -> LanguageAvailability.Status {
    await LanguageAvailability(preferredStrategy: strategy).status(from: source, to: target)
}

private func stage3ExactOccurrences(of token: String, in text: String) -> Int {
    guard !token.isEmpty else { return 0 }
    var count = 0
    var cursor = text.startIndex
    while let range = text.range(of: token, range: cursor..<text.endIndex) {
        count += 1
        cursor = range.upperBound
    }
    return count
}

@MainActor
private func stage3RunDirectionProbe(
    name: String,
    strategyName: String,
    direction: TranslationDirection,
    sources: [String],
    availability: LanguageAvailability.Status,
    log: (String) -> Void
) async {
    guard availability == .installed else {
        log("C3 strategy=\(strategyName) direction=\(name) SKIPPED=language_pack_not_installed")
        return
    }
    for iteration in 0..<3 {
        TranslationService.clearCache()
        do {
            let result = try await TranslationService.translateBlocks(sources, direction: direction)
            if result.requiresDownload {
                log("C3 strategy=\(strategyName) direction=\(name) iteration=\(iteration) REQUIRES_DOWNLOAD=\(result.status)")
                return
            }
            var tokenCount = 0
            var preservedCount = 0
            var sentinelResidualLines = 0
            for (index, source) in sources.enumerated() {
                let translated = result.translatedTexts.indices.contains(index)
                    ? result.translatedTexts[index]
                    : "<MISSING_OUTPUT>"
                let tokens = TranslationTerminology.protectedSpans(in: source).map { String(source[$0]) }
                let preserved = tokens.filter {
                    stage3ExactOccurrences(of: $0, in: source) == stage3ExactOccurrences(of: $0, in: translated)
                }.count
                let sentinelFree = !translated.contains("⟪") && !translated.contains("⟫")
                if !sentinelFree { sentinelResidualLines += 1 }
                tokenCount += tokens.count
                preservedCount += preserved
                log("C3 strategy=\(strategyName) direction=\(name) iteration=\(iteration) index=\(index) SOURCE=\(source)")
                log("C3 TRANSLATION=\(translated)")
                log("C3 PROTECTED=\(tokens) preserved=\(preserved)/\(tokens.count) sentinel_free=\(sentinelFree)")
            }
            let ratio = tokenCount == 0 ? 1.0 : Double(preservedCount) / Double(tokenCount)
            log("C3 strategy=\(strategyName) direction=\(name) iteration=\(iteration) protected_exact=\(preservedCount)/\(tokenCount) ratio=\(ratio) sentinel_residual_lines=\(sentinelResidualLines)")
        } catch {
            log("C3 strategy=\(strategyName) direction=\(name) iteration=\(iteration) ERROR=\(error)")
        }
    }
}

private struct Stage3ParallelMeasurement {
    let translateOnlyMs: Double
    let sampleOnlyMs: Double
    let serialSumMs: Double
    let parallelWallMs: Double
    let translatedCount: Int
    let profileCount: Int
    let requiresDownload: Bool
}

@MainActor
private func stage3MeasureParallelRound(
    image: CGImage,
    rects: [CGRect],
    sources: [String]
) async throws -> Stage3ParallelMeasurement {
    TranslationService.clearCache()
    let translationStart = ContinuousClock.now
    let translation = try await TranslationService.translateBlocks(sources, direction: .englishToChinese)
    let translateOnlyMs = stage0Ms(translationStart.duration(to: .now))
    if translation.requiresDownload {
        return Stage3ParallelMeasurement(
            translateOnlyMs: translateOnlyMs,
            sampleOnlyMs: 0,
            serialSumMs: 0,
            parallelWallMs: 0,
            translatedCount: 0,
            profileCount: 0,
            requiresDownload: true
        )
    }

    let sampleStart = ContinuousClock.now
    _ = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
    let sampleOnlyMs = stage0Ms(sampleStart.duration(to: .now))

    TranslationService.clearCache()
    let parallelStart = ContinuousClock.now
    async let batchTask = TranslationService.translateBlocks(sources, direction: .englishToChinese)
    async let profilesTask = TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
    let batch = try await batchTask
    if batch.requiresDownload {
        return Stage3ParallelMeasurement(
            translateOnlyMs: translateOnlyMs,
            sampleOnlyMs: sampleOnlyMs,
            serialSumMs: translateOnlyMs + sampleOnlyMs,
            parallelWallMs: 0,
            translatedCount: 0,
            profileCount: 0,
            requiresDownload: true
        )
    }
    let profiles = await profilesTask
    let parallelWallMs = stage0Ms(parallelStart.duration(to: .now))
    return Stage3ParallelMeasurement(
        translateOnlyMs: translateOnlyMs,
        sampleOnlyMs: sampleOnlyMs,
        serialSumMs: translateOnlyMs + sampleOnlyMs,
        parallelWallMs: parallelWallMs,
        translatedCount: batch.translatedTexts.count,
        profileCount: profiles.count,
        requiresDownload: false
    )
}

@MainActor
private func stage3RunParallelProbe(
    strategyName: String,
    availability: LanguageAvailability.Status,
    log: (String) -> Void
) async {
    guard availability == .installed else {
        log("C3 strategy=\(strategyName) parallel SKIPPED=language_pack_not_installed")
        return
    }
    guard let fixture = stage0Image(
        name: "stage3-4K-dense-96",
        width: 3840,
        height: 2160,
        p3: true,
        painter: { context, _ in
            let ink = CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1)
            for index in 0..<96 {
                let column = index % 8
                let row = index / 8
                stage3DrawDenseText(
                    context,
                    "Cell \(index) CaptureStore.swift",
                    x: CGFloat(40 + column * 470),
                    y: CGFloat(80 + row * 165),
                    color: ink
                )
            }
        }
    ) else {
        log("C3 strategy=\(strategyName) parallel ERROR=image_creation_failed")
        return
    }
    let rects = (0..<96).map { index in
        CGRect(
            x: 0.01 + Double(index % 8) * 0.122,
            y: 0.025 + Double(index / 8) * 0.076,
            width: 0.105,
            height: 0.055
        )
    }
    let sources = (0..<96).map {
        "Open Settings panel \($0) and inspect CaptureStore.swift"
    }
    do {
        _ = try await stage3MeasureParallelRound(image: fixture.image, rects: rects, sources: sources)
        for iteration in 0..<3 {
            let measurement = try await stage3MeasureParallelRound(image: fixture.image, rects: rects, sources: sources)
            if measurement.requiresDownload {
                log("C3 strategy=\(strategyName) parallel iteration=\(iteration) REQUIRES_DOWNLOAD=true")
                return
            }
            log("C3 strategy=\(strategyName) parallel fixture=\(fixture.name) iteration=\(iteration) rects=\(rects.count) translate_only_ms=\(measurement.translateOnlyMs) sample_only_ms=\(measurement.sampleOnlyMs) serial_sum_ms=\(measurement.serialSumMs) parallel_wall_ms=\(measurement.parallelWallMs) translated=\(measurement.translatedCount) profiles=\(measurement.profileCount)")
        }
    } catch {
        log("C3 strategy=\(strategyName) parallel ERROR=\(error)")
    }
}

private func stage3DrawDenseText(
    _ context: CGContext,
    _ text: String,
    x: CGFloat,
    y: CGFloat,
    color: CGColor
) {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
        .foregroundColor: color
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, context)
}

@MainActor
func runStage3TranslationProbe() async {
    var lines: [String] = []
    func log(_ line: String) {
        print(line)
        lines.append(line)
    }
    log("Stage3.5 probe macOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
    let en = Locale.Language(identifier: "en-US")
    let zh = Locale.Language(identifier: "zh-Hans")
    let strategies: [(String, TranslationSession.Strategy, TranslationStrategyOverride)] = [
        ("highFidelity", .highFidelity, .highFidelity),
        ("lowLatency", .lowLatency, .lowLatency)
    ]
    for (strategyName, sessionStrategy, override) in strategies {
        let enZh = await stage3Availability(source: en, target: zh, strategy: sessionStrategy)
        let zhEn = await stage3Availability(source: zh, target: en, strategy: sessionStrategy)
        log("C3 availability_en_zh_\(strategyName)=\(enZh)")
        log("C3 availability_zh_en_\(strategyName)=\(zhEn)")
        await TranslationService.withTranslationStrategyOverride(override) {
            await stage3RunDirectionProbe(
                name: "en-zh",
                strategyName: strategyName,
                direction: .englishToChinese,
                sources: stage3EnglishSources,
                availability: enZh,
                log: log
            )
            await stage3RunDirectionProbe(
                name: "zh-en",
                strategyName: strategyName,
                direction: .chineseToEnglish,
                sources: stage3ChineseSources,
                availability: zhEn,
                log: log
            )
            await stage3RunParallelProbe(
                strategyName: strategyName,
                availability: enZh,
                log: log
            )
        }
    }

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let output = root.appendingPathComponent("Build/Stage35TranslationProbe.log")
    do {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
        print("Stage3 probe log=\(output.path)")
    } catch {
        print("Stage3 probe log write ERROR=\(error)")
    }
    NSApp.terminate(nil)
}
