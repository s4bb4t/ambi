import CoreVideo
import Foundation

@main struct Sampling {
    static func main() {
        var image: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 960, 540, kCVPixelFormatType_32BGRA, nil, &image) == 0)
        let buffer = image!
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer)!, 83, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let edges = MonitorEdge.allCases.map { EdgeID(monitor: "test", edge: $0) }
        let areas = StripSettings().allocations(zones: Array(0..<92), connected: edges)
        let output = CaptureOutput(areas: areas, onFrame: { _,_ in }, onError: { _ in })
        let colors = output.sampleColors(buffer)!
        precondition(colors.count == 92 && colors.allSatisfy { $0.reading.color == RGB(r:83,g:83,b:83) })
        let reading = ZoneReading(color: RGB(r: 100, g: 100, b: 100), entropy: 0)
        precondition(ColorCorrection(ColorSettings(brightness: 50)).apply(reading).r == 50)
        precondition(BrightnessEntropy.normalized(Array(repeating: 32, count: 8), count: 256) == 255)
        output.setEntropy(ColorSettings(entropy: 100))
        precondition(output.sampleColors(buffer) == colors)
        output.setEntropy(ColorSettings())
        var total = 0
        let elapsed = ContinuousClock().measure {
            for _ in 0..<5000 { total += output.sampleColors(buffer)!.count }
        }
        print(total, "zones, mean per frame", elapsed / 5000)
    }
}
