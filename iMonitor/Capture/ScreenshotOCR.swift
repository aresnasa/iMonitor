//
//  ScreenshotOCR.swift
//  iMonitor
//
//  Text recognition for captured screenshots using the system Vision
//  framework. No network and no third-party OCR: the same engine behind Live
//  Text, with Chinese and English support.
//

import CoreGraphics
import Foundation
import Vision

enum ScreenshotOCR {
    /// Recognizes all text in the image. Calls back on the main queue with the
    /// recognized lines in reading order, or nil when nothing was found.
    static func recognizeText(
        in image: CGImage, completion: @escaping (String?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if #available(macOS 13.0, *) {
                request.automaticallyDetectsLanguage = true
            } else {
                request.recognitionLanguages = ["zh-Hans", "en-US"]
            }

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                AppLogger.error("Capture OCR failed: \(error.localizedDescription)")
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let observations = request.results ?? []
            let sorted = observations.sorted { lhs, rhs in
                // Vision's bounding boxes have a bottom-left origin, so a
                // larger midY is higher on the image. Lines within a few
                // percent of each other are ordered left-to-right; a table
                // row's name and metric cells then stay together.
                if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > 0.02 {
                    return lhs.boundingBox.midY > rhs.boundingBox.midY
                }
                return lhs.boundingBox.minX < rhs.boundingBox.minX
            }
            let lines = sorted.compactMap { $0.topCandidates(1).first?.string }
            let text = lines.joined(separator: "\n")
            DispatchQueue.main.async {
                completion(text.isEmpty ? nil : text)
            }
        }
    }
}
