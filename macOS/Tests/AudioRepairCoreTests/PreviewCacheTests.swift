import Foundation
import Testing
@testable import AudioRepairCore

struct PreviewCacheTests {
    @Test func publishedEntriesSurviveRequestsAndEvictionKeepsCurrentInputs() throws {
        let parent = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "preview-cache-test-")
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appending(path: "cache")
        let scratch = try makeScratch(in: parent, prefix: "scratch-")
        let file = scratch.appending(path: "audio.pcm")
        try Data(repeating: 42, count: 1_024).write(to: file)

        let first = try #require(PreviewCache(root: root, scratch: scratch, limit: 2_600))
        let retained = try #require(first.write(["dry"], value: 1, files: [file])?.first)
        #expect(first.write(["earlier mix"], value: 2, files: [file]) != nil)
        #expect(first.write(["new mix"], value: 3, files: [file]) == nil)

        let second = try #require(PreviewCache(root: root, scratch: scratch, limit: 2_600))
        #expect(second.read(["dry"], as: Int.self)?.0 == 1)
        #expect(second.write(["new mix"], value: 3, files: [file]) != nil)
        #expect(second.read(["earlier mix"], as: Int.self) == nil)
        #expect(second.read(["dry"], as: Int.self)?.1 == [retained])
        try Data().write(to: retained, options: [.atomic])
        #expect(second.read(["dry"], as: Int.self) == nil)
    }
}
