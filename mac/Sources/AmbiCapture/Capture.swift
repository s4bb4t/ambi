import os
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

struct RGB: Codable, Equatable, Sendable {
    var r, g, b: UInt8
    static let black = RGB(r: 0, g: 0, b: 0)
    static let backgroundDefault = RGB(r: 36, g: 18, b: 8)
}

struct ZoneReading: Equatable, Sendable {
    let color: RGB
    let entropy: UInt8
}

struct ZoneColor: Equatable, Sendable {
    let zone: UInt16
    let reading: ZoneReading
}

// A zone samples at most 256 pixels. Precompute n*log2(n) for Shannon entropy.
enum BrightnessEntropy {
    private static let terms = (0...256).map { $0 == 0 ? 0 : Double($0) * log2(Double($0)) }

    static func normalized(_ histogram: [Int], count: Int) -> UInt8 {
        let total = histogram.reduce(terms[count]) { $0 - terms[$1] }
        // Eight bins give a maximum of three bits.
        return UInt8(clamping: Int((total / (3 * Double(count)) * 255).rounded()))
    }
}

// Each stream owns its sampling offsets and reuses them until the buffer geometry changes.
final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let areas: [EdgeAllocation]
    private let onFrame: @Sendable ([ZoneColor], Bool) -> Void
    private let onError: @Sendable (String) -> Void
    private var geometry = (width: 0, height: 0, stride: 0)
    private var samples: [(id: UInt16, offsets: [Int])] = []
    private let needsEntropy = OSAllocatedUnfairLock(initialState: false)
    func setEntropy(_ settings: ColorSettings) {
        needsEntropy.withLock { $0 = (settings.entropy ?? 0) > 0 }
    }
    private let activity = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    var lastActivity: ContinuousClock.Instant { activity.withLock { $0 } }
    private var nextPreview = ContinuousClock.now

    let queue = DispatchQueue(label: "ambi.capture", qos: .userInitiated)

    init(areas: [EdgeAllocation], onFrame: @escaping @Sendable ([ZoneColor], Bool) -> Void,
         onError: @escaping @Sendable (String) -> Void) {
        self.areas = areas
        self.onFrame = onFrame
        self.onError = onError
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(
                  sample, createIfNecessary: false
              ) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int else { return }
        // ScreenCaptureKit reports idle frames when the desktop is static.
        if status == SCFrameStatus.idle.rawValue {
            activity.withLock { $0 = .now }
            return
        }
        guard status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return }

        let now = ContinuousClock.now
        let updatePreview = now >= nextPreview
        guard let colors = sampleColors(buffer) else { return }
        activity.withLock { $0 = now }
        if updatePreview { nextPreview = now + .milliseconds(200) }
        onFrame(colors, updatePreview)
    }

    func sampleColors(_ buffer: CVPixelBuffer) -> [ZoneColor]? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, stride >= width * 4 else { return nil }

        let size = (width, height, stride)
        if geometry != size {
            geometry = size
            samples = areas.flatMap { edge in
                edge.areas.map { area in
                    let columns = samplePositions(start: area.rect.minX, span: area.rect.width, edge: width)
                    let rows = samplePositions(start: area.rect.minY, span: area.rect.height, edge: height)
                    return (area.id, rows.flatMap { y in columns.map { x in y * stride + x * 4 } })
                }
            }
        }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self)
        else { return nil }

        let entropyEnabled = needsEntropy.withLock { $0 }
        var histogram = [Int](repeating: 0, count: 8)
        return samples.map { id, offsets in
            var r = 0, g = 0, b = 0
            if entropyEnabled { for bin in histogram.indices { histogram[bin] = 0 } }
            for offset in offsets {
                let blue = Int(base[offset]), green = Int(base[offset + 1]), red = Int(base[offset + 2])
                b += blue
                g += green
                r += red
                if entropyEnabled { histogram[(54 * red + 183 * green + 19 * blue) >> 13] += 1 }
            }
            let count = offsets.count
            func mean(_ sum: Int) -> UInt8 { UInt8((sum + count / 2) / count) }
            let color = RGB(r: mean(r), g: mean(g), b: mean(b))
            let entropy = entropyEnabled ? BrightnessEntropy.normalized(histogram, count: count) : 0
            return ZoneColor(zone: id, reading: ZoneReading(color: color, entropy: entropy))
        }
    }

    private func samplePositions(start: CGFloat, span: CGFloat, edge: Int) -> [Int] {
        let count = max(1, min(16, Int(ceil(span * CGFloat(edge)))))
        return (0..<count).map { index in
            let fraction = (CGFloat(index) + 0.5) / CGFloat(count)
            return max(0, min(edge - 1, Int((start + span * fraction) * CGFloat(edge))))
        }
    }
}
