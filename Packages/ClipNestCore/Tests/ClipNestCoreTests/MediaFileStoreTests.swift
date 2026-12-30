import Foundation
import Testing
@testable import ClipNestCore

@Suite("MediaFileStore orphan cleanup")
struct MediaFileStoreTests {
    @Test("Media remains readable across directory alias normalization and rejects symbolic links")
    func mediaPathAliases() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("clipnest-alias-\(UUID().uuidString)", isDirectory: true)
        let store = MediaFileStore(baseDirectory: root.appendingPathComponent("Media", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data([1, 2, 3])
        let name = try store.save(data: data, id: UUID(), fileExtension: "png")
        #expect(store.loadData(fileName: name) == data)
        let link = store.baseDirectory.appendingPathComponent("alias.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.fileURL(for: name))
        #expect(store.validatedURL(for: "alias.png") == nil)
        #expect(store.validatedURL(for: "../escape") == nil)
        #expect(store.validatedURL(for: "text\0.png") == nil)
    }

    private func makeStore() -> MediaFileStore {
        MediaFileStore(
            baseDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("clipnest-media-\(UUID().uuidString)", isDirectory: true)
        )
    }

    @Test("A file saved moments ago survives until its item is attached")
    func keepsRecentUnreferencedFiles() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.baseDirectory) }
        let name = try store.save(data: Data("pending".utf8), id: UUID(), fileExtension: "jpg")

        store.pruneOrphans(keeping: [])
        #expect(store.exists(fileName: name))
    }

    @Test("Old orphans are removed while referenced files stay")
    func removesOnlyOldOrphans() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.baseDirectory) }
        let orphan = try store.save(data: Data("orphan".utf8), id: UUID(), fileExtension: "jpg")
        let referenced = try store.save(data: Data("kept".utf8), id: UUID(), fileExtension: "mp4")

        store.pruneOrphans(
            keeping: [referenced],
            now: Date().addingTimeInterval(MediaFileStore.orphanGracePeriod + 60)
        )
        #expect(!store.exists(fileName: orphan))
        #expect(store.exists(fileName: referenced))
    }
}
