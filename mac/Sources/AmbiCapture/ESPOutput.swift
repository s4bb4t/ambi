import Foundation
import os

// One socket and serial queue for the current board revision.
final class ESPOutput: @unchecked Sendable {
    private var socket: UDPSocket
    private var sendFailed = false
    // Queue-confined. A nil reading denotes an inactive (black) zone.
    private final class Zone {
        let offset: Int
        let prefix: String
        var reading: ZoneReading?
        var color: RGB?
        var repeatAt: ContinuousClock.Instant?

        init(id: UInt16, revision: UInt32, index: Int) {
            offset = 8 + index * 3
            prefix = #"{"v":1,"type":"zone.color","revision":\#(revision),"zone":\#(id),"r":"#
        }
    }
    // AMB2 uses layout order, independent of zone IDs or callback ordering.
    private var packet: [UInt8] = []
    private var dirty = false
    private var scheduled = false
    private var nextFrame = DispatchTime.now()
    private var heartbeat = ContinuousClock.now
    private let zones: [UInt16: Zone]
    private let endpoint: UDPEndpoint
    private let queue = DispatchQueue(label: "ambi.esp.output", qos: .userInitiated)
    private let pending = OSAllocatedUnfairLock(initialState: [UUID: [ZoneColor]]())
    private let refresh: DispatchSourceTimer
    private var generations: [UInt32: UUID] = [:]
    private var correction = ColorCorrection(ColorSettings())
    private var closed = false

    init(endpoint: UDPEndpoint, revision: UInt32, zones: [UInt16], frameRGB: Bool = false) throws {
        socket = try UDPSocket()
        self.endpoint = endpoint
        self.zones = Dictionary(uniqueKeysWithValues: zones.enumerated().map {
            ($0.element, Zone(id: $0.element, revision: revision, index: $0.offset))
        })
        if frameRGB {
            packet = Array("AMB2".utf8) + withUnsafeBytes(of: revision.bigEndian) { Array($0) }
            packet += Array(repeating: 0, count: zones.count * 3)
        }
        refresh = DispatchSource.makeTimerSource(queue: queue)
        refresh.schedule(deadline: .now() + 1, repeating: .milliseconds(250), leeway: .milliseconds(20))
        refresh.setEventHandler { [weak self] in self?.resend() }
        refresh.activate()
    }

    deinit {
        refresh.cancel()
    }

    func submit(_ colors: [ZoneColor], display: UInt32, generation: UUID) {
        // A queued task consumes only its own stream's newest frame.
        guard pending.withLock({ $0.updateValue(colors, forKey: generation) == nil }) else { return }
        queue.async { [self] in
            guard let frame = pending.withLock({ $0.removeValue(forKey: generation) }),
                  !closed, generations[display] == generation else { return }
            for sample in frame {
                guard let zone = zones[sample.zone], zone.reading != sample.reading else { continue }
                zone.reading = sample.reading
                update(zone, raw: sample.reading)
            }
            flush()
        }
    }

    func applyLayout(generations: [UInt32: UUID], inactive: [UInt16]) {
        queue.async {
            guard !self.closed else { return }
            self.generations = generations
            for id in inactive {
                guard let zone = self.zones[id] else { continue }
                zone.reading = nil
                self.send(zone, color: .black)
            }
            self.flush()
        }
    }

    func setCorrection(_ correction: ColorCorrection) {
        queue.async {
            guard !self.closed else { return }
            self.correction = correction
            for zone in self.zones.values {
                if let raw = zone.reading { self.update(zone, raw: raw) }
            }
            self.flush()
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if !self.closed {
                    self.closed = true
                    self.refresh.cancel()
                    // UDP has no acknowledgement. Space the passes on our private
                    // queue, and finish before a replacement output can start.
                    for pass in 0..<3 {
                        if pass > 0 { Thread.sleep(forTimeInterval: 0.035) }
                        self.recoverSocketIfNeeded()
                        for zone in self.zones.values { self.send(zone, color: .black) }
                        if !self.packet.isEmpty { self.transmitFrame() }
                    }
                }
                continuation.resume()
            }
        }
    }

    // Bound retries to the refresh cadence even when an entire frame fails.
    private func recoverSocketIfNeeded() {
        guard sendFailed, let replacement = try? UDPSocket() else { return }
        socket = replacement
        sendFailed = false
    }

    private func resend() {
        guard !closed else { return }
        recoverSocketIfNeeded()
        let now = ContinuousClock.now
        if !packet.isEmpty {
            if now >= heartbeat || dirty { transmitFrame() }
            return
        }
        for zone in zones.values {
            guard let color = zone.color, zone.repeatAt.map({ $0 <= now }) ?? true else { continue }
            send(zone, color: color)
        }
    }

    private func update(_ zone: Zone, raw: ZoneReading) {
        let color = correction.apply(raw)
        if zone.color != color { send(zone, color: color) }
    }

    // Coalesce multiple displays without waiting for a static screen to emit a sample.
    private func flush() {
        guard dirty, !scheduled, !closed else { return }
        if DispatchTime.now() >= nextFrame {
            transmitFrame()
        } else {
            scheduled = true
            queue.asyncAfter(deadline: nextFrame) { [weak self] in
                self?.scheduled = false
                self?.flush()
            }
        }
    }

    private func transmitFrame() {
        dirty = !packet.withUnsafeBufferPointer { socket.send($0, to: endpoint) }
        sendFailed = sendFailed || dirty
        nextFrame = .now() + .nanoseconds(16_666_667)
        heartbeat = .now + .seconds(1)
    }

    private func send(_ zone: Zone, color: RGB) {
        zone.color = color
        if !packet.isEmpty {
            packet[zone.offset] = color.r
            packet[zone.offset + 1] = color.g
            packet[zone.offset + 2] = color.b
            dirty = true
            return
        }
        let message = zone.prefix + #"\#(color.r),"g":\#(color.g),"b":\#(color.b)}"#
        if socket.send(message, to: endpoint) {
            zone.repeatAt = .now + .seconds(1)
        } else {
            zone.repeatAt = nil
            sendFailed = true
        }
    }
}
