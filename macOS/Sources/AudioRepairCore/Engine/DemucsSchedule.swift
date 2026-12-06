import Foundation

struct DemucsSchedule {
    struct Window {
        let input: Range<Int64>
        let kept: Range<Int64>
    }

    static let rate = 44_100
    static let previewContext = 12
    static let batchSize: Int64 = 3
    // 75% of the 7.8-second HTDemucs segment. Start every wrapper window on that grid.
    static let overlap: Int64 = 257_985
    static let hop = 15 * overlap
    static let kept = hop + overlap
    static let context = 2 * overlap

    let frames: Int64

    var count: Int64 {
        frames <= Self.kept ? 1 : (frames - Self.kept + Self.hop - 1) / Self.hop + 1
    }

    subscript(index: Int64) -> Window {
        let start = index * Self.hop
        let end = min(start + Self.kept, frames)
        return Window(input: max(0, start - Self.context)..<min(end + Self.context, frames), kept: start..<end)
    }
}
