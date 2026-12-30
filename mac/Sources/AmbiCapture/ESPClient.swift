import Darwin
import Foundation

private struct LayoutPage: Decodable {
    let v: Int
    let type: String
    let requestId: UInt32
    let revision: UInt32
    let offset: Int
    let total: Int
    let zones: [ESPZone]
    let frameRGB: Bool?

    func matches(_ request: UInt32, offset: Int) -> Bool {
        v == 1 && type == "layout" && requestId == request && self.offset == offset
    }
}

private enum ESPError: LocalizedError {
    case address, layout, timeout, changed, socket(Int32)

    var errorDescription: String? {
        switch self {
        case .address: "Укажите IPv4-адрес ESP и порт, например 192.168.1.20:7778."
        case .layout: "ESP вернула некорректную раскладку."
        case .timeout: "ESP не ответила на запрос раскладки."
        case .changed: "Раскладка изменилась во время чтения. Получите зоны снова."
        case let .socket(code): "UDP: \(String(cString: strerror(code)))."
        }
    }
}

enum ESPClient {
    static func discover() async throws -> [String] {
        try await Task.detached(priority: .utility) {
            let socket = try UDPSocket()
            try socket.enableBroadcast()
            let addresses = broadcastAddresses()
            guard !addresses.isEmpty else { return [] }
            var found: Set<String> = []
            let decoder = JSONDecoder()
            for request in 1...2 {
                let id = UInt32(request)
                for address in addresses {
                    for port in 7778...7785 {
                        socket.send(layoutRequest(id, offset: 0), to: .init(ip: address, port: UInt16(port)))
                    }
                }
                let deadline = ContinuousClock.now + .milliseconds(400)
                while let packet = try socket.receive(until: deadline) {
                    if (7778...7785).contains(packet.peer.port),
                       let page = try? decoder.decode(LayoutPage.self, from: packet.data),
                       page.matches(id, offset: 0) {
                        found.insert(packet.peer.description)
                    }
                }
            }
            return found.sorted()
        }.value
    }

    static func fetchLayout(target: String, current: ESPLayout? = nil) async throws -> (ESPLayout, UDPEndpoint) {
        try await Task.detached(priority: .utility) {
            let endpoint = try UDPEndpoint(target)
            let socket = try UDPSocket()
            let deadline = ContinuousClock.now + .seconds(5)
            let decoder = JSONDecoder()
            var requestID = UInt32.random(in: 0...UInt32.max)
            for _ in 0..<3 {
                var zones: [ESPZone] = []
                var seen: Set<UInt16> = []
                var total = 0
                var revision: UInt32 = 0
                var binary = false
                repeat {
                    requestID &+= 1
                    let offset = zones.count
                    let request = layoutRequest(requestID, offset: offset)
                    var response: LayoutPage?
                    for _ in 0..<3 where response == nil && ContinuousClock.now < deadline {
                        socket.send(request, to: endpoint)
                        let attempt = min(deadline, ContinuousClock.now + .milliseconds(500))
                        while let packet = try socket.receive(until: attempt) {
                            guard packet.peer == endpoint,
                                  let page = try? decoder.decode(LayoutPage.self, from: packet.data),
                                  page.matches(requestID, offset: offset) else { continue }
                            response = page
                            break
                        }
                    }
                    guard let page = response else { throw ESPError.timeout }
                    if offset == 0 {
                        total = page.total
                        revision = page.revision
                        binary = page.frameRGB == true && (1...150).contains(total)
                        if let current, current.frameRGB == binary, current.revision == revision, current.zones.count == total {
                            return (current, endpoint)
                        }
                    } else if total != page.total || revision != page.revision {
                        break
                    }
                    guard (0...65_535).contains(total), page.zones.count <= 8,
                          offset + page.zones.count <= total,
                          offset == total || !page.zones.isEmpty,
                          page.zones.allSatisfy({ $0.valid && seen.insert($0.zone).inserted })
                    else { throw ESPError.layout }
                    zones.append(contentsOf: page.zones)
                    if zones.count == total { return (ESPLayout(revision: revision, zones: zones, frameRGB: binary), endpoint) }
                } while ContinuousClock.now < deadline
            }
            throw ESPError.changed
        }.value
    }

    private static func layoutRequest(_ id: UInt32, offset: Int) -> String {
        #"{"v":1,"type":"layout.get","requestId":\#(id),"offset":\#(offset)}"#
    }

    private static func broadcastAddresses() -> Set<UInt32> {
        var addresses = Set<UInt32>()
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return addresses }
        defer { freeifaddrs(first) }
        var entry = first
        let flags = UInt32(IFF_UP | IFF_BROADCAST)
        while let current = entry {
            let interface = current.pointee
            entry = interface.ifa_next
            guard interface.ifa_flags & flags == flags,
                  let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                  let mask = interface.ifa_netmask else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            addresses.insert(ip | ~bits)
        }
        return addresses
    }
}

struct UDPEndpoint: Equatable, Sendable {
    let ip: UInt32
    let port: UInt16

    init(ip: UInt32, port: UInt16) {
        self.ip = ip
        self.port = port
    }

    init(_ target: String) throws {
        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              let port = UInt16(parts[1]), port != 0 else { throw ESPError.address }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(String(parts[0]), nil, &hints, &results) == 0, let results
        else { throw ESPError.address }
        defer { freeaddrinfo(results) }
        let ip = results.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            $0.pointee.sin_addr.s_addr
        }
        self.init(ip: ip, port: port)
    }

    var description: String {
        let address = UInt32(bigEndian: ip)
        return "\(address >> 24).\((address >> 16) & 255).\((address >> 8) & 255).\(address & 255):\(port)"
    }
}

final class UDPSocket {
    private let fd: Int32
    private var buffer = [UInt8](repeating: 0, count: 1201)

    init() throws {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw ESPError.socket(errno) }
    }

    deinit { close(fd) }

    func enableBroadcast() throws {
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw ESPError.socket(errno) }
    }

    @discardableResult
    func send(_ message: String, to endpoint: UDPEndpoint) -> Bool {
        var message = message
        return message.withUTF8 { send($0, to: endpoint) }
    }

    func send(_ bytes: UnsafeBufferPointer<UInt8>, to endpoint: UDPEndpoint) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        address.sin_addr.s_addr = endpoint.ip
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, bytes.baseAddress, bytes.count, MSG_DONTWAIT, $0,
                       socklen_t(MemoryLayout<sockaddr_in>.size)) == bytes.count
            }
        }
    }

    func receive(until deadline: ContinuousClock.Instant) throws -> (data: Data, peer: UDPEndpoint)? {
        while ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&request, 1, Int32(max(1, milliseconds)))
            if ready == 0 { return nil }
            if ready < 0 {
                if errno == EINTR { continue }
                throw ESPError.socket(errno)
            }
            var address = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, bytes.baseAddress, bytes.count, MSG_DONTWAIT, $0, &size)
                    }
                }
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ESPError.socket(errno)
            }
            guard (1...1200).contains(count) else { continue }
            return (Data(buffer.prefix(count)),
                    UDPEndpoint(ip: address.sin_addr.s_addr, port: UInt16(bigEndian: address.sin_port)))
        }
        return nil
    }
}
