import AppKit
import CoreMedia
import ScreenCaptureKit
import SwiftUI

#if !HOMENET
@main
struct AmbiCaptureApp: App {
    @NSApplicationDelegateAdaptor(AmbiApplicationDelegate.self) private var appDelegate
    @StateObject private var model = CaptureModel()

    var body: some Scene {
        Window("Ambi Capture", id: "capture") {
            ContentView(model: model)
                .frame(minWidth: 590, minHeight: 540)
                .onAppear { [model] in
                    appDelegate.onQuit = { [weak model] in await model?.prepareToQuit() }
                }
        }
        .defaultSize(width: 720, height: 620)

        MenuBarExtra("Ambi Capture", systemImage: "display") {
            LightingMenu(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

#endif

final class AmbiApplicationDelegate: NSObject, NSApplicationDelegate {
    var onQuit: (@MainActor () async -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let onQuit else { return .terminateNow }
        Task { @MainActor in
            await onQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
final class CaptureModel: ObservableObject {
    struct DisplayOption: Identifiable {
        let id: CGDirectDisplayID
        let key: String
        let screen: NSScreen

        var edges: [EdgeID] { MonitorEdge.allCases.map { EdgeID(monitor: key, edge: $0) } }
    }

    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var needsScreenPermission = false
    var pendingSettings: Bool { settingsTimer != nil }
    @Published private(set) var receivers: [String] = []
    @Published private(set) var automaticTarget: String?
    @Published private(set) var displays: [DisplayOption] = []
    @Published private(set) var settings = StripSettings()
    var stripLength: Int { zoneIDs.count }
    @Published private(set) var allocations: [EdgeID: EdgeAllocation] = [:]
    let preview = EdgePreviewColors()
    @Published var showOutlines = false { didSet { updateOutlines() } }
    var colorSettings: ColorSettings { settings.color ?? ColorSettings() }
    private var autoConnect = true
    @Published var addressInput = UserDefaults.standard.string(forKey: "espTarget") ?? ""
    @Published private(set) var target = UserDefaults.standard.string(forKey: "espTarget") ?? ""

    var manualAddress: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }
    var address: String { manualAddress.isEmpty ? (automaticTarget ?? "") : manualAddress }
    var edgeOrder: [EdgeID] { settings.enabledOrder(connectedEdges) }
    var connectedToBoard: Bool { layout != nil }
    var hasManualBoardLayout: Bool { layout.map { !$0.matchesAutomaticLayout } ?? false }

    private var connectedEdges: [EdgeID] { displays.flatMap(\.edges) }
    private var settingsKey: String { "stripEdges.\(address)" }
    private var zoneIDs: [UInt16] = Array(0..<64)
    private var layout: ESPLayout?
    @Published private var settingsTimer: Task<Void, Never>?
    private var needsApply = false
    private var topologyChanged = false
    private var endpoint: UDPEndpoint?
    private var espOutput: ESPOutput?
    private var streams: [CGDirectDisplayID: (stream: SCStream, output: CaptureOutput)] = [:]
    private var activeAreas: [EdgeAllocation]?
    private var outlines: [EdgeID: NSPanel] = [:]
    private var generations: [CGDirectDisplayID: UUID] = [:]
    private var requestedScreenPermission = false

    func refresh() {
        displays = NSScreen.screens.compactMap { screen -> DisplayOption? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                as? NSNumber else { return nil }
            let id = number.uint32Value
            let key = CGDisplayCreateUUIDFromDisplayID(id).map {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
            } ?? String(id)
            return DisplayOption(id: id, key: key, screen: screen)
        }.sorted {
            ($0.screen.frame.minX, -$0.screen.frame.maxY, $0.id) <
                ($1.screen.frame.minX, -$1.screen.frame.maxY, $1.id)
        }
        rebuildPreview()
    }

    func setAddress(_ value: String) {
        guard !busy, !running, value != target || automaticTarget != nil else { return }
        saveSettings()
        policy.wanted = false
        target = value
        UserDefaults.standard.set(value, forKey: "espTarget")
        automaticTarget = nil
        setLayout(nil)
        restoreSettings()
        message = ""
    }

    private var policy = CapturePolicy()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var monitor: Task<Void, Never>?
    private let startup = CaptureStartup()
    private var restart = false
    private var quitting = false

    func activate() {
        guard monitor == nil else { return }
        restoreSettings()
        refresh()
        policy.wanted = !manualAddress.isEmpty
        policy.screensSleeping = allScreensAsleep
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.power(system: true) }
        observe(workspace, NSWorkspace.didWakeNotification) {
            $0.refresh()
            $0.power(system: false, screens: $0.allScreensAsleep)
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.power(screens: true) }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.power(screens: false) }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { $0.displaysChanged() }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkCapture()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         action: @escaping @MainActor (CaptureModel) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    private var allScreensAsleep: Bool {
        displays.allSatisfy { CGDisplayIsAsleep($0.id) != 0 || CGDisplayIsActive($0.id) == 0 }
    }

    private func power(system: Bool? = nil, screens: Bool? = nil) {
        if let system { policy.systemSleeping = system }
        if let screens { policy.screenNotification(asleep: screens) }
        if !policy.awake {
            // Invalidate callbacks immediately, even during an in-flight stream start.
            generations.removeAll()
            startup.cancel()
            restart = running
            reconcile()
        } else {
            displaysChanged()
            Task { await checkCapture() }
        }
    }

    private func checkCapture() async {
        guard !quitting, policy.canPoll() else { return }
        if policy.screensSleeping { refresh() }
        if policy.screensSleeping != allScreensAsleep {
            power(screens: allScreensAsleep)
            return
        }
        guard !busy, policy.awake else { return }
        if running {
            if CapturePolicy.stale(streams.values.map { $0.output.lastActivity }, at: .now) {
                captureFailed("Нет кадров. Перезапускаю захват…")
            } else if let output = espOutput, let layout,
                      let (next, peer) = try? await ESPClient.fetchLayout(target: address, current: layout),
                      output === espOutput, !busy, policy.shouldRun, !quitting,
                      next.revision != layout.revision || next.frameRGB != layout.frameRGB || peer != endpoint {
                busy = true
                defer { finishOperation() }
                await stop()
                endpoint = peer
                setLayout(next)
                await start(requestPermission: false)
            }
        } else if policy.wanted {
            guard !needsScreenPermission || CGPreflightScreenCaptureAccess() else { return }
            await toggleCapture(requestPermission: false)
        } else if address.isEmpty && autoConnect {
            do {
                let found = try await ESPClient.discover()
                guard !quitting, policy.awake, !busy, !running, autoConnect, address.isEmpty else { return }
                receivers = found
                if found.count == 1 { await connect(to: found[0]) }
            } catch {
                if address.isEmpty && !running { message = error.localizedDescription }
            }
        }
    }

    func connect(to receiver: String) async {
        guard !busy, !running, manualAddress.isEmpty else { return }
        saveSettings()
        automaticTarget = receiver
        restoreSettings()
        await loadLayout()
        if layout == nil {
            automaticTarget = nil
            restoreSettings()
        } else if autoConnect {
            await toggleCapture(requestPermission: false)
        }
    }

    func loadLayout() async {
        guard !busy, !address.isEmpty else { return }
        busy = true
        defer { finishOperation() }
        let resume = running
        if resume { await stop() }
        if await fetchLayout(), resume {
            await start(requestPermission: false)
        }
    }

    private func fetchLayout() async -> Bool {
        message = ""
        do {
            let (layout, endpoint) = try await ESPClient.fetchLayout(target: address)
            self.endpoint = endpoint
            setLayout(layout)
            return true
        } catch {
            setLayout(nil)
            message = error.localizedDescription
            return false
        }
    }

    private func setLayout(_ layout: ESPLayout?) {
        self.layout = layout
        if layout == nil { endpoint = nil }
        zoneIDs = layout?.zoneIDs ?? Array(0..<64)
        rebuildPreview()
    }

    func editEdge(_ id: EdgeID, _ value: EdgeSettings) {
        edit { $0[id] = value }
    }

    func moveEdge(_ id: EdgeID, to position: Int) {
        edit { $0.moveEnabledEdge(id, to: position, connected: connectedEdges) }
    }

    func setRange(first: Int? = nil, last: Int? = nil) {
        guard stripLength > 0 else { return }
        edit {
            if let first { $0.first = min(stripLength, max(1, first)) }
            if let last { $0.last = min(stripLength, max(1, last)) }
        }
    }

    var firstPosition: Int { min(max(1, stripLength), settings.first) }
    var lastPosition: Int { min(max(1, stripLength), settings.last ?? stripLength) }

    func editColor(_ change: (inout ColorSettings) -> Void) {
        var color = colorSettings
        change(&color)
        guard color != colorSettings else { return }
        edit(geometry: false) { $0.color = color }
        updateLighting()
    }

    private func edit(geometry: Bool = true, _ change: (inout StripSettings) -> Void) {
        var draft = settings
        change(&draft)
        guard draft != settings else { return }
        settings = draft
        if geometry { rebuildPreview() }
        // The deadline belongs to the first edit. Continuous dragging cannot postpone it.
        guard settingsTimer == nil else { return }
        settingsTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.settingsTimer = nil
            self.saveSettings()
            self.needsApply = true
            self.reconcile()
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    private func restoreSettings() {
        settingsTimer?.cancel()
        settingsTimer = nil
        needsApply = false
        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode(StripSettings.self, from: data) {
            settings = saved
        } else {
            settings = StripSettings()
        }
        rebuildPreview()
    }

    private func rebuildPreview() {
        let zones = settings.allocations(zones: zoneIDs, connected: connectedEdges)
        allocations = Dictionary(uniqueKeysWithValues: zones.map { ($0.id, $0) })
        updateOutlines()
    }

    private func updateLighting() {
        let color = colorSettings
        for stream in streams.values {
            stream.output.setEntropy(color)
        }
        preview.correction = ColorCorrection(color)
        espOutput?.setCorrection(preview.correction)
    }

    func toggleCapture(requestPermission: Bool = true) async {
        guard !busy else { return }
        busy = true
        defer { finishOperation() }

        policy.wanted = !running
        autoConnect = policy.wanted
        if running {
            await stop()
            message = ""
        } else {
            guard policy.awake else { return }
            if !address.isEmpty && layout == nil, !(await fetchLayout()) { return }
            await start(requestPermission: requestPermission)
        }
    }

    private func start(requestPermission: Bool) async {
        guard policy.shouldRun, !quitting else { return }
        guard !displays.isEmpty else {
            message = "Подключите монитор."
            return
        }
        message = ""
        running = true
        await applyCapture(requestPermission: requestPermission)
    }

    private func applyCapture(requestPermission: Bool) async {
        guard policy.shouldRun, !quitting else { return }
        let areas = connectedEdges.compactMap { allocations[$0] }
        guard areas != activeAreas else { return }
        if !areas.isEmpty {
            if !CGPreflightScreenCaptureAccess(), requestPermission && !requestedScreenPermission {
                requestedScreenPermission = true
                _ = CGRequestScreenCaptureAccess()
            }
            needsScreenPermission = !CGPreflightScreenCaptureAccess()
            guard !needsScreenPermission else {
                await stop()
                message = "Разрешите приложению запись экрана в Системных настройках."
                return
            }
        }

        do {
            if espOutput == nil, let layout, let endpoint {
                espOutput = try ESPOutput(endpoint: endpoint, revision: layout.revision, zones: layout.zoneIDs, frameRGB: layout.frameRGB)
            }
            updateLighting()

            let previous = Dictionary(grouping: activeAreas ?? [], by: \.id.monitor)
            let current = Dictionary(grouping: areas, by: \.id.monitor)
            let unchanged = Set(displays.compactMap { option -> CGDirectDisplayID? in
                guard streams[option.id] != nil, previous[option.key] == current[option.key]
                else { return nil }
                return option.id
            })
            var nextGenerations = generations.filter { unchanged.contains($0.key) }
            let starting = displays.filter { current[$0.key] != nil && !unchanged.contains($0.id) }
            for display in starting { nextGenerations[display.id] = UUID() }
            generations = nextGenerations

            let used = Set(areas.flatMap { $0.areas.map(\.id) })
            espOutput?.applyLayout(generations: nextGenerations, inactive: zoneIDs.filter { !used.contains($0) })
            stopStreams(except: unchanged)
            let kept = displays.filter { unchanged.contains($0.id) }
                .flatMap { current[$0.key] ?? [] }.flatMap { $0.areas.map(\.id) }
            preview.retain(Set(kept))
            activeAreas = areas
            if !starting.isEmpty {
                try await startup.run { try await self.startStreams(starting, areas: current) }
            }
        } catch {
            await stop()
            if !(error is CancellationError) { message = error.localizedDescription }
        }
    }

    private func startStreams(_ starting: [DisplayOption],
                              areas: [String: [EdgeAllocation]]) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )
        try Task.checkCancellation()
        let ownApp = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
        }
        for option in starting {
            guard let monitorAreas = areas[option.key], let generation = generations[option.id]
            else { continue }
            guard let display = content.displays.first(where: { $0.displayID == option.id }) else {
                throw NSError(domain: "Ambi.Capture", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Монитор «\(option.screen.localizedName)» недоступен для захвата."
                ])
            }

            let filter = SCContentFilter(
                display: display, excludingApplications: ownApp, exceptingWindows: []
            )
            let config = SCStreamConfiguration()
            let nativeWidth = max(1, CGDisplayPixelsWide(option.id))
            let nativeHeight = max(1, CGDisplayPixelsHigh(option.id))
            let longestEdge = max(nativeWidth, nativeHeight)
            // Keep at least a few source pixels per zone along a crowded edge.
            let mostZones = monitorAreas.map { $0.areas.count }.max() ?? 1
            let limit = min(1920, max(960, mostZones * 8))
            let scale = min(1.0, Double(limit) / Double(longestEdge))
            config.width = max(1, Int((Double(nativeWidth) * scale).rounded()))
            config.height = max(1, Int((Double(nativeHeight) * scale).rounded()))
            config.scalesToFit = true
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            // UDP v1 sends a datagram per changed zone. Limit the worst case on long strips.
            let fps = layout?.frameRGB == true ? 60 : min(60, max(20, 3600 / max(1, zoneIDs.count)))
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
            config.queueDepth = 3
            config.showsCursor = false

            let id = display.displayID
            let espOutput = espOutput
            let output = CaptureOutput(areas: monitorAreas) { [weak self] colors, updatePreview in
                espOutput?.submit(colors, display: id, generation: generation)
                if updatePreview {
                    Task { @MainActor in
                        guard let self, self.generations[id] == generation else { return }
                        self.preview.update(colors)
                    }
                }
            } onError: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.generations[id] == generation else { return }
                    self.captureFailed(error)
                }
            }

            output.setEntropy(colorSettings)
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            // Stop even a stream whose startup callback never arrives.
            streams[id] = (stream, output)
            try await stream.startCapture()
            guard !Task.isCancelled, generations[id] == generation else {
                try? await stream.stopCapture()
                return
            }
        }
    }

    func displaysChanged() {
        topologyChanged = true
        reconcile()
    }

    private func reconcile() {
        guard !busy, !quitting else { return }
        if !restart {
            guard policy.awake, topologyChanged || needsApply else { return }
            if topologyChanged {
                refresh()
                activeAreas = nil
            }
            topologyChanged = false
            needsApply = false
            guard running else { return }
        }
        busy = true
        Task {
            if restart { await stop() }
            else { await applyCapture(requestPermission: false) }
            finishOperation()
        }
    }

    private func finishOperation() {
        busy = false
        reconcile()
    }

    private func captureFailed(_ error: String) {
        message = error
        restart = true
        reconcile()
    }

    // A failed stream may never complete shutdown. Its generation is already invalid.
    private func stopStreams(except retained: Set<CGDirectDisplayID> = []) {
        for id in Array(streams.keys) where !retained.contains(id) {
            streams.removeValue(forKey: id)?.stream.stopCapture { _ in }
        }
    }

    func prepareToQuit() async {
        quitting = true
        monitor?.cancel()
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        if pendingSettings { saveSettings() }
        settingsTimer?.cancel()
        await stop()
    }

    private func stop() async {
        restart = false
        startup.cancel()
        generations.removeAll()
        stopStreams()
        await espOutput?.stop()
        espOutput = nil
        activeAreas = nil
        preview.retain([])
        running = false
    }

    private func updateOutlines() {
        let visible = showOutlines ? connectedEdges : []
        let ids = Set(visible)
        for id in Array(outlines.keys) where !ids.contains(id) {
            outlines.removeValue(forKey: id)?.orderOut(nil)
        }

        guard showOutlines else { return }
        for display in displays {
            let screen = display.screen.frame
            for id in display.edges {
                let edge = settings[id]
                let rect = id.edge.rect(for: edge)
                let frame = CGRect(x: screen.minX + rect.minX * screen.width,
                                   y: screen.maxY - rect.maxY * screen.height,
                                   width: rect.width * screen.width, height: rect.height * screen.height)
                let panel: NSPanel
                if let existing = outlines[id] {
                    panel = existing
                } else {
                    panel = NSPanel(contentRect: frame,
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
                    panel.isOpaque = false
                    panel.backgroundColor = .clear
                    panel.hasShadow = false
                    panel.hidesOnDeactivate = false
                    panel.ignoresMouseEvents = true
                    panel.level = .floating
                    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                    panel.contentView?.wantsLayer = true
                    outlines[id] = panel
                }
                panel.contentView?.layer?.borderWidth = edge.enabled ? 2 : 1
                panel.contentView?.layer?.borderColor = (edge.enabled ? NSColor.systemCyan : .gray)
                    .withAlphaComponent(edge.enabled ? 0.9 : 0.5).cgColor
                if panel.frame != frame { panel.setFrame(frame, display: true) }
                if !panel.isVisible { panel.orderFrontRegardless() }
            }
        }
    }
}

@MainActor
final class EdgePreviewColors: ObservableObject {
    @Published private(set) var colors: [UInt16: ZoneReading] = [:]
    @Published var correction = ColorCorrection(ColorSettings())
    @Published var inspected: UInt16?

    func update(_ values: [ZoneColor]) {
        guard values.contains(where: { colors[$0.zone] != $0.reading }) else { return }
        var updated = colors
        for value in values { updated[value.zone] = value.reading }
        colors = updated
    }

    func retain(_ zones: Set<UInt16>) {
        let retained = colors.filter { zones.contains($0.key) }
        if retained != colors { colors = retained }
    }
}
