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
                get: { model.running && model.lighting },
                set: { enabled in Task { await model.setLighting(enabled) } }
            ))
            .toggleStyle(.switch)
            .disabled(model.busy)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label("Яркость", systemImage: "sun.max")
                    Spacer()
                    Text("\(model.colorSettings.brightness)%").monospacedDigit()
                }
                Slider(value: Binding(
                    get: { Double(model.colorSettings.brightness) },
                    set: { value in model.editColor { $0.brightness = Int(value) } }
                ), in: 0...100, step: 1) {
                    Text("Яркость")
                }
                .labelsHidden()
            }

            Divider()
            Button("Открыть настройки Ambi") {
                openWindow(id: "capture")
                NSApp.activate()
            }
        }
        .padding(17)
        .frame(width: 270)
    }
}
