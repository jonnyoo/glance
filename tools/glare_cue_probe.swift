//
//  glare_cue_probe.swift
//  glance (tools)
//
//  Standalone calibration probe for the gloss/glare cue
//  (`GlareCue.swift` / `GlareCueExtractor.swift`): loads image files from
//  disk and prints the raw `GlareSample` for each, plus the cue level those
//  numbers produce — no camera, no Vision, no face detection involved.
//  `GlareCueExtractor` only needs CoreGraphics, which is exactly why it's
//  kept separate from LivenessFeatures.swift's Vision-facing extraction, so
//  this tool can run against a folder of real-vs-screen stills to pick a
//  real `LivenessTuning.glossLevel`.
//
//  Build and run:
//
//      swiftc -O -o /tmp/glare_cue_probe \
//        glance/Liveness/GlareCue.swift \
//        glance/Liveness/GlareCueExtractor.swift \
//        glance/Liveness/LivenessCues.swift \
//        glance/Liveness/LivenessScoring.swift \
//        glance/Liveness/LandmarkGeometry.swift \
//        glance/Liveness/GeometryLiveness.swift \
//        tools/glare_cue_probe.swift \
//      && /tmp/glare_cue_probe path/to/live1.jpg path/to/screen1.jpg ...
//
//  Each argument is a path to an already-cropped-around-the-face image —
//  crop by hand (or point it at frames saved from Face Lab) to roughly
//  match what `CameraManager.renderFaceCrop` hands the real extractor: a
//  native-resolution crop with a little margin around the face, not the
//  full camera frame. Pass a live sample and a spoof sample side by side:
//  the `cue level` row is the number `LivenessTuning.glossLevel` is
//  compared against, so put the gate somewhere in the gap between the two
//  columns.
//

import Foundation
import CoreGraphics
import ImageIO

@main
struct GlareCueProbe {
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        // `--overlay DIR`: also write each image's Face Lab-style mask overlay (red specular, cyan sheen,
        // yellow excluded glare, dimmed outside the face oval) to DIR as <name>.overlay.png.
        var overlayDirectory: URL?
        if let flag = arguments.firstIndex(of: "--overlay"), flag + 1 < arguments.count {
            overlayDirectory = URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
            arguments.removeSubrange(flag...(flag + 1))
        }
        let paths = arguments
        guard !paths.isEmpty else {
            print("Usage: glare_cue_probe [--overlay DIR] <image1> <image2> ...")
            print("Prints the GlareSample and resulting cue level for each image.")
            exit(1)
        }

        var rows: [(name: String, sample: GlareSample, level: Float, confidence: Float)] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                print("Skipping \(path): couldn't load as an image.")
                continue
            }
            // No landmarks offline: assume the face is centered with renderFaceCrop's ~1.3x margin around it.
            let mask = GlareFaceMask.wholeCrop(width: image.width, height: image.height)
            guard let (sample, overlay) = GlareCueExtractor.analyze(
                faceCrop: image, mask: mask, renderOverlay: overlayDirectory != nil
            ) else {
                print("Skipping \(path): extraction failed.")
                continue
            }
            if let overlayDirectory, let overlay {
                let name = (url.deletingPathExtension().lastPathComponent) + ".overlay.png"
                let destinationURL = overlayDirectory.appendingPathComponent(name)
                if let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, overlay, nil)
                    CGImageDestinationFinalize(destination)
                }
            }
            // Routed through the real cue function rather than recomputed
            // here, so this can never drift from what the app actually does.
            let frame = LivenessFrame(
                timestamp: Date(), landmarks: [], interocularDistance: nil, yaw: nil,
                leftEyeAspectRatio: nil, rightEyeAspectRatio: nil, noseOffsetRatio: nil,
                hasReliableLandmarks: true, deviceOverlapFraction: nil, glare: sample
            )
            let reading = LivenessCues.glossGlare(frame)
            rows.append((
                name: (path as NSString).lastPathComponent,
                sample: sample, level: reading.level, confidence: reading.confidence
            ))
        }

        guard !rows.isEmpty else {
            print("No images could be processed.")
            exit(1)
        }

        let nameWidth = max(18, (rows.map(\.name.count).max() ?? 4) + 2)
        print("".padding(toLength: nameWidth, withPad: " ", startingAt: 0), terminator: "")
        for row in rows {
            print(row.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0), terminator: "")
        }
        print("")

        func printRow(_ title: String, _ format: String, _ pick: (Int) -> Float) {
            print(title.padding(toLength: nameWidth, withPad: " ", startingAt: 0), terminator: "")
            for index in rows.indices {
                print(String(format: format, pick(index)).padding(toLength: nameWidth, withPad: " ", startingAt: 0), terminator: "")
            }
            print("")
        }

        printRow("crop px", "%.0f") { Float(rows[$0].sample.cropPixelWidth) }
        printRow("specular %", "%.4f") { rows[$0].sample.specularFraction }
        printRow("specular cluster", "%.4f") { rows[$0].sample.specularClusterRatio }
        printRow("mask coverage", "%.3f") { rows[$0].sample.maskCoverage }
        printRow("sheen %", "%.4f") { rows[$0].sample.sheenFraction }
        printRow("sheen blob %", "%.4f") { rows[$0].sample.sheenBlobFraction }
        printRow("cue level", "%.3f") { rows[$0].level }
        printRow("confidence", "%.3f") { rows[$0].confidence }

        print("\nCurrent gate: LivenessTuning.glossLevel = \(LivenessTuning.default.glossLevel) over \(LivenessTuning.default.glossFrames) frames.")
        print("Set it between the live and spoof columns' `cue level` rows, in LivenessCues.swift.")
    }
}
