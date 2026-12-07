//
//  SVGVectorizer.swift
//  iMonitor
//
//  Turns a captured bitmap into an editable SVG without third-party tools.
//  The image is downscaled, quantized to a small palette, and rebuilt from
//  maximal same-colour rectangles. Flat UI regions become a handful of large
//  rects; text and gradients become a finer mosaic. The output contains no
//  embedded bitmap: every shape is a real SVG element that can be selected,
//  recoloured and moved in any vector editor.
//

import CoreGraphics
import Foundation

enum SVGVectorizer {
    struct Options {
        /// Longest side of the sampling grid. Higher keeps more detail but
        /// grows the file (rect count) quadratically.
        var maxDimension: Int = 900
        /// Colours in the posterized output.
        var paletteSize: Int = 20
    }

    private struct RGB {
        let r: Int
        let g: Int
        let b: Int
    }

    private struct Bin {
        let r: Int
        let g: Int
        let b: Int
        let count: Int
    }

    private struct Box {
        var bins: [Bin]

        var count: Int { bins.reduce(0) { $0 + $1.count } }

        func range(of channel: Int) -> Int {
            var low = Int.max
            var high = Int.min
            for bin in bins {
                let value = Self.value(bin, channel)
                low = min(low, value)
                high = max(high, value)
            }
            return high - low
        }

        func longestChannel() -> Int {
            (0..<3).max { range(of: $0) < range(of: $1) } ?? 0
        }

        static func value(_ bin: Bin, _ channel: Int) -> Int {
            switch channel {
            case 0: return bin.r
            case 1: return bin.g
            default: return bin.b
            }
        }
    }

    private struct Rect {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    /// Renders `image` as SVG text. Returns a minimal placeholder if the image
    /// cannot be rasterized (for example a zero-sized capture).
    static func render(_ image: CGImage, options: Options = Options()) -> String {
        guard let raster = rasterize(image, maxDimension: options.maxDimension) else {
            return emptySVG(width: image.width, height: image.height)
        }
        let bins = histogram(raster.pixels)
        guard !bins.isEmpty else {
            return emptySVG(width: image.width, height: image.height)
        }

        let palette = buildPalette(bins: bins, maxColors: max(1, options.paletteSize))
        let indices = mapPixels(raster.pixels, palette: palette)
        let rectsByColor = mergeRects(
            indices, width: raster.width, height: raster.height, colorCount: palette.count)

        var svg = """
            <?xml version="1.0" encoding="UTF-8"?>
            <svg xmlns="http://www.w3.org/2000/svg" width="\(image.width)" \
            height="\(image.height)" viewBox="0 0 \(raster.width) \(raster.height)" \
            shape-rendering="crispEdges">
              <title>iMonitor SVG capture</title>
              <desc>Posterized vector approximation: \(palette.count) colours on a \
            \(raster.width)x\(raster.height) grid.</desc>

            """
        for (index, color) in palette.enumerated() {
            let rects = rectsByColor[index]
            guard !rects.isEmpty else { continue }
            svg += "  <g fill=\"\(hex(color))\">\n"
            for rect in rects {
                svg +=
                    "    <rect x=\"\(rect.x)\" y=\"\(rect.y)\" width=\"\(rect.width)\" "
                    + "height=\"\(rect.height)\"/>\n"
            }
            svg += "  </g>\n"
        }
        svg += "</svg>\n"
        return svg
    }

    // MARK: - Raster

    /// Draws the image into a tightly packed RGBA8 buffer. Row 0 of the buffer
    /// is the top row of the image (Quartz bitmap layout), matching SVG's y
    /// axis, so the rect merge can use the buffer coordinates directly.
    private static func rasterize(
        _ image: CGImage, maxDimension: Int
    ) -> (width: Int, height: Int, pixels: [UInt8])? {
        let longest = max(image.width, image.height)
        guard longest > 0, maxDimension > 0 else { return nil }
        let scale = min(1.0, Double(maxDimension) / Double(longest))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return (width, height, pixels)
    }

    // MARK: - Palette

    /// Histogram over 5-bit-per-channel colour bins.
    private static func histogram(_ pixels: [UInt8]) -> [Bin] {
        var counts = [Int](repeating: 0, count: 1 << 15)
        var offset = 0
        while offset + 3 < pixels.count {
            let r = Int(pixels[offset]) >> 3
            let g = Int(pixels[offset + 1]) >> 3
            let b = Int(pixels[offset + 2]) >> 3
            counts[(r << 10) | (g << 5) | b] += 1
            offset += 4
        }

        var bins: [Bin] = []
        bins.reserveCapacity(1024)
        for index in 0..<counts.count where counts[index] > 0 {
            bins.append(
                Bin(
                    r: ((index >> 10) & 31) * 8 + 4,
                    g: ((index >> 5) & 31) * 8 + 4,
                    b: (index & 31) * 8 + 4,
                    count: counts[index]))
        }
        return bins
    }

    /// Median-cut quantization: split the box with the most pixels along its
    /// longest colour axis until the palette is full. The result is a palette
    /// whose colours are weighted by how much of the image they cover.
    private static func buildPalette(bins: [Bin], maxColors: Int) -> [RGB] {
        if bins.count <= maxColors {
            return bins.map { RGB(r: $0.r, g: $0.g, b: $0.b) }
        }

        var boxes = [Box(bins: bins)]
        while boxes.count < maxColors {
            guard
                let index = boxes.indices
                    .filter({ boxes[$0].bins.count > 1 })
                    .max(by: { boxes[$0].count < boxes[$1].count })
            else { break }

            let box = boxes[index]
            let channel = box.longestChannel()
            let sorted = box.bins.sorted {
                Box.value($0, channel) < Box.value($1, channel)
            }
            let total = sorted.reduce(0) { $0 + $1.count }
            var accumulated = 0
            var split = 1
            for i in 0..<(sorted.count - 1) {
                accumulated += sorted[i].count
                split = i + 1
                if accumulated * 2 >= total { break }
            }
            split = min(max(split, 1), sorted.count - 1)
            boxes[index] = Box(bins: Array(sorted[0..<split]))
            boxes.append(Box(bins: Array(sorted[split..<sorted.count])))
        }

        return boxes.map { box in
            let total = max(1, box.count)
            return RGB(
                r: box.bins.reduce(0) { $0 + $1.r * $1.count } / total,
                g: box.bins.reduce(0) { $0 + $1.g * $1.count } / total,
                b: box.bins.reduce(0) { $0 + $1.b * $1.count } / total)
        }
    }

    /// Maps every pixel to the nearest palette entry through a 32×32×32
    /// lookup table, so the per-pixel work is a single array access.
    private static func mapPixels(_ pixels: [UInt8], palette: [RGB]) -> [UInt8] {
        guard !palette.isEmpty else {
            return [UInt8](repeating: 0, count: pixels.count / 4)
        }

        var lookup = [UInt8](repeating: 0, count: 1 << 15)
        for index in 0..<lookup.count {
            let r = ((index >> 10) & 31) * 8 + 4
            let g = ((index >> 5) & 31) * 8 + 4
            let b = (index & 31) * 8 + 4
            var best = 0
            var bestDistance = Int.max
            for (paletteIndex, color) in palette.enumerated() {
                let dr = r - color.r
                let dg = g - color.g
                let db = b - color.b
                let distance = dr * dr + dg * dg + db * db
                if distance < bestDistance {
                    bestDistance = distance
                    best = paletteIndex
                }
            }
            lookup[index] = UInt8(best)
        }

        var indices = [UInt8](repeating: 0, count: pixels.count / 4)
        var offset = 0
        var target = 0
        while offset + 3 < pixels.count {
            let r = Int(pixels[offset]) >> 3
            let g = Int(pixels[offset + 1]) >> 3
            let b = Int(pixels[offset + 2]) >> 3
            indices[target] = lookup[(r << 10) | (g << 5) | b]
            offset += 4
            target += 1
        }
        return indices
    }

    // MARK: - Rect merge

    /// Greedy maximal-rectangle decomposition. Starting at each unused pixel,
    /// extend right while the colour matches, then extend that whole run down
    /// as far as it stays identical. The image is scanned top-to-bottom, left-
    /// to-right, so each pixel belongs to exactly one rect.
    private static func mergeRects(
        _ indices: [UInt8], width: Int, height: Int, colorCount: Int
    ) -> [[Rect]] {
        var rects = [[Rect]](repeating: [], count: colorCount)
        var used = [Bool](repeating: false, count: width * height)

        for y in 0..<height {
            var x = 0
            while x < width {
                let offset = y * width + x
                if used[offset] {
                    x += 1
                    continue
                }

                let color = indices[offset]

                var runWidth = 1
                while x + runWidth < width {
                    let index = offset + runWidth
                    if used[index] || indices[index] != color { break }
                    runWidth += 1
                }

                var runHeight = 1
                while y + runHeight < height {
                    let rowStart = (y + runHeight) * width + x
                    var matches = true
                    for i in 0..<runWidth {
                        let index = rowStart + i
                        if used[index] || indices[index] != color {
                            matches = false
                            break
                        }
                    }
                    if !matches { break }
                    runHeight += 1
                }

                for row in y..<(y + runHeight) {
                    let rowStart = row * width + x
                    for i in 0..<runWidth {
                        used[rowStart + i] = true
                    }
                }
                rects[Int(color)].append(
                    Rect(x: x, y: y, width: runWidth, height: runHeight))
                x += runWidth
            }
        }
        return rects
    }

    // MARK: - Output

    private static func emptySVG(width: Int, height: Int) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" \
        viewBox="0 0 \(width) \(height)">
        </svg>

        """
    }

    private static func hex(_ color: RGB) -> String {
        String(format: "#%02X%02X%02X", color.r, color.g, color.b)
    }
}
