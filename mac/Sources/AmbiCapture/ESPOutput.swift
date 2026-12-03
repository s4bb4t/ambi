import Foundation
import os

// One socket and serial queue for the current board revision.
final class ESPOutput: @unchecked Sendable {
    private struct Frame {
        let generation: UUID
        let colors: [ZoneColor]
    }

    private let socket: UDPSocket
    private let endpoint: UDPEndpoint
    private let revision: UInt32
    private let queue = DispatchQueue(label: "ambi.esp.output", qos: .userInitiated)
    private let mailbox = OSAllocatedUnfairLock(initialState: (
        generations: [UInt32: UUID](), pending: [UInt32: Frame]()
    ))
    private let ready: DispatchSourceUserDataAdd
    private let refresh: DispatchSourceTimer
    private var generations: [UInt32: UUID] = [:]
    private var latest: [UInt16: ZoneReading] = [:]
    private var inactive: Set<UInt16> = []
    private var sent: [UInt16: RGB] = [:]
    private var correction = ColorCorrection(ColorSettings())
    private var enabled = true
    private var closed = false

    init(endpoint: UDPEndpoint, revision: UInt32) throws {
        socket = try UDPSocket()
        self.endpoint = endpoint
        self.revision = revision
        ready = DispatchSource.makeUserDataAddSource(queue: queue)
        refresh = DispatchSource.makeTimerSource(queue: queue)
        ready.setEventHandler { [weak self] in self?.drain() }
        refresh.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        refresh.setEventHandler { [weak self] in self?.resend() }
        ready.activate()
        refresh.activate()
    }

    deinit {
        ready.cancel()
        refresh.cancel()
    }

    func submit(_ colors: [ZoneColor], display: UInt32, generation: UUID) {
        let accepted = mailbox.withLock { state in
            guard state.generations[display] == generation else { return false }
            state.pending[display] = Frame(generation: generation, colors: colors)
            return true
        }
        if accepted { ready.add(data: 1) }
    }

    func applyLayout(generations: [UInt32: UUID], inactive: [UInt16]) {
        // Update the queue before accepting frames from the incoming streams.
        queue.async {
            guard !self.closed else { return }
            self.generations = generations
            self.inactive = Set(inactive)
            for zone in inactive {
                self.latest.removeValue(forKey: zone)
                self.send(zone, color: .black)
            }
        }
        mailbox.withLock { state in
            state.generations = generations
            state.pending = state.pending.filter { generations[$0.key] == $0.value.generation }
        }
    }

    func setLighting(enabled: Bool, settings: ColorSettings) {
        queue.async {
            guard !self.closed else { return }
            self.enabled = enabled
            self.correction = ColorCorrection(settings)
            for (zone, raw) in self.latest { self.update(zone, raw: raw) }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if !self.closed {
                    self.closed = true
                    self.refresh.cancel()
                    self.ready.cancel()
                    for zone in self.latest.keys { self.send(zone, color: .black) }
                    for zone in self.inactive { self.send(zone, color: .black) }
                }
                continuation.resume()
            }
        }
    }

    private func drain() {
        let frames = mailbox.withLock { state in
            let frames = state.pending
            state.pending.removeAll()
            return frames
        }
        guard !closed else { return }
        for (display, frame) in frames where generations[display] == frame.generation {
            for sample in frame.colors where latest[sample.zone] != sample.reading {
                latest[sample.zone] = sample.reading
                update(sample.zone, raw: sample.reading)
            }
        }
    }

    private func resend() {
        guard !closed else { return }
        for (zone, raw) in latest { send(zone, color: enabled ? correction.apply(raw) : .black) }
        for zone in inactive { send(zone, color: .black) }
    }

    private func update(_ zone: UInt16, raw: ZoneReading) {
        let color = enabled ? correction.apply(raw) : .black
        if sent[zone] != color { send(zone, color: color) }
    }

    private func send(_ zone: UInt16, color: RGB) {
        let message = #"{"v":1,"type":"zone.color","revision":\#(revision),"zone":\#(zone),"r":\#(color.r),"g":\#(color.g),"b":\#(color.b)}"#
        if socket.send(message, to: endpoint) { sent[zone] = color }
    }
}
