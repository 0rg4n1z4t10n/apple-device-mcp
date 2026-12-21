import CoreGraphics
import CoreML
import Foundation
import MCPKit
import Vision

/// A piece of text found on screen, in screenshot coordinates (top-left origin).
public struct TextItem: Equatable, Sendable {
    public var text: String
    public var confidence: Double
    public var box: Box

    public var json: JSONValue {
        [
            "text": .string(text),
            "x": .int(Int(box.midX.rounded())),
            "y": .int(Int(box.midY.rounded())),
            "box": [.int(Int(box.x.rounded())), .int(Int(box.y.rounded())), .int(Int(box.width.rounded())), .int(Int(box.height.rounded()))],
            "confidence": .double((confidence * 100).rounded() / 100),
        ]
    }
}

public enum TextRecognizer {
    /// Runs Apple's on-device OCR. Boxes are scaled into a `space`-sized coordinate system.
    public static func recognize(_ image: CGImage, space: Size, fast: Bool = false, languages: [String] = []) throws -> [TextItem] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        if !languages.isEmpty { request.recognitionLanguages = languages }
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            // Machines without a usable GPU or Neural Engine (some VMs) can still run it on the CPU.
            useCPUOnly(request)
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            } catch {
                throw ToolError("Text recognition failed: \(error.localizedDescription)")
            }
        }
        let observations = request.results ?? []
        let items = observations.compactMap { obs -> TextItem? in
            guard let candidate = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox // normalized, bottom-left origin
            return TextItem(text: candidate.string,
                            confidence: Double(candidate.confidence),
                            box: Box(x: b.minX * space.width, y: (1 - b.maxY) * space.height,
                                     width: b.width * space.width, height: b.height * space.height))
        }
        return sortReadingOrder(items)
    }

    @available(macOS, deprecated: 14.0)
    static func useCPUOnlyLegacy(_ request: VNRequest) { request.usesCPUOnly = true }

    static func useCPUOnly(_ request: VNRequest) {
        if let devices = try? request.supportedComputeStageDevices {
            for (stage, list) in devices {
                if let cpu = list.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        } else {
            useCPUOnlyLegacy(request)
        }
    }

    /// Top to bottom, then left to right within a line.
    public static func sortReadingOrder(_ items: [TextItem]) -> [TextItem] {
        items.sorted { a, b in
            let lineTolerance = max(4, min(a.box.height, b.box.height) * 0.5)
            if abs(a.box.midY - b.box.midY) > lineTolerance { return a.box.midY < b.box.midY }
            return a.box.x < b.box.x
        }
    }

    /// Finds the item that best matches `query`: exact (ignoring case and spacing) beats
    /// starts-with beats contains. `index` picks among equally good matches, in reading order.
    static func lettersAndDigits(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    public static func match(_ query: String, in items: [TextItem], index: Int = 0) -> TextItem? {
        func norm(_ s: String) -> String {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let q = norm(query)
        guard !q.isEmpty else { return nil }
        // OCR often reads punctuation differently (dashes, quotes), so letters and digits alone
        // are compared last.
        let qa = lettersAndDigits(q)
        let tiers: [(String) -> Bool] = [
            { $0 == q }, { $0.hasPrefix(q) }, { $0.contains(q) },
            { !qa.isEmpty && lettersAndDigits($0) == qa }, { !qa.isEmpty && lettersAndDigits($0).contains(qa) },
        ]
        for tier in tiers {
            let hits = items.filter { tier(norm($0.text)) }
            if !hits.isEmpty { return index < hits.count ? hits[index] : nil }
        }
        return nil
    }
}
