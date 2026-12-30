import Foundation

// Run against the local fixture only. It returns one page for an unchanged
// revision, then switches to a two-page layout with a new revision.
@main struct LayoutRefresh {
    static func main() async throws {
        let target = CommandLine.arguments[1]
        let (initial, _) = try await ESPClient.fetchLayout(target: target)
        let (same, _) = try await ESPClient.fetchLayout(target: target, current: initial)
        let (next, _) = try await ESPClient.fetchLayout(target: target, current: same)
        precondition(!initial.frameRGB && initial.revision == 1 && same.zoneIDs == [0, 1])
        precondition(next.frameRGB && next.revision == 2 && next.zoneIDs == [2, 3])
    }
}
