import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

func pixels(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
    let stride = width * 4
    var bytes = [UInt8](repeating: 0, count: height * stride)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let ratio = CGFloat(width) / CGFloat(height)
        let cropWidth = min(image.width, Int((CGFloat(image.height) * ratio).rounded()))
        let cropHeight = min(image.height, Int((CGFloat(image.width) / ratio).rounded()))
        let crop = CGRect(
            x: (image.width - cropWidth) / 2, y: (image.height - cropHeight) / 2,
            width: cropWidth, height: cropHeight
        )
        context.interpolationQuality = .high
        context.draw(image.cropping(to: crop)!, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

func difference(_ preview: [UInt8], _ export: [UInt8]) -> (mean: Double, p95: Double) {
    var histogram = [Int](repeating: 0, count: 256)
    var sum = 0
    let channelCount = preview.count / 4 * 3
    for index in stride(from: 0, to: preview.count, by: 4) {
        for channel in index..<(index + 3) {
            let value = abs(Int(preview[channel]) - Int(export[channel]))
            histogram[value] += 1
            sum += value
        }
    }
    var accumulated = 0
    let p95 = histogram.firstIndex {
        accumulated += $0
        return accumulated >= Int((Double(channelCount) * 0.95).rounded(.up))
    }!
    return (Double(sum) / Double(channelCount * 255), Double(p95) / 255)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 5, let fps = Int32(arguments[1]), let count = Int64(arguments[2]),
      let sourceWidth = Double(arguments[3]), let sourceHeight = Double(arguments[4]),
      sourceWidth > 0, sourceHeight > 0 else {
    fatalError("Usage: compare-timeline-preview.swift REFERENCE.mp4 FPS FRAME_COUNT WIDTH HEIGHT DRAWABLE.png ...")
}
let scale = 768 / max(sourceWidth, sourceHeight)
let width = max(1, Int((sourceWidth * scale).rounded()))
let height = max(1, Int((sourceHeight * scale).rounded()))
let asset = AVURLAsset(url: URL(fileURLWithPath: arguments[0]))
let duration = try await asset.load(.duration)
guard duration == CMTime(value: count, timescale: fps) else {
    fatalError("Incorrect MP4 duration \(duration.seconds), expected \(Double(count) / Double(fps))")
}
let generator = AVAssetImageGenerator(asset: asset)
generator.requestedTimeToleranceBefore = .zero
generator.requestedTimeToleranceAfter = .zero
generator.appliesPreferredTrackTransform = true
struct WindowPlan: Decodable {
    struct Sample: Decodable {
        let group: String
        let file: String
        let first: Int64
        let last: Int64
    }

    let samples: [Sample]
    let groups: [String]
}

func readImage(at path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

@MainActor
func compareWindowSamples(_ plan: WindowPlan) async throws -> Bool {
    var matched: Set<String> = []
    var poses: [String: (preview: [UInt8], reference: [UInt8])] = [:]
    var mismatched = 0
    for sample in plan.samples {
        guard let image = readImage(at: sample.file), sample.first <= sample.last else {
            print("Window sample unreadable: \(sample.file)")
            mismatched += 1
            continue
        }
        let preview = pixels(image, width: width, height: height)
        var best: (frame: Int64, mean: Double, p95: Double, reference: [UInt8])?
        for frame in sample.first...sample.last {
            let requested = CMTime(value: frame, timescale: fps)
            let (decoded, time) = try await generator.image(at: requested)
            guard time == requested else { continue }
            let ref = pixels(decoded, width: width, height: height)
            let diff = difference(preview, ref)
            if best.map({ diff.mean < $0.mean }) ?? true {
                best = (frame, diff.mean, diff.p95, ref)
            }
        }
        guard let best else {
            print("Window sample has no frame-exact MP4 candidate: \(sample.file)")
            mismatched += 1
            continue
        }
        let accepted = best.mean <= 0.05 && best.p95 <= 0.16
        print(String(
            format: "Window %@ [%lld,%lld] → %lld mean=%.4f P95=%.4f %@",
            sample.group, sample.first, sample.last, best.frame, best.mean, best.p95, accepted ? "match" : "mismatch"
        ))
        if accepted {
            matched.insert(sample.group)
            if sample.group.contains("-motion-"), poses[sample.group] == nil {
                poses[sample.group] = (preview, best.reference)
            }
        } else {
            mismatched += 1
        }
    }
    var motionFailed = false
    var posePairs = 0
    for name in plan.groups where name.hasSuffix("-motion-early") {
        let later = String(name.dropLast("early".count)) + "late"
        guard let early = poses[name], let late = poses[later] else { continue }
        let actual = difference(early.preview, late.preview).mean
        let expected = difference(early.reference, late.reference).mean
        print(String(format: "Window pose pair %@ actual=%.4f reference=%.4f", name, actual, expected))
        posePairs += 1
        if expected >= 0.002 && actual == 0 { motionFailed = true }
    }
    let missing = plan.groups.filter { !matched.contains($0) }
    let boundaries = plan.groups.filter { !$0.contains("-motion-") }
    let covered = boundaries.filter { matched.contains($0) }.count
    print("Window boundary matches=\(covered)/\(boundaries.count). "
          + "All groups=\(plan.groups.count - missing.count)/\(plan.groups.count). "
          + "Unmatched samples=\(mismatched). Motion pairs=\(posePairs).")
    if !missing.isEmpty { print("Window groups without matching pixels: " + missing.joined(separator: ", ")) }
    return missing.isEmpty && mismatched == 0 && !motionFailed
}

if let plan = ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_WINDOW_PLAN"] {
    let windowPlan = try JSONDecoder().decode(WindowPlan.self, from: Data(plan.utf8))
    exit(try await compareWindowSamples(windowPlan) ? 0 : 1)
}

let pairsData = Data((ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_MOTION_PAIRS"] ?? "[]").utf8)
let motionPairs = try JSONDecoder().decode([[Int64]].self, from: pairsData)
let motionFrames = Set(motionPairs.flatMap { $0 })
var motionPixels: [Int64: (preview: [UInt8], reference: [UInt8])] = [:]
var passed = true

for path in arguments.dropFirst(5) {
    let url = URL(fileURLWithPath: path)
    guard let frame = url.deletingPathExtension().lastPathComponent.split(separator: "-").last.flatMap({ Int64($0) }),
          let png = CGImageSourceCreateWithURL(url as CFURL, nil),
          let preview = CGImageSourceCreateImageAtIndex(png, 0, nil) else {
        fatalError("Cannot read captured drawable \(url.lastPathComponent)")
    }
    let requested = CMTime(value: frame, timescale: fps)
    let (decoded, time) = try await generator.image(at: requested)
    let previewPixels = pixels(preview, width: width, height: height)
    let referencePixels = pixels(decoded, width: width, height: height)
    let diff = difference(previewPixels, referencePixels)
    if motionFrames.contains(frame) { motionPixels[frame] = (previewPixels, referencePixels) }
    print(String(format: "Frame %3lld at %6.3fs  mean=%.4f  P95=%.4f", frame, time.seconds, diff.mean, diff.p95))
    if time != requested || diff.mean > 0.05 || diff.p95 > 0.16 { passed = false }
}
for pair in motionPairs {
    guard pair.count == 2, let early = motionPixels[pair[0]], let late = motionPixels[pair[1]] else {
        fatalError("Motion pair lacks a captured drawable")
    }
    let previewChange = difference(early.preview, late.preview).mean
    let referenceChange = difference(early.reference, late.reference).mean
    // The motion preset deliberately selects a stationary profile for some photos.
    // Allow a small difference between two decoded poses from H.264 compression.
    let stationary = referenceChange < 0.002 && previewChange < 0.002
    print(String(
        format: "Motion frames %lld→%lld, preview=%.4f reference=%.4f %@",
        pair[0], pair[1], previewChange, referenceChange, stationary ? "hold" : "moving"
    ))
    if referenceChange >= 0.002 && previewChange == 0 { passed = false }
}
if !passed { exit(1) }
