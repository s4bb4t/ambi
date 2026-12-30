import Foundation

enum MonitorEdge: String, CaseIterable, Codable {
    case top, right, bottom, left

    var title: String {
        switch self {
        case .top: "Верх"
        case .right: "Право"
        case .bottom: "Низ"
        case .left: "Лево"
        }
    }

    var horizontal: Bool { self == .top || self == .bottom }
    var defaultReversed: Bool { self == .bottom || self == .left }

    func direction(reversed: Bool) -> String {
        if horizontal { return reversed ? "Справа налево ←" : "Слева направо →" }
        return reversed ? "Снизу вверх ↑" : "Сверху вниз ↓"
    }

    func rect(for settings: EdgeSettings, from start: CGFloat = 0, to end: CGFloat = 1) -> CGRect {
        let span = settings.span
        let length = CGFloat(span.upperBound - span.lowerBound) / 100
        let origin = CGFloat(span.lowerBound) / 100
        let from = origin + start * length
        let to = origin + end * length
        let inset = CGFloat(min(50, max(1, settings.depth))) / 100
        switch self {
        case .top: return CGRect(x: from, y: 0, width: to - from, height: inset)
        case .right: return CGRect(x: 1 - inset, y: from, width: inset, height: to - from)
        case .bottom: return CGRect(x: from, y: 1 - inset, width: to - from, height: inset)
        case .left: return CGRect(x: 0, y: from, width: inset, height: to - from)
        }
    }
}

struct EdgeID: Hashable, Codable {
    let monitor: String
    let edge: MonitorEdge
}

struct EdgeSettings: Codable, Equatable {
    var enabled = true
    var reversed: Bool
    var depth = 8
    var startInset: Int?
    var endInset: Int?
    var zoneCount: Int?

    var span: ClosedRange<Int> {
        let start = min(99, max(0, startInset ?? 0))
        let end = 100 - min(99 - start, max(0, endInset ?? 0))
        return start...end
    }
}

struct StripSettings: Codable, Equatable {
    // One-based positions in the board's ordered layout. Nil end follows its length.
    var color: ColorSettings?
    var first = 1
    var last: Int?
    var order: [EdgeID] = []
    var edges: [EdgeID: EdgeSettings] = [:]

    subscript(id: EdgeID) -> EdgeSettings {
        get { edges[id] ?? EdgeSettings(reversed: id.edge.defaultReversed) }
        set { edges[id] = newValue }
    }

    func ordered(_ connected: [EdgeID]) -> [EdgeID] {
        let available = Set(connected)
        var seen = Set<EdgeID>()
        return (order + connected).filter { available.contains($0) && seen.insert($0).inserted }
    }

    func enabledOrder(_ connected: [EdgeID]) -> [EdgeID] {
        ordered(connected).filter { self[$0].enabled }
    }

    mutating func moveEnabledEdge(_ id: EdgeID, to position: Int, connected: [EdgeID]) {
        let visible = ordered(connected)
        var active = enabledOrder(connected)
        guard let index = active.firstIndex(of: id), active.indices.contains(position),
              index != position else { return }
        active.remove(at: index)
        active.insert(id, at: position)
        var moved = active.makeIterator()
        let visibleSet = Set(visible)
        let offline = order.filter { !visibleSet.contains($0) }
        order = visible.map { self[$0].enabled ? (moved.next() ?? $0) : $0 } + offline
    }

    func allocations(zones: [UInt16], connected: [EdgeID]) -> [EdgeAllocation] {
        let active = enabledOrder(connected)
        guard !active.isEmpty, !zones.isEmpty else { return [] }
        let start = min(zones.count, max(1, first))
        let end = min(zones.count, max(1, last ?? zones.count))
        let positions = Array(stride(from: start, through: end, by: start <= end ? 1 : -1))
        var counts: [EdgeID: Int] = [:]
        var automatic: [EdgeID] = []
        var remaining = positions.count
        for id in active {
            if let requested = self[id].zoneCount {
                let count = min(remaining, max(1, requested))
                counts[id] = count
                remaining -= count
            } else {
                automatic.append(id)
            }
        }
        if !automatic.isEmpty {
            let (size, remainder) = remaining.quotientAndRemainder(dividingBy: automatic.count)
            for (index, id) in automatic.enumerated() {
                counts[id] = size + (index < remainder ? 1 : 0)
            }
        }

        var offset = 0
        return active.compactMap { id in
            guard let count = counts[id], count > 0 else { return nil }
            let settings = self[id]
            let range = positions[offset..<(offset + count)]
            offset += count
            let areas = range.enumerated().map { index, position in
                let cell = settings.reversed ? count - 1 - index : index
                let rect = id.edge.rect(for: settings, from: CGFloat(cell) / CGFloat(count),
                                        to: CGFloat(cell + 1) / CGFloat(count))
                return CaptureArea(id: zones[position - 1], rect: rect)
            }
            return EdgeAllocation(id: id, first: positions[offset - count],
                                  last: positions[offset - 1], areas: areas)
        }
    }
}

struct EdgeAllocation: Equatable, Sendable {
    let id: EdgeID
    let first: Int
    let last: Int
    let areas: [CaptureArea]

    func position(at index: Int) -> Int { first + (first <= last ? index : -index) }
}

struct CaptureArea: Equatable, Sendable {
    let id: UInt16
    let rect: CGRect
}
