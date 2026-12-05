import Foundation
import ImageIO
import Vision

/// On-device OCR check to skip TVmaze backdrops that have baked-in title text or taglines.
public enum BackdropTextDetector {
    public static func hasText(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return false }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.03

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return false
        }

        var areaSum: CGFloat = 0
        for obs in request.results ?? [] {
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.4 else { continue }
            let stripped = top.string.filter { !$0.isWhitespace }
            guard stripped.count >= 3 else { continue }
            let box = obs.boundingBox
            if box.height > 0.06 { return true }
            areaSum += box.width * box.height
            if areaSum > 0.004 { return true }
        }
        return false
    }
}
