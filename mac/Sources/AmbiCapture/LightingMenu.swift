import AppKit
import SwiftUI

struct LightingMenu: View {
    @ObservedObject var model: CaptureModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Ambi Capture", systemImage: "lightstrip")
                .font(.headline)
            Toggle("Подсветка", isOn: Binding(
                get: { model.running },
                set: { enabled in Task { if model.running != enabled { await model.toggleCapture() } } }
            ))
            .toggleStyle(.switch)
            .disabled(model.busy)

            HStack {
                Slider(value: Binding(
                    get: { Double(model.colorSettings.brightness) },
                    set: { value in model.editColor { $0.brightness = Int(value) } }
                ), in: 0...100, step: 1) {
                    Label("Яркость", systemImage: "sun.max").labelStyle(.iconOnly)
                }
                Text("\(model.colorSettings.brightness)%").monospacedDigit()
            }

            Divider()
            Button("Открыть настройки Ambi") {
                #if HOMENET
                CaptureNavigation.shared.selected = true
                openWindow(id: "home")
                #else
                openWindow(id: "capture")
                #endif
                NSApp.activate()
            }
        }
        .padding(17)
        .frame(width: 270)
    }
}
