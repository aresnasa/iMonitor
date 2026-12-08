//
//  PrivacyRedaction.swift
//  iMonitor
//
//  Privacy protection for recordings. Two layers work together:
//    * manual regions drawn in the recording area selector (always applied),
//    * automatic OCR detection of personal information (emails, phone numbers,
//      ID/card numbers and password/verification keywords) refreshed while a
//      recording runs.
//  Both are baked into every encoded frame as opaque black boxes, so the
//  sensitive pixels never reach the GIF/MP4 file.
//

import AppKit
import Vision

enum PrivacyRedactor {
    /// Draws opaque black boxes over the regions (top-left image pixels).
    static func redacted(_ image: CGImage, regions: [CGRect]) -> CGImage {
        let width = image.width
        let height = image.height
        guard !regions.isEmpty, width > 0, height > 0 else { return image }

        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: bounds)
        context.setFillColor(NSColor.black.cgColor)
        for region in regions {
            let rect = region.integral.intersection(bounds)
            guard rect.width >= 1, rect.height >= 1 else { continue }
            // Regions are top-left based; the bitmap context is bottom-left.
            context.fill(
                CGRect(
                    x: rect.minX,
                    y: CGFloat(height) - rect.maxY,
                    width: rect.width,
                    height: rect.height))
        }
        return context.makeImage() ?? image
    }
}

/// Finds the lines that look like personal information and returns their
/// bounding boxes in the supplied image's top-left pixel coordinates.
enum PrivacyDetector {
    private static let patterns: [NSRegularExpression] = {
        let sources = [
            // Email addresses
            "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}",
            // Mainland mobile numbers
            "(?<!\\d)1[3-9]\\d{9}(?!\\d)",
            // Landline numbers
            "(?<!\\d)0\\d{2,3}-?\\d{7,8}(?!\\d)",
            // PRC ID numbers (18 digits, last may be X)
            "(?<!\\d)\\d{17}[0-9Xx](?!\\d)",
            // 16–19 digit bank cards, optionally separated in groups of four
            "(?<!\\d)(?:\\d{4}[- ]?){3}\\d{4,7}(?!\\d)",
        ]
        return sources.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
    }()

    private static let keywords = [
        "password", "passwd", "pwd", "secret", "token", "api_key", "apikey",
        "api key", "验证码", "密码", "身份证", "手机号", "银行卡", "邮箱",
    ]

    static func isSensitive(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        for pattern in patterns where pattern.firstMatch(in: text, range: range) != nil {
            return true
        }
        let lower = text.lowercased()
        return keywords.contains { lower.contains($0) }
    }

    /// Synchronous Vision pass; call it off the capture thread unless the
    /// caller is deliberately warming up the first recorded frame.
    static func sensitiveRegions(in image: CGImage) -> [CGRect] {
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
            AppLogger.warn("Privacy OCR failed: \(error.localizedDescription)")
            return []
        }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var regions: [CGRect] = []
        for observation in request.results ?? [] {
            guard let text = observation.topCandidates(1).first?.string,
                isSensitive(text)
            else { continue }
            let box = observation.boundingBox
            // Vision is bottom-left based; convert to top-left image pixels and
            // pad slightly so antialiased edges are covered too.
            let rect = CGRect(
                x: box.minX * width,
                y: (1 - box.maxY) * height,
                width: box.width * width,
                height: box.height * height
            ).insetBy(dx: -4, dy: -2)
            regions.append(rect)
        }
        return regions
    }
}
