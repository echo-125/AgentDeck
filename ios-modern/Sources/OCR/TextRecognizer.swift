import ImageIO
import UIKit
import Vision

enum TextRecognizer {
    /// Performs offline Vision OCR prioritizing Simplified Chinese and English.
    static func recognize(
        image: UIImage,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let cgImage: CGImage
            if let direct = image.cgImage {
                cgImage = direct
            } else {
                let normalized = ImageProcessor.normalizeAndResize(image: image, maxLongEdge: 2400)
                guard let rendered = normalized.cgImage else {
                    DispatchQueue.main.async {
                        completion(.failure(NSError(
                            domain: "AgentDeck.OCR",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "无法读取图片像素数据"]
                        )))
                    }
                    return
                }
                cgImage = rendered
            }

            let orientation = cgOrientation(from: image.imageOrientation)
            let request = VNRecognizeTextRequest { req, err in
                if let err = err {
                    DispatchQueue.main.async { completion(.failure(err)) }
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                let lines = observations.compactMap { obs in
                    obs.topCandidates(1).first?.string
                }
                let combined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    completion(.success(combined))
                }
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "en-US"]

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private static func cgOrientation(from uiOrientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch uiOrientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
