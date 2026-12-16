import Foundation
@testable import SwiftDatabase
import Testing
import Versioning

private struct Photo: Codable, Equatable, Identifiable {
    var id: String
    @Asset var image: Data? = nil
    @Asset var thumbnail: Data? = nil
}

private struct Inner: Codable {
    @Asset var image: Data? = nil
}

/// An asset inside a nested object, which no server can send as a file.
private struct Album: Codable, Identifiable {
    var id: String
    var cover: Inner
}

/// An asset inside an array, which no server can send as a file.
private struct Gallery: Codable, Identifiable {
    var id: String
    var images: [Asset<Data>]
}

/// The database's asset folder, its files and the stored value of each row, read without the API under test.
@Suite struct AssetStorageTests {
    let file = URL.temporaryDirectory.appending(components: UUID().uuidString, "Photos.sqlite")
    let bytes = Data("hello".utf8)
    let other = Data("other".utf8)

    func open() throws -> TaggedDatabase {
        try TaggedDatabase(for: [Photo.self], file: file)
    }

    var folder: URL { file.deletingLastPathComponent().appending(path: "Photos.sqlite.assets") }

    /// The asset files in the folder, by name.
    func files() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return Set(names.filter { !$0.hasPrefix(".") })
    }

    /// A file outside the database holding `data`.
    func outside(_ data: Data) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try data.write(to: url)
        return url
    }

    // MARK: Saving and reading

    @Test func aSaveStoresTheFileNameAndCopiesTheFileIn() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let name = bytes.assetName
        #expect(name.isAssetName)
        #expect(try database.row("1").value?["image"] == .string(name), "The value holds only the file's name.")
        #expect(try database.row("1").value?["thumbnail"] == nil)
        #expect(files() == [name])
        #expect(try Data(contentsOf: folder.appending(path: name)) == bytes)
    }

    @Test func aFetchResolvesTheNameToTheFile() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let photo = try #require(try database.fetch(Photo.self, id: "1"))
        #expect(photo.$image?.lastPathComponent == bytes.assetName)
        #expect(photo.$image?.resolvingSymlinksInPath().path(percentEncoded: false)
            == folder.appending(path: bytes.assetName).resolvingSymlinksInPath().path(percentEncoded: false))
        #expect(photo.image == bytes)
        #expect(photo.thumbnail == nil)
    }

    @Test func theNameIsTheChecksumAsAUUID() {
        #expect(Data("abc".utf8).assetName == "BA7816BF-8F01-CFEA-4141-40DE5DAE2223.asset")
        #expect(!"photo.jpg".isAssetName)
        #expect(!"BA7816BF-8F01-CFEA-4141-40DE5DAE2223".isAssetName)
    }

    @Test func settingDataNamesTheTemporaryFileTheSameWay() throws {
        let photo = Photo(id: "1", image: bytes)
        #expect(photo.$image?.lastPathComponent == bytes.assetName)
        #expect(Photo(id: "2", image: bytes).$image == photo.$image, "The same bytes share one temporary file.")
    }

    @Test func theSameBytesShareOneFile() throws {
        let database = try open()
        try database.transaction { $0.insert([Photo(id: "1", image: bytes, thumbnail: bytes), Photo(id: "2", image: bytes)]) }
        var third = Photo(id: "3")
        third.$image = try outside(bytes)
        try database.transaction { $0.insert(third) }
        #expect(files() == [bytes.assetName])
    }

    @Test func savingAFetchedValueAgainKeepsItsFile() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let photo = try #require(try database.fetch(Photo.self, id: "1"))
        try database.transaction { $0.insert(photo) }
        #expect(try database.row("1").value?["image"] == .string(bytes.assetName))
        #expect(files() == [bytes.assetName])
    }

    @Test func yourFileIsCopiedAndLeftInPlace() throws {
        let database = try open()
        let mine = try outside(bytes)
        var photo = Photo(id: "1")
        photo.$image = mine
        try database.transaction { $0.insert(photo) }
        #expect(FileManager.default.fileExists(atPath: mine.path(percentEncoded: false)))
        #expect(try database.row("1").value?["image"] == .string(bytes.assetName))
    }

    @Test func aMissingFileIsKeptAsGiven() throws {
        let database = try open()
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
        var photo = Photo(id: "1")
        photo.$image = missing
        try database.transaction { $0.insert(photo) }
        #expect(try database.row("1").value?["image"] == .string(missing.absoluteString))
        #expect(files().isEmpty)
    }

    @Test func anAssetBelowTheTopLevelThrowsAtOpen() {
        #expect(throws: DatabaseError.self) { try TaggedDatabase(for: [Album.self], file: nil) }
        #expect(throws: DatabaseError.self) { try TaggedDatabase(for: [Gallery.self], file: nil) }
        #expect(throws: Never.self) { try TaggedDatabase(for: [Photo.self, Note.self], file: nil) }
    }

    // MARK: Servers

    @Test func rowsForTheServerCarryFileURLs() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let row = try #require(try database.pending().first)
        let json = try #require(row.json.flatMap(JSONRepresentation.init(data:)))
        guard case .string(let text)? = json["image"], let url = URL(string: text) else {
            Issue.record("No URL for the image")
            return
        }
        #expect(url.isFileURL)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func aServerValueIsAdopted() throws {
        let database = try open()
        let url = try outside(other)
        let text = #"{"id":"1","image":"\#(url.absoluteString)"}"#
        try database.save(server: [serverRow("1", type: "Photo", json: Data(text.utf8), tag: "01")])
        #expect(try database.row("1").value?["image"] == .string(other.assetName))
        #expect(try database.fetch(Photo.self, id: "1")?.image == other)
    }

    @Test func theSameBytesComingBackFromTheServerAreAnEcho() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        #expect(try database.row("1").base != nil)
        // The server hands back its own copy of the file, at another path.
        let copy = try outside(bytes)
        let text = #"{"id":"1","image":"\#(copy.absoluteString)"}"#
        _ = try database.apply([.rebase(serverRow("1", type: "Photo", json: Data(text.utf8), tag: "01"))])
        #expect(try database.row("1").base == nil, "Same bytes, same name, so the value is in sync.")
        #expect(files() == [bytes.assetName])
    }

    // MARK: Removing unused files

    @Test func replacingAFileDeletesTheOldOneAtOnce() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        try database.transaction { $0.insert(Photo(id: "1", image: other)) }
        #expect(files() == [other.assetName])
    }

    @Test func deletingAValueDeletesItsFileAtOnce() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        try database.transaction { $0.delete(Photo.self, id: "1") }
        #expect(files().isEmpty)
    }

    @Test func aFileAnotherValueNamesStays() throws {
        let database = try open()
        try database.transaction {
            $0.insert(Photo(id: "1", image: bytes))
            $0.insert(Photo(id: "2", image: bytes))
        }
        try database.transaction { $0.delete(Photo.self, id: "1") }
        #expect(files() == [bytes.assetName])
    }

    @Test func editingApartFromAFileKeepsIt() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        try database.transaction { $0.insert(Photo(id: "1", image: bytes, thumbnail: other)) }
        #expect(files() == [bytes.assetName, other.assetName])
    }

    @MainActor @Test func aContextSavingADeletionDeletesTheFile() throws {
        let database = try open()
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let context = TaggedDatabase.Context(database)
        try context.delete(Photo.self, id: "1")
        try context.save()
        #expect(files().isEmpty)
    }

    @Test func reopeningRemovesFilesLeftBehind() throws {
        do {
            let database = try open()
            try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        }
        // A crash between copying a file in and saving the value naming it, and a copy cut short.
        try other.write(to: folder.appending(path: other.assetName))
        try other.write(to: folder.appending(path: "." + UUID().uuidString))
        _ = try open()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        #expect(names == [bytes.assetName])
    }

    @Test func aFileDeletedBeforeTheLockIsCopiedAgain() throws {
        let database = try open()
        let url = try outside(bytes)
        let adopted = database.adoptedAssets(in: [("Photo", Data(#"{"id":"1","image":"\#(url.absoluteString)"}"#.utf8))])
        #expect(adopted == [url.absoluteString: bytes.assetName])
        // Another database's sweep, as it opens, deletes the file before this save takes the lock.
        try FileManager.default.removeItem(at: folder.appending(path: bytes.assetName))
        let json = try #require(JSONRepresentation(data: Data(#"{"id":"1","image":"\#(url.absoluteString)"}"#.utf8)))
        let value = database.adoptingAssets(in: json, type: "Photo", adopted: adopted)
        #expect(value["image"] == .string(bytes.assetName))
        #expect(files() == [bytes.assetName])
    }

    @Test func onlyATopLevelAssetPropertyIsResolved() throws {
        let database = try open()
        let name = bytes.assetName
        let text = #"{"id":"\"image\":\"\#(name)","image":"\#(name)","nested":{"image":"\#(name)"},"thumbnail":null}"#
        let resolved = try #require(JSONRepresentation(data: database.resolvingAssets(in: Data(text.utf8), type: "Photo")))
        let tree = database.resolvingAssets(in: try #require(JSONRepresentation(data: Data(text.utf8))), type: "Photo")
        #expect(resolved == tree, "The same as resolving a tree.")
        #expect(resolved["image"] == .string(folder.appending(path: name).absoluteString))
        #expect(resolved["nested"]?["image"] == .string(name))
        #expect(resolved["id"] == .string(#""image":"\#(name)"#))
    }

    @Test func theSweepWaitsForAnotherConnectionsSave() throws {
        do {
            let database = try open()
            try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        }
        // Another process, such as an app extension, copies a file in and has yet to commit the value naming it.
        let writer = try Connection(path: file.path(percentEncoded: false))
        try writer.execute("BEGIN IMMEDIATE")
        try other.write(to: folder.appending(path: other.assetName))
        try writer.execute(#"UPDATE "values" SET value = replace(value, ?, ?)"#, [bytes.assetName, other.assetName])
        let opened = DispatchSemaphore(value: 0)
        let file = file
        Thread.detachNewThread {
            _ = try? TaggedDatabase(for: [Photo.self], file: file)
            opened.signal()
        }
        Thread.sleep(forTimeInterval: 0.3)
        try writer.execute("COMMIT")
        opened.wait()
        #expect(files() == [other.assetName], "The sweep read what the other save committed.")
    }

    @Test func aSyncedFileStaysWhileARevertNamesIt() throws {
        do {
            let database = try open()
            try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
            let sent = try #require(try database.pending().first)
            _ = try database.apply([.rebase(sent)])
            try database.transaction { $0.insert(Photo(id: "1", image: other)) }
            #expect(try database.row("1").base?.contains(bytes.assetName) == true)
        }
        _ = try open()
        #expect(files() == [bytes.assetName, other.assetName], "The base keeps its file for a 3-way merge.")
    }

    @Test func aServerDeletingEverythingRemovesTheFiles() throws {
        let database = try open()
        let session = TaggedDatabase.Session(database: database)
        try database.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        try session.transaction { $0.rebaseAll() }
        #expect(files() == [bytes.assetName], "Values kept still name their files.")
        try session.transaction { $0.deleteAll() }
        #expect(files().isEmpty)
    }

    @Test func anInMemoryDatabaseRemovesItsFolder() throws {
        var database: TaggedDatabase? = try TaggedDatabase(for: [Photo.self], file: nil)
        try database?.transaction { $0.insert(Photo(id: "1", image: bytes)) }
        let folder = try #require(database?.assets)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: bytes.assetName).path(percentEncoded: false)))
        database = nil
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }
}
