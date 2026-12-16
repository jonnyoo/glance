//
//  GlareCueExtractor.swift
//  glance
//
//  Turns a native-resolution face crop into a `GlareSample`. Two passes over the face
//  oval's bounds, no frequency-domain work — cheap enough to run on every liveness frame.
//

import CoreGraphics
import Foundation

nonisolated enum GlareCueExtractor {
    /// Near-white, near-gray pixel — signature of a direct specular highlight vs. a bright colored surface.
    private static let specularLumaFloor: Float = 235
    private static let specularChromaTolerance: Float = 10

    /// Coarse on purpose — just distinguishes "one blob" from "many scattered points". Laid over the
    /// face oval's bounds rather than the whole crop, so a cell is a fixed share of the face.
    private static let clusterGridSize = 8

    // MARK: Sheen tuning
    //
    // A reflection on glass is light added on top of the face: it pulls the pixel's color toward the reflected
    // light's (screens and LEDs: neutral-to-blue) and brightens it relative to the skin beside it. Skin lit
    // normally keeps its own warm chroma, so "warmth" is measured against this face's median skin tone rather
    // than any fixed skin color — that keeps it independent of skin tone and white balance.

    /// A pixel's chroma projected onto the skin's chroma direction, as a fraction of the skin's own: 1 is skin-
    /// colored, 0 is gray, negative is the opposite hue (blue/cyan against warm skin). At or below this is foreign.
    private static let sheenWarmthCeiling: Float = 0.4
    /// Minimum luma above the local neighborhood mean — the reflection's added light. Keeps a cool-lit but
    /// evenly-lit side of the face (a Mac screen as the only light) from counting.
    private static let sheenLocalExcess: Float = 8
    /// Sheen must be at least this bright relative to the median skin luma, so shadow (also low in chroma) never counts.
    private static let sheenMinLumaRatio: Float = 0.7
    /// Below this chroma magnitude the skin has no measurable hue (grayscale/IR feed, extreme white balance) and
    /// "cooler than the skin" means nothing — the sheen test abstains and only the specular test runs.
    private static let minSkinChroma: Float = 6
    /// Too few full-weight skin pixels to trust the skin-tone medians.
    private static let minSkinSamples = 200
    /// A blob cell counts as sheen when at least this share of its face pixels are sheen.
    private static let blobCellFill: Float = 0.35

    /// Returns `nil` only if the crop couldn't be rasterized; a too-small crop still
    /// yields a sample, discounted elsewhere via `cropPixelWidth`.
    static func extract(faceCrop: CGImage, mask: GlareFaceMask) -> GlareSample? {
        analyze(faceCrop: faceCrop, mask: mask, renderOverlay: false)?.sample
    }

    /// Same measurement as `extract`, plus (when `renderOverlay`) a Face Lab debug image of what the cue
    /// actually read: the crop dimmed by mask weight, counted specular pixels in red, sheen in cyan, and
    /// specular pixels the mask excluded in yellow — so a light behind the head visibly lands outside it.
    static func analyze(
        faceCrop: CGImage, mask: GlareFaceMask, renderOverlay: Bool
    ) -> (sample: GlareSample, overlay: CGImage?)? {
        let width = faceCrop.width
        let height = faceCrop.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: byteCount)
        bytes.initialize(repeating: 0, count: byteCount)
        defer { bytes.deallocate() }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: bytes,
            width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(faceCrop, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Every pixel outside the oval's bounds has weight 0, so only the bounds are measured.
        let bounds = mask.boundingRect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let x0: Int, y0: Int, regionWidth: Int, regionHeight: Int
        if bounds.isNull || bounds.isEmpty {
            (x0, y0, regionWidth, regionHeight) = (0, 0, 0, 0)
        } else {
            x0 = max(0, Int(bounds.minX))
            y0 = max(0, Int(bounds.minY))
            regionWidth = min(width, Int(bounds.maxX.rounded(.up))) - x0
            regionHeight = min(height, Int(bounds.maxY.rounded(.up))) - y0
        }
        let regionCount = regionWidth * regionHeight

        // MARK: Pass 1 — per-pixel color, mask weight, specular test, and the skin-tone reference.

        var luma = [Float](repeating: 0, count: regionCount)
        var cb = [Float](repeating: 0, count: regionCount)
        var cr = [Float](repeating: 0, count: regionCount)
        var weights = [Float](repeating: 0, count: regionCount)
        var kind = [PixelKind](repeating: .plain, count: regionCount)

        let gridOrigin = mask.boundingRect.origin
        let cellWidth = max(mask.boundingRect.width / CGFloat(clusterGridSize), 1)
        let cellHeight = max(mask.boundingRect.height / CGFloat(clusterGridSize), 1)
        var gridWeights = [Float](repeating: 0, count: clusterGridSize * clusterGridSize)
        var specularWeight: Float = 0
        var totalWeight: Float = 0

        // Histograms over full-weight, non-specular pixels: medians without sorting.
        var lumaHistogram = [Int](repeating: 0, count: 256)
        var cbHistogram = [Int](repeating: 0, count: 256)
        var crHistogram = [Int](repeating: 0, count: 256)
        var skinSamples = 0

        for ry in 0..<regionHeight {
            let y = y0 + ry
            let cy = CGFloat(y) + 0.5
            for rx in 0..<regionWidth {
                let x = x0 + rx
                let offset = y * bytesPerRow + x * 4
                let r = Float(bytes[offset]), g = Float(bytes[offset + 1]), b = Float(bytes[offset + 2])
                let index = ry * regionWidth + rx

                let l = 0.299 * r + 0.587 * g + 0.114 * b
                let pixelCb = -0.168736 * r - 0.331264 * g + 0.5 * b
                let pixelCr = 0.5 * r - 0.418688 * g - 0.081312 * b
                luma[index] = l
                cb[index] = pixelCb
                cr[index] = pixelCr

                let cx = CGFloat(x) + 0.5
                let weight = mask.weight(x: cx, y: cy)
                weights[index] = weight
                totalWeight += weight

                let isSpecular = l >= specularLumaFloor
                    && abs(pixelCb) <= specularChromaTolerance && abs(pixelCr) <= specularChromaTolerance
                if isSpecular {
                    kind[index] = weight > 0 ? .specular : .excludedSpecular
                    if weight > 0 {
                        specularWeight += weight
                        let gx = min(clusterGridSize - 1, max(0, Int((cx - gridOrigin.x) / cellWidth)))
                        let gy = min(clusterGridSize - 1, max(0, Int((cy - gridOrigin.y) / cellHeight)))
                        gridWeights[gy * clusterGridSize + gx] += weight
                    }
                } else if weight >= 1 {
                    lumaHistogram[histogramBin(l)] += 1
                    cbHistogram[histogramBin(pixelCb + 128)] += 1
                    crHistogram[histogramBin(pixelCr + 128)] += 1
                    skinSamples += 1
                }
            }
        }

        // MARK: Pass 2 — sheen against the skin reference, and its largest connected region.

        var sheenWeight: Float = 0
        var largestBlobWeight: Float = 0

        let skinLuma = histogramMedian(lumaHistogram, count: skinSamples)
        let skinCb = histogramMedian(cbHistogram, count: skinSamples) - 128
        let skinCr = histogramMedian(crHistogram, count: skinSamples) - 128
        let skinChromaSquared = skinCb * skinCb + skinCr * skinCr

        if skinSamples >= minSkinSamples, skinChromaSquared >= minSkinChroma * minSkinChroma {
            let localMean = boxMean(luma, width: regionWidth, height: regionHeight,
                                    radius: max(3, Int(min(mask.semiAxisX, mask.semiAxisY) / 4)))
            let minLuma = skinLuma * sheenMinLumaRatio

            // ~20 cells across the face: fine enough to follow a thin reflected bar, coarse enough that
            // a sprinkle of shiny pores doesn't link up into one region.
            let cellSize = max(2, Int(mask.semiAxisX / 10))
            let cellsX = (regionWidth + cellSize - 1) / cellSize
            let cellsY = (regionHeight + cellSize - 1) / cellSize
            var cellFacePixels = [Int](repeating: 0, count: cellsX * cellsY)
            var cellSheenPixels = [Int](repeating: 0, count: cellsX * cellsY)
            var cellSheenWeight = [Float](repeating: 0, count: cellsX * cellsY)

            for ry in 0..<regionHeight {
                for rx in 0..<regionWidth {
                    let index = ry * regionWidth + rx
                    let weight = weights[index]
                    guard weight > 0 else { continue }
                    let cell = (ry / cellSize) * cellsX + rx / cellSize
                    cellFacePixels[cell] += 1
                    guard kind[index] == .plain else { continue }

                    let l = luma[index]
                    guard l >= minLuma, l - localMean[index] >= sheenLocalExcess else { continue }
                    let warmth = (cb[index] * skinCb + cr[index] * skinCr) / skinChromaSquared
                    guard warmth <= sheenWarmthCeiling else { continue }

                    kind[index] = .sheen
                    sheenWeight += weight
                    cellSheenPixels[cell] += 1
                    cellSheenWeight[cell] += weight
                }
            }

            largestBlobWeight = largestConnectedWeight(
                cellsX: cellsX, cellsY: cellsY,
                isActive: { cellFacePixels[$0] > 0 && Float(cellSheenPixels[$0]) >= blobCellFill * Float(cellFacePixels[$0]) },
                weight: { cellSheenWeight[$0] }
            )
        }

        // MARK: Overlay

        if renderOverlay {
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * 4
                    let rx = x - x0, ry = y - y0
                    let inRegion = rx >= 0 && ry >= 0 && rx < regionWidth && ry < regionHeight
                    let pixelKind: PixelKind
                    let weight: Float
                    if inRegion {
                        let index = ry * regionWidth + rx
                        pixelKind = kind[index]
                        weight = weights[index]
                    } else {
                        let r = Float(bytes[offset]), g = Float(bytes[offset + 1]), b = Float(bytes[offset + 2])
                        pixelKind = isSpecular(r: r, g: g, b: b) ? .excludedSpecular : .plain
                        weight = 0
                    }
                    switch pixelKind {
                    case .specular: paint(bytes, offset, 255, 40, 40)
                    case .excludedSpecular: paint(bytes, offset, 255, 210, 40)
                    case .sheen: paint(bytes, offset, 0, 220, 255)
                    case .plain:
                        let dim = 0.25 + 0.75 * weight
                        paint(bytes, offset,
                              UInt8(Float(bytes[offset]) * dim),
                              UInt8(Float(bytes[offset + 1]) * dim),
                              UInt8(Float(bytes[offset + 2]) * dim))
                    }
                }
            }
        }

        let specularFraction = totalWeight > 0 ? specularWeight / totalWeight : 0
        let largestCluster = gridWeights.max() ?? 0
        let clusterRatio = specularWeight > 0 ? largestCluster / specularWeight : 0

        let sample = GlareSample(
            cropPixelWidth: CGFloat(width),
            specularFraction: specularFraction,
            specularClusterRatio: clusterRatio,
            maskSource: mask.source,
            maskCoverage: totalWeight / Float(width * height),
            sheenFraction: totalWeight > 0 ? sheenWeight / totalWeight : 0,
            sheenBlobFraction: totalWeight > 0 ? largestBlobWeight / totalWeight : 0
        )
        return (sample, renderOverlay ? context.makeImage() : nil)
    }

    // MARK: - Helpers

    private enum PixelKind: UInt8 {
        case plain, specular, excludedSpecular, sheen
    }

    @inline(__always)
    private static func isSpecular(r: Float, g: Float, b: Float) -> Bool {
        let luma = 0.299 * r + 0.587 * g + 0.114 * b
        guard luma >= specularLumaFloor else { return false }
        let cb = -0.168736 * r - 0.331264 * g + 0.5 * b
        let cr = 0.5 * r - 0.418688 * g - 0.081312 * b
        return abs(cb) <= specularChromaTolerance && abs(cr) <= specularChromaTolerance
    }

    @inline(__always)
    private static func paint(_ bytes: UnsafeMutablePointer<UInt8>, _ offset: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
        bytes[offset] = r
        bytes[offset + 1] = g
        bytes[offset + 2] = b
    }

    @inline(__always)
    private static func histogramBin(_ value: Float) -> Int {
        min(255, max(0, Int(value)))
    }

    private static func histogramMedian(_ histogram: [Int], count: Int) -> Float {
        guard count > 0 else { return 0 }
        var seen = 0
        for (bin, binCount) in histogram.enumerated() {
            seen += binCount
            if seen * 2 >= count { return Float(bin) + 0.5 }
        }
        return 255
    }

    /// Mean of a (2*radius+1)^2 window around every pixel, clipped at the edges, via a summed-area table.
    private static func boxMean(_ values: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let stride = width + 1
        var integral = [Double](repeating: 0, count: stride * (height + 1))
        for y in 0..<height {
            var rowSum: Double = 0
            for x in 0..<width {
                rowSum += Double(values[y * width + x])
                integral[(y + 1) * stride + x + 1] = integral[y * stride + x + 1] + rowSum
            }
        }
        var means = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let top = max(0, y - radius), bottom = min(height, y + radius + 1)
            for x in 0..<width {
                let left = max(0, x - radius), right = min(width, x + radius + 1)
                let sum = integral[bottom * stride + right] - integral[top * stride + right]
                    - integral[bottom * stride + left] + integral[top * stride + left]
                means[y * width + x] = Float(sum / Double((bottom - top) * (right - left)))
            }
        }
        return means
    }

    /// Largest 4-connected group of active cells, by summed weight.
    private static func largestConnectedWeight(
        cellsX: Int, cellsY: Int, isActive: (Int) -> Bool, weight: (Int) -> Float
    ) -> Float {
        let count = cellsX * cellsY
        guard count > 0 else { return 0 }
        var visited = [Bool](repeating: false, count: count)
        var stack: [Int] = []
        var largest: Float = 0
        for start in 0..<count where !visited[start] && isActive(start) {
            var blob: Float = 0
            visited[start] = true
            stack.append(start)
            while let cell = stack.popLast() {
                blob += weight(cell)
                let cx = cell % cellsX, cy = cell / cellsX
                for (nx, ny) in [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
                where nx >= 0 && ny >= 0 && nx < cellsX && ny < cellsY {
                    let neighbor = ny * cellsX + nx
                    if !visited[neighbor] && isActive(neighbor) {
                        visited[neighbor] = true
                        stack.append(neighbor)
                    }
                }
            }
            largest = max(largest, blob)
        }
        return largest
    }

    // MARK: - Facial outline

    /// Second specular measurement, over the whole facial outline (`GlareFaceRegion`) or, without one, the whole crop.
    /// The oval in `analyze` fades out towards the rim and stops short of the upper forehead, so a highlight there could
    /// slip past it; this one counts every pixel up to the face's edge. `LivenessCues.glossGlare` takes the worse of the two.
    /// Returns `nil` only if the crop couldn't be rasterized.
    static func extract(faceCrop: CGImage, faceRegion: [CGPoint]? = nil) -> GlareSample? {
        let width = faceCrop.width
        let height = faceCrop.height
        guard width > 0, height > 0 else { return nil }

        var data = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = data.withUnsafeMutableBytes({ buffer -> CGContext? in
            CGContext(
                data: buffer.baseAddress,
                width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }) else { return nil }
        context.draw(faceCrop, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mask = faceRegion.flatMap { regionMask($0, width: width, height: height) }
        let pixelCount = mask.map { $0.reduce(0) { $0 + ($1 == 0 ? 0 : 1) } } ?? width * height

        var gridCounts = [Int](repeating: 0, count: clusterGridSize * clusterGridSize)
        var specularTotal = 0

        data.withUnsafeBufferPointer { bytes in
            for y in 0..<height {
                let rowBase = y * width * 4
                let gy = min(clusterGridSize - 1, y * clusterGridSize / height)
                for x in 0..<width {
                    if let mask, mask[y * width + x] == 0 { continue }
                    let offset = rowBase + x * 4
                    let r = Float(bytes[offset])
                    let g = Float(bytes[offset + 1])
                    let b = Float(bytes[offset + 2])

                    let luma = 0.299 * r + 0.587 * g + 0.114 * b
                    guard luma >= specularLumaFloor else { continue }
                    let cb = -0.168736 * r - 0.331264 * g + 0.5 * b + 128
                    let cr = 0.5 * r - 0.418688 * g - 0.081312 * b + 128
                    guard abs(cb - 128) <= specularChromaTolerance,
                          abs(cr - 128) <= specularChromaTolerance
                    else { continue }

                    specularTotal += 1
                    let gx = min(clusterGridSize - 1, x * clusterGridSize / width)
                    gridCounts[gy * clusterGridSize + gx] += 1
                }
            }
        }

        let specularFraction = Float(specularTotal) / Float(pixelCount)
        let largestCluster = gridCounts.max() ?? 0
        let clusterRatio = specularTotal > 0 ? Float(largestCluster) / Float(specularTotal) : 0

        return GlareSample(
            cropPixelWidth: CGFloat(width),
            specularFraction: specularFraction,
            specularClusterRatio: clusterRatio
        )
    }

    /// Invalid or undersized masks fall back to the full crop, never a missing
    /// glare cue. A small outer margin tolerates landmark jitter at the edge.
    /// The denominator counts only retained pixels, so masking background does
    /// not dilute a highlight that is actually on the face.
    static func regionMask(_ polygon: [CGPoint], width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, polygon.count >= 5,
              polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite && (-0.1...1.1).contains($0.x) && (-0.1...1.1).contains($0.y) }) else { return nil }
        var mask = [UInt8](repeating: 0, count: width * height)
        let valid = mask.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.setShouldAntialias(false)
            context.setFillColor(gray: 1, alpha: 1)
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineJoin(.round)
            context.setLineWidth(CGFloat(min(width, height)) * 0.05)
            context.addLines(between: polygon.map { CGPoint(x: $0.x * CGFloat(width), y: (1 - $0.y) * CGFloat(height)) })
            context.closePath()
            context.drawPath(using: .fillStroke)
            return true
        }
        guard valid, mask.filter({ $0 != 0 }).count >= width * height * 2 / 5 else { return nil }
        return mask
    }
}
