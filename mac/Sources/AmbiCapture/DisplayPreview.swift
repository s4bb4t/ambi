import SwiftUI

struct DisplayPreview: View {
    let display: CaptureModel.DisplayOption
    let settings: StripSettings
    let allocations: [EdgeID: EdgeAllocation]
    @ObservedObject var preview: EdgePreviewColors

    var body: some View {
        let size = display.screen.frame.size
        let edges = display.edges
        let zones = edges.compactMap { allocations[$0] }
        let correction = preview.correction
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                Canvas { context, bounds in
                    for id in edges {
                        let edge = settings[id]
                        let rect = scale(id.edge.rect(for: edge), to: bounds)
                        let tint = edge.enabled ? Color.cyan : Color.secondary
                        context.fill(Path(rect), with: .color(tint.opacity(0.13)))
                        context.stroke(Path(rect), with: .color(tint.opacity(0.55)), lineWidth: 0.8)
                    }
                    for edge in zones {
                        for (index, area) in edge.areas.enumerated() {
                            let rect = scale(area.rect, to: bounds)
                            let raw = preview.colors[area.id]
                            let tint = raw.map { color(correction.apply($0)) }
                                ?? Color.cyan.opacity(index.isMultiple(of: 2) ? 0.36 : 0.20)
                            let path = Path(rect)
                            context.fill(path, with: .color(tint))
                            context.stroke(path, with: .color(.primary.opacity(0.40)), lineWidth: 0.65)
                            if rect.width >= 18, rect.height >= 12 {
                                context.draw(Text(String(edge.position(at: index)))
                                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.shadow(.drop(color: .black, radius: 2))),
                                             at: CGPoint(x: rect.midX, y: rect.midY))
                            }
                        }
                    }
                    if let area = zones.lazy.flatMap(\.areas).first(where: { $0.id == preview.inspected }) {
                        context.stroke(Path(scale(area.rect, to: bounds)), with: .color(.yellow), lineWidth: 2)
                    }
                }
                .background(.quaternary)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { event in
                    let point = CGPoint(x: event.location.x / max(1, geometry.size.width),
                                        y: event.location.y / max(1, geometry.size.height))
                    // At shared corners use the last painted zone.
                    preview.inspected = zones.reversed().lazy.flatMap(\.areas)
                        .first { $0.rect.contains(point) }?.id
                })
            }
            .aspectRatio(size.width / max(1, size.height), contentMode: .fit)

            if let id = preview.inspected,
               let edge = zones.first(where: { $0.areas.contains { $0.id == id } }),
               let index = edge.areas.firstIndex(where: { $0.id == id }) {
                Text("\(edge.id.edge.title) · Диод № \(edge.position(at: index)) · Зона ESP \(id)")
                    .foregroundStyle(.primary)
            } else {
                Text("Нажмите на ячейку, чтобы увидеть номер.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private func scale(_ rect: CGRect, to bounds: CGSize) -> CGRect {
        CGRect(x: rect.minX * bounds.width, y: rect.minY * bounds.height,
               width: rect.width * bounds.width, height: rect.height * bounds.height)
    }

    private func color(_ rgb: RGB) -> Color {
        Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
    }
}

struct ContentView: View {
    @ObservedObject var model: CaptureModel

    var body: some View {
        VStack(spacing: 0) {
            connection
                .padding([.top, .horizontal], 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stripControls
                    if model.hasManualBoardLayout {
                        Label("ESP вернула ручную раскладку. Физические участки определяются её привязками.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    colorControls
                    ForEach(model.displays) { display in
                        monitorControls(display)
                    }
                }
                .padding(20)
            }

            status
        }
        .toolbar {
            Toggle(isOn: $model.showOutlines) {
                Label("Рамки на экранах", systemImage: "viewfinder")
            }
            .toggleStyle(.button)

            Button {
                Task {
                    if !model.running { commitAddress() }
                    await model.toggleCapture()
                }
            } label: {
                Label(model.running ? "Остановить" : "Начать захват",
                      systemImage: model.running ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy || model.displays.isEmpty)
        }
        .onAppear { model.activate() }
        .onDisappear { model.showOutlines = false }
    }

    private var connection: some View {
        HStack(spacing: 12) {
            Image(systemName: "network")
            TextField("Адрес ESP, например 192.168.1.20:7778", text: $model.addressInput,
                      prompt: Text(model.automaticTarget ?? "Автопоиск или IP:порт"))
                .onSubmit { Task { await loadAddress() } }
                .disabled(model.running || model.busy)
            if model.receivers.count > 1 && model.manualAddress.isEmpty {
                Menu("Выбрать ESP") {
                    ForEach(model.receivers, id: \.self) { receiver in
                        Button(receiver) { Task { await model.connect(to: receiver) } }
                    }
                }
                .disabled(model.running || model.busy)
            }
            Button("Получить зоны") { Task { await loadAddress() } }
                .disabled(model.busy || (model.addressInput.isEmpty && model.address.isEmpty))
        }
    }

    private var stripControls: some View {
        let positions = 1...max(1, model.stripLength)
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    numberControl("Начало ленты", in: positions, value: Binding(
                        get: { model.firstPosition }, set: { model.setRange(first: $0) }
                    ))
                    numberControl("Конец ленты", in: positions, value: Binding(
                        get: { model.lastPosition }, set: { model.setRange(last: $0) }
                    ))
                    Spacer()
                    Text(model.connectedToBoard ? "Зон на плате: \(model.stripLength)" : "Локальный предпросмотр")
                        .foregroundStyle(.secondary)
                }
                .disabled(model.stripLength == 0)
                if !model.edgeOrder.isEmpty {
                    LabeledContent("Порядок ленты") {
                        Text(model.edgeOrder.map { id in
                            if model.displays.count > 1,
                               let display = model.displays.first(where: { $0.key == id.monitor }) {
                                return "\(display.screen.localizedName): \(id.edge.title)"
                            }
                            return id.edge.title
                        }.joined(separator: " → "))
                        .multilineTextAlignment(.trailing)
                    }
                    .font(.callout)
                }
            }
        } label: {
            Label("Лента", systemImage: "lightstrip")
        }
    }

    private var colorControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    colorSlider("Яркость", value: colorValue(\.brightness), range: 0...100)
                    colorSlider("Насыщенность", value: colorValue(\.saturation), range: 0...300)
                    colorSlider("Чувствительность", value: colorValue(\.sensitivity), range: 10...500,
                                help: "Усиливает отклик на слабый сигнал с плавным ограничением светлых тонов.")
                    colorSlider("Гамма", value: colorValue(\.gamma, fallback: 100), range: 25...300,
                                gamma: true, help: "Осветляет или затемняет полутона.")
                    colorSlider("Контраст", value: colorValue(\.contrast), range: 50...150)
                    colorSlider("Энтропия", value: colorValue(\.entropy, fallback: 0), range: 0...100,
                                help: "Приглушает зоны с однородной яркостью.")
                    colorSlider("Порог темноты", value: colorValue(\.darkThreshold, fallback: 0), range: 0...100,
                                help: "Если яркость зоны не выше порога, она гаснет или показывает фоновый цвет.")
                }

                Divider()
                HStack {
                    Toggle("Подсвечивать тёмные зоны", isOn: Binding(
                        get: { model.colorSettings.useDarkColor ?? false },
                        set: { enabled in model.editColor { $0.useDarkColor = enabled } }
                    ))
                    Spacer()
                    ColorPicker("Цвет фона", selection: backgroundColor, supportsOpacity: false)
                        .disabled(model.colorSettings.useDarkColor != true)
                }
            }
            .padding(.top, 4)
        } label: {
            Label("Цвет", systemImage: "slider.horizontal.3")
        }
    }

    private var backgroundColor: Binding<Color> {
        Binding {
            let rgb = model.colorSettings.darkColor ?? .backgroundDefault
            return Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
        } set: { value in
            guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
            model.editColor {
                $0.darkColor = RGB(r: UInt8(clamping: Int((rgb.redComponent * 255).rounded())),
                                   g: UInt8(clamping: Int((rgb.greenComponent * 255).rounded())),
                                   b: UInt8(clamping: Int((rgb.blueComponent * 255).rounded())))
            }
        }
    }

    private func colorValue(_ key: WritableKeyPath<ColorSettings, Int>) -> Binding<Double> {
        Binding(get: { Double(model.colorSettings[keyPath: key]) },
                set: { value in model.editColor { $0[keyPath: key] = Int(value) } })
    }

    private func colorValue(_ key: WritableKeyPath<ColorSettings, Int?>, fallback: Int) -> Binding<Double> {
        Binding(get: { Double(model.colorSettings[keyPath: key] ?? fallback) },
                set: { value in model.editColor { $0[keyPath: key] = Int(value) } })
    }

    private func colorSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                             gamma: Bool = false, help: String = "") -> some View {
        GridRow {
            Text(title)
            Slider(value: value, in: range, step: 1) { Text(title) }
                .labelsHidden()
            Group {
                if gamma {
                    Text((value.wrappedValue / 100).formatted(.number.precision(.fractionLength(2))))
                } else {
                    Text("\(Int(value.wrappedValue))%")
                }
            }
            .monospacedDigit()
            .frame(width: 46, alignment: .trailing)
        }
        .help(help)
    }

    private func numberControl(_ title: String, in range: ClosedRange<Int>, value: Binding<Int>) -> some View {
        let bounded = Binding(
            get: { value.wrappedValue },
            set: { value.wrappedValue = min(range.upperBound, max(range.lowerBound, $0)) }
        )
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption)
            Stepper(value: bounded, in: range) {
                TextField(title, value: bounded, format: .number.grouping(.never))
                    .labelsHidden()
                    .monospacedDigit()
                    .frame(width: 56)
            }
        }
    }

    private func monitorControls(_ display: CaptureModel.DisplayOption) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                DisplayPreview(display: display, settings: model.settings,
                               allocations: model.allocations, preview: model.preview)
                    .frame(maxWidth: 450)
                    .frame(maxWidth: .infinity)
                ForEach(display.edges, id: \.self) { id in
                    Divider()
                    edgeControls(id)
                }
            }
            .padding(.top, 4)
        } label: {
            Label(display.screen.localizedName, systemImage: "display")
        }
    }

    private func edgeControls(_ id: EdgeID) -> some View {
        let binding = Binding(get: { model.settings[id] }, set: { value in model.editEdge(id, value) })
        let edge = binding.wrappedValue
        let order = model.edgeOrder
        let zoneCount = model.allocations[id]?.areas.count ?? 0
        let span = edge.span
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(id.edge.title, isOn: binding.enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                Spacer()
                let isFirst = order.first == id
                Button {
                    model.moveEdge(id, to: 0)
                } label: {
                    Label(isFirst ? "Начало" : "В начало", systemImage: isFirst ? "flag.fill" : "flag")
                        .font(.caption)
                        .foregroundStyle(isFirst ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(!edge.enabled || isFirst || model.stripLength == 0)
                .help(isFirst ? "Начало ленты" : "Сделать началом ленты")
                .accessibilityLabel(isFirst ? "Начало ленты" : "Сделать началом ленты")
                if let range = model.allocations[id] {
                    Text(range.first == range.last ? "№ \(range.first)" : "№ \(range.first) → \(range.last)")
                        .monospacedDigit()
                } else {
                    Text(edge.enabled ? "Нет диодов" : "Выключено")
                }
            }
            HStack {
                if edge.enabled {
                    Picker("Место на ленте", selection: Binding(
                        get: { order.firstIndex(of: id) ?? 0 },
                        set: { model.moveEdge(id, to: $0) }
                    )) {
                        ForEach(order.indices, id: \.self) { index in
                            Text("Место на ленте: \(index + 1)").tag(index)
                        }
                    }
                    .help("Выберите, каким по счёту идёт блок среди включённых сторон")
                }
                Spacer(minLength: 4)
                Picker("Направление отсчёта", selection: binding.reversed) {
                    Text(id.edge.direction(reversed: false)).tag(false)
                    Text(id.edge.direction(reversed: true)).tag(true)
                }
            }
            .labelsHidden()
            .disabled(!edge.enabled)
            HStack {
                Slider(value: Binding(
                    get: { Double(edge.depth) }, set: { depth in binding.depth.wrappedValue = Int(depth) }
                ), in: 1...50, step: 1) {
                    Text("Глубина захвата")
                }
                Text("\(edge.depth)%")
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            .disabled(!edge.enabled)
            HStack(spacing: 16) {
                numberControl(id.edge.horizontal ? "Отступ слева, %" : "Отступ сверху, %",
                              in: 0...(span.upperBound - 1), value: Binding(
                    get: { span.lowerBound },
                    set: { value in binding.startInset.wrappedValue = value == 0 ? nil : value }
                ))
                numberControl(id.edge.horizontal ? "Отступ справа, %" : "Отступ снизу, %",
                              in: 0...(99 - span.lowerBound), value: Binding(
                    get: { 100 - span.upperBound },
                    set: { value in binding.endInset.wrappedValue = value == 0 ? nil : value }
                ))
            }
            .disabled(!edge.enabled)

            HStack(spacing: 16) {
                Toggle("Авто (число зон)", isOn: Binding(
                    get: { edge.zoneCount == nil },
                    set: { automatic in binding.zoneCount.wrappedValue = automatic ? nil : max(1, zoneCount) }
                ))
                if let requested = edge.zoneCount {
                    let capacity = abs(model.lastPosition - model.firstPosition) + 1
                    numberControl("Число зон", in: 1...max(capacity, requested), value: Binding(
                        get: { requested },
                        set: { value in binding.zoneCount.wrappedValue = value }
                    ))
                } else {
                    Text("Зон: \(zoneCount)")
                        .monospacedDigit()
                }
            }
            .disabled(!edge.enabled || model.stripLength == 0)
            if edge.enabled, let requested = edge.zoneCount, zoneCount < requested {
                Label("Выделено \(zoneCount) из \(requested) зон. Проверьте диапазон ленты и размеры блоков.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if !model.message.isEmpty || model.pendingSettings || model.busy {
            HStack {
                if !model.message.isEmpty {
                    Label(model.message, systemImage: "exclamationmark.triangle")
                    if model.needsScreenPermission {
                        Button("Настройки записи экрана") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                } else if model.pendingSettings {
                    Label("Сохранение в течение 3 секунд", systemImage: "clock")
                } else {
                    ProgressView().controlSize(.small)
                    Text("Обновление захвата…")
                }
                Spacer()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding([.horizontal, .bottom], 20)
        }
    }

    private func commitAddress() {
        let value = model.addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != model.target { model.setAddress(value) }
    }

    private func loadAddress() async {
        commitAddress()
        await model.loadLayout()
    }
}
