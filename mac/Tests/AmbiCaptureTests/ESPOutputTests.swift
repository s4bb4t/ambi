import Darwin
import Foundation
#if canImport(XCTest)
import XCTest
@testable import AmbiCapture

final class ESPOutputTests: XCTestCase {
    func testRefreshAndBlackout() async throws {
        try await checkOutput()
    }
}
#else
@main struct ESPOutputTests {
    static func main() async throws { try await checkOutput() }
}
#endif

private func checkOutput() async throws {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    precondition(fd >= 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    address.sin_len = UInt8(size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            precondition(bind(fd, $0, size) == 0)
            precondition(getsockname(fd, $0, &size) == 0)
        }
    }
    let receiver = UDPEndpoint(ip: address.sin_addr.s_addr, port: UInt16(bigEndian: address.sin_port))
    let output = try ESPOutput(endpoint: receiver, revision: 42, zones: [9, 15])
    let generation = UUID()
    output.applyLayout(generations: [1: generation], inactive: [])
    let red = ZoneReading(color: RGB(r: 255, g: 0, b: 0), entropy: 0)
    try await Task.sleep(for: .milliseconds(650))
    for _ in 0..<4 { output.submit([ZoneColor(zone: 9, reading: red)], display: 1, generation: generation) }
    var buffer = [UInt8](repeating: 0, count: 1200)
    func expectRed() throws {
        let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        precondition(n > 0)
        let message = try JSONSerialization.jsonObject(with: Data(buffer.prefix(n))) as! [String: Any]
        precondition(message["r"] as? Int == 255 && message["zone"] as? Int == 9)
        precondition(recv(fd, &buffer, buffer.count, MSG_DONTWAIT) < 0, "unexpected duplicate")
    }
    try await Task.sleep(for: .milliseconds(600))
    try expectRed() // no extra copy at the first one-second timer tick
    try await Task.sleep(for: .milliseconds(850))
    try expectRed() // repeat a static zone
    await output.stop() // zone 15 never saw a frame
    var counts: [Int: Int] = [:]
    while true {
        let length = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        if length < 0 { break }
        let message = try JSONSerialization.jsonObject(with: Data(buffer.prefix(length))) as! [String: Any]
        precondition(message["type"] as? String == "zone.color")
        precondition(message["revision"] as? Int == 42)
        for channel in ["r", "g", "b"] { precondition(message[channel] as? Int == 0) }
        counts[message["zone"] as! Int, default: 0] += 1
    }
    for zone in [9, 15] { precondition(counts[zone, default: 0] > 1) }

    let binary = try ESPOutput(endpoint: receiver, revision: 258, zones: [15, 9], frameRGB: true)
    binary.applyLayout(generations: [1: generation], inactive: [])
    let blue = ZoneReading(color: RGB(r: 0, g: 0, b: 200), entropy: 0)
    let warm = ZoneReading(color: RGB(r: 240, g: 0, b: 0), entropy: 0)
    binary.submit([ZoneColor(zone: 9, reading: blue), ZoneColor(zone: 15, reading: warm)],
                  display: 1, generation: generation)
    func expectPacket(_ rgb: [UInt8]) {
        let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        precondition(n == 14 && Array(buffer.prefix(n)) == Array("AMB2".utf8) + [0,0,1,2] + rgb)
    }
    try await Task.sleep(for: .milliseconds(100))
    expectPacket([240,0,0,0,0,200])
    binary.submit([ZoneColor(zone: 9, reading: red)], display: 1, generation: UUID())
    binary.submit([ZoneColor(zone: 15, reading: red)], display: 1, generation: generation)
    try await Task.sleep(for: .milliseconds(100))
    expectPacket([255,0,0,0,0,200])
    precondition(recv(fd, &buffer, buffer.count, MSG_DONTWAIT) < 0)
    try await Task.sleep(for: .milliseconds(1250))
    expectPacket([255,0,0,0,0,200])
    await binary.stop()
    for _ in 0..<3 { expectPacket([0,0,0,0,0,0]) }
}
