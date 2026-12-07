//
//  CaptureAnnotation.swift
//  iMonitor
//
//  Annotations drawn over a captured screenshot, plus the AppKit renderer that
//  flattens them into the exported PNG. Coordinates are always in image pixels
//  with a top-left origin; the renderer converts to AppKit's bottom-left space.
//

import AppKit
import CoreImage

enum CaptureTool: String, CaseIterable, Identifiable {
    case rectangle
    case ellipse
    case line
    case arrow
    case pen
    case text
    case pixelate
    case blur
    case solid

    var id: String { rawValue }

    var kind: CaptureAnnotation.Kind {
        switch self {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .line: return .line
        case .arrow: return .arrow
        case .pen: return .pen
        case .text: return .text
        case .pixelate: return .pixelate
        case .blur: return .blur
        case .solid: return .solid
        }
    }

    var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        case .pixelate: return "squareshape.split.2x2"
        case .blur: return "eye.slash"
        case .solid: return "rectangle.fill"
        }
    }

    var help: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        case .line: return "Line"
        case .arrow: return "Arrow"
        case .pen: return "Freehand"
        case .text: return "Text"
        case .pixelate: return "Pixelate (redact)"
        case .blur: return "Blur (redact)"
        case .solid: return "Solid black (redact)"
        }
    }
}

struct CaptureAnnotation: Identifiable {
    enum Kind {
        case rectangle
        case ellipse
        case line
        case arrow
        case pen
        case text
        case pixelate
        case blur
        case solid
    }

    let id = UUID()
    let kind: Kind
    var start: CGPoint
    var end: CGPoint
    var points: [CGPoint] = []
    var text: String = ""
    var color: NSColor
    var lineWidth: CGFloat
    var fontSize: CGFloat = 0
}

enum CaptureAnnotationRenderer {
    /// Pixelates the whole capture once; the editor clips this image to every
    /// redaction rectangle, so the mosaic pattern stays stable while drawing.
    static func pixelatedImage(_ image: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIPixellate") else { return nil }
        let input = CIImage(cgImage: image)
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(max(10, CGFloat(image.width) / 140), forKey: kCIInputScaleKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// Blurs the whole capture once for the blur redaction tool. Clamping the
    /// extent first keeps the frame edges opaque; the radius scales with the
    /// image so text stays unreadable on Retina captures.
    static func blurredImage(_ image: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        let input = CIImage(cgImage: image)
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(max(20, CGFloat(image.width) / 50), forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// Draws the screenshot plus every annotation into a new bitmap at the
    /// capture's full resolution.
    static func flatten(
        image: CGImage,
        pixelated: CGImage?,
        blurred: CGImage?,
        frame: (color: NSColor, width: CGFloat)?,
        annotations: [CaptureAnnotation]
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        guard
            let representation = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: representation)
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        let imageRect = NSRect(x: 0, y: 0, width: width, height: height)
        NSImage(cgImage: image, size: imageRect.size).draw(in: imageRect)

        for annotation in annotations {
            draw(
                annotation, imageHeight: CGFloat(height), pixelated: pixelated,
                blurred: blurred)
        }

        if let frame, frame.width > 0 {
            let inset = frame.width / 2
            let rect = NSRect(
                x: inset, y: inset,
                width: CGFloat(width) - frame.width,
                height: CGFloat(height) - frame.width)
            frame.color.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = frame.width
            path.stroke()
        }
        return representation.cgImage
    }

    private static func draw(
        _ annotation: CaptureAnnotation,
        imageHeight: CGFloat,
        pixelated: CGImage?,
        blurred: CGImage?
    ) {
        let color = annotation.color
        color.setStroke()
        color.setFill()

        switch annotation.kind {
        case .rectangle, .ellipse:
            let rect = rectangle(annotation.start, annotation.end, imageHeight: imageHeight)
            let path =
                annotation.kind == .ellipse
                ? NSBezierPath(ovalIn: rect) : NSBezierPath(rect: rect)
            path.lineWidth = annotation.lineWidth
            path.stroke()

        case .line, .arrow:
            let from = point(annotation.start, imageHeight: imageHeight)
            let to = point(annotation.end, imageHeight: imageHeight)
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth
            path.lineCapStyle = .round
            path.move(to: from)
            path.line(to: to)
            path.stroke()

            if annotation.kind == .arrow {
                drawArrowHead(
                    from: annotation.start, to: annotation.end,
                    imageHeight: imageHeight, lineWidth: annotation.lineWidth)
            }

        case .pen:
            guard annotation.points.count > 1 else { return }
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: point(annotation.points[0], imageHeight: imageHeight))
            for point in annotation.points.dropFirst() {
                path.line(to: self.point(point, imageHeight: imageHeight))
            }
            path.stroke()

        case .text:
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: annotation.fontSize, weight: .semibold),
                .foregroundColor: color,
            ]
            let attributed = NSAttributedString(string: annotation.text, attributes: attributes)
            let bounding = attributed.boundingRect(
                with: NSSize(
                    width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading])
            let origin = NSPoint(
                x: annotation.start.x,
                y: imageHeight - annotation.start.y - bounding.height)
            attributed.draw(in: NSRect(origin: origin, size: bounding.size))

        case .pixelate, .blur:
            let source = annotation.kind == .pixelate ? pixelated : blurred
            guard let source else { return }
            let rect = rectangle(annotation.start, annotation.end, imageHeight: imageHeight)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            NSImage(cgImage: source, size: imageRectSize(source)).draw(
                in: NSRect(x: 0, y: 0, width: CGFloat(source.width), height: CGFloat(source.height))
            )
            NSGraphicsContext.restoreGraphicsState()

        case .solid:
            let rect = rectangle(annotation.start, annotation.end, imageHeight: imageHeight)
            NSColor.black.setFill()
            NSBezierPath(rect: rect).fill()
        }
    }

    private static func drawArrowHead(
        from start: CGPoint, to end: CGPoint, imageHeight: CGFloat, lineWidth: CGFloat
    ) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = max(12, lineWidth * 4)
        let left = CGPoint(
            x: end.x - length * cos(angle - .pi / 7),
            y: end.y - length * sin(angle - .pi / 7))
        let right = CGPoint(
            x: end.x - length * cos(angle + .pi / 7),
            y: end.y - length * sin(angle + .pi / 7))
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.move(to: point(left, imageHeight: imageHeight))
        path.line(to: point(end, imageHeight: imageHeight))
        path.line(to: point(right, imageHeight: imageHeight))
        path.stroke()
    }

    private static func imageRectSize(_ image: CGImage) -> NSSize {
        NSSize(width: CGFloat(image.width), height: CGFloat(image.height))
    }

    private static func point(_ point: CGPoint, imageHeight: CGFloat) -> NSPoint {
        NSPoint(x: point.x, y: imageHeight - point.y)
    }

    private static func rectangle(
        _ start: CGPoint, _ end: CGPoint, imageHeight: CGFloat
    ) -> NSRect {
        let x = min(start.x, end.x)
        let top = min(start.y, end.y)
        let width = abs(end.x - start.x)
        let height = abs(end.y - start.y)
        return NSRect(x: x, y: imageHeight - top - height, width: width, height: height)
    }
}
