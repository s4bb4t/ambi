import Foundation

struct ColorSettings: Codable, Equatable, Sendable {
    var brightness = 100
    var saturation = 100
    var sensitivity = 100
    var contrast = 100
    // Optional so stored settings from earlier builds keep their values.
    var gamma: Int?
    var entropy: Int?
    var darkThreshold: Int?
    var useDarkColor: Bool?
    var darkColor: RGB?
}

struct ColorCorrection {
    private let levels: [Double]
    private let saturation: Double
    private let brightness: Double
    private let entropy: Double
    private let threshold: Double
    private let darkColor: RGB

    init(_ settings: ColorSettings) {
        let gamma = 100.0 / Double(max(1, settings.gamma ?? 100))
        let sensitivity = Double(max(1, settings.sensitivity)) / 100
        let contrast = Double(settings.contrast) / 100
        levels = (0...255).map { value in
            let input = pow(Double(value) / 255, gamma)
            let response = input * sensitivity / (1 + (sensitivity - 1) * input)
            return min(255, max(0, ((response - 0.5) * contrast + 0.5) * 255))
        }
        saturation = Double(settings.saturation) / 100
        brightness = Double(settings.brightness) / 100
        entropy = Double(settings.entropy ?? 0) / 100
        threshold = Double(settings.darkThreshold ?? 0) * 255 / 100
        darkColor = settings.useDarkColor == true ? (settings.darkColor ?? .backgroundDefault) : .black
    }

    func apply(_ sample: ZoneReading) -> RGB {
        let color = sample.color
        if luma(Double(color.r), Double(color.g), Double(color.b)) <= threshold {
            return RGB(r: byte(Double(darkColor.r) * brightness),
                       g: byte(Double(darkColor.g) * brightness),
                       b: byte(Double(darkColor.b) * brightness))
        }

        let r = levels[Int(color.r)], g = levels[Int(color.g)], b = levels[Int(color.b)]
        let gray = luma(r, g, b)
        let level = brightness * (1 - entropy * (1 - Double(sample.entropy) / 255))
        func channel(_ value: Double) -> UInt8 {
            byte((gray + (value - gray) * saturation) * level)
        }
        return RGB(r: channel(r), g: channel(g), b: channel(b))
    }

    private func luma(_ r: Double, _ g: Double, _ b: Double) -> Double {
        r * 0.2126 + g * 0.7152 + b * 0.0722
    }

    private func byte(_ value: Double) -> UInt8 {
        UInt8(clamping: Int(value.rounded()))
    }
}
