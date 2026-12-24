// SPDX-License-Identifier: GPL-3.0-or-later
//
// On-device OCR (Vision) for text on photos, screenshots and scans.

import CoreGraphics
import Vision

enum TextRecognizer {
    /// Smallest text the quick pass reads, as a share of the picture's height: signs, headings,
    /// screenshots. A page of A4 photographed whole has lines of about 0.01 and is left to `recognizeSmall`.
    static let quickHeight: Float = 0.02
    static let smallHeight: Float = 0.005
    /// Side of the picture for each pass, pixels on the short edge.
    static let quickSide: CGFloat = 1024
    static let smallSide: CGFloat = 2048

    /// The slow second pass is worth it when the quick one saw some text, or the photo looks like a page.
    static func needsSmallText(quickLength: Int, labels: [(String, Float)]) -> Bool {
        quickLength >= 12 || labels.contains { $0.1 >= 0.3 && pageLabels.contains($0.0) }
    }
    private static let pageLabels: Set<String> = ["document", "printed_page", "paper", "receipt", "handwriting", "newspaper", "menu"]

    /// Second pass: small print, on a picture loaded at `smallSide`.
    static func recognizeSmall(in image: CGImage) -> String { recognize(in: image, minimumTextHeight: smallHeight) }

    /// Returns recognized lines joined by newlines, or "" when there is no text.
    static func recognize(in image: CGImage, minimumTextHeight: Float = quickHeight) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ru-RU", "en-US"]
        request.usesLanguageCorrection = true
        request.minimumTextHeight = minimumTextHeight

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }
}
