import Foundation
import Testing

@testable import AppifierCore

@Suite struct ScratchDirectoryTests {
    /// Libraries can open, and apps can start and clean up, at the same moment.
    @Test func cleaningUpNeverTouchesFoldersInUse() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "appifier-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let cleaners = (0..<2).map { _ in Task { while !Task.isCancelled { try? await ScratchDirectory.cleanUp(in: parent) } } }
        let problems = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    var problems: [String] = []
                    for _ in 0..<100 {
                        do {
                            let scratch = try await ScratchDirectory.make(in: parent)
                            let file = scratch.url.appending(path: "disk")
                            guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: Data()) else { problems.append("deleted at once"); continue }
                            try await Task.sleep(for: .microseconds(200))
                            if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { problems.append("deleted while in use") }
                            withExtendedLifetime(scratch) {}
                        } catch { problems.append("could not be made") }
                    }
                    return problems
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for cleaner in cleaners { cleaner.cancel() }
        #expect(problems.isEmpty, "\(Dictionary(grouping: problems) { $0 }.mapValues(\.count)) in 400 folders")
    }

    @Test func cleaningUpRemovesWhatACrashLeft() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "appifier-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let inUse = try await ScratchDirectory.make(in: parent), left = parent.appending(path: "left")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try Data().write(to: left.appending(path: "lock"))
        try await ScratchDirectory.cleanUp(in: parent)
        #expect(!FileManager.default.fileExists(atPath: left.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: inUse.url.path(percentEncoded: false)))
    }
}
