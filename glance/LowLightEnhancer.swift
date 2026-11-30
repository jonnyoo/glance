//
//  LowLightEnhancer.swift
//  glance
//
//  In-memory exposure and gamma lift fallback for very dark webcams.
//  Never persists frames; only runs when standard detection finds no face on dark frames.
//

import CoreGraphics
import CoreImage

nonisolated enum LowLightEnhancer {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    private static let dimLumaThreshold: Float = 0.16

    /// Fast 16x16 downsample average luma in 0...1.
    static func meanLuma(of image: CGImage) -> Float {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgCtx = pixels.withUnsafeMutableBytes({ buf -> CGContext? in
            CGContext(
                data: buf.baseAddress,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }) else {
            return 1.0
        }
        cgCtx.interpolationQuality = .low
        cgCtx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

        var lumaSum: Float = 0
        let count = size * size
        for i in 0..<count {
            let base = i * 4
            let r = Float(pixels[base]) / 255.0
            let g = Float(pixels[base + 1]) / 255.0
            let b = Float(pixels[base + 2]) / 255.0
            lumaSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return lumaSum / Float(count)
    }

    static func isDim(_ image: CGImage) -> Bool {
        meanLuma(of: image) < dimLumaThreshold
    }

    /// Applies a monotonic exposure + gentle gamma lift for underexposed frames
    /// without non-linear local tone compression that distorts ArcFace embeddings.
    static func enhance(_ image: CGImage) -> CGImage? {
        let source = CIImage(cgImage: image)
        guard let exposure = CIFilter(name: "CIExposureAdjust") else { return nil }
        exposure.setValue(source, forKey: kCIInputImageKey)
        exposure.setValue(0.85, forKey: kCIInputEVKey)
        guard let exposed = exposure.outputImage else { return nil }

        let finalImage: CIImage
        if let gamma = CIFilter(name: "CIGammaAdjust") {
            gamma.setValue(exposed, forKey: kCIInputImageKey)
            gamma.setValue(0.78, forKey: "inputPower")
            finalImage = gamma.outputImage ?? exposed
        } else {
            finalImage = exposed
        }

        return context.createCGImage(finalImage, from: source.extent)
    }
}
