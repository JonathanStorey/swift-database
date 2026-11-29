public import Foundation
import Synchronization

extension Database {
    /// Where values are kept: a file in the database's folder, or memory.
    ///
    /// Each store is its own SQLite file, so stores never block or slow each other, and a query limited to one
    /// store reads only its file.
    public struct Storage: Sendable, Hashable, ExpressibleByStringLiteral {
        /// The store's name, such as a server zone's name, kept exactly as given.
        public let name: String
        /// Whether this is a built-in store, so a named store can never be mistaken for one.
        private let builtIn: Bool

        /// The store named `name`, kept exactly, so it can match a server's name for it, such as a zone name.
        ///
        /// The file name is the hex of the name's UTF-8 bytes, so any name is safe on every file system.
        ///
        /// - Precondition: `name` is 1 to 124 UTF-8 bytes, so its file name fits the usual 255-byte limit.
        public init(_ name: String) {
            precondition((1...124).contains(name.utf8.count), "A store name must be 1 to 124 UTF-8 bytes: \(name)")
            self.name = name
            builtIn = false
        }

        public init(stringLiteral name: String) {
            self.init(name)
        }

        private init(builtIn name: String) {
            self.name = name
            builtIn = true
        }

        /// The store used when none is named, kept in `_default.sqlite`.
        public static let `default` = Storage(builtIn: "_default")
        /// A store with no file, gone when the database is released. A sync engine never sees its changes.
        public static let inMemory = Storage(builtIn: "_memory")

        /// The file's name without its extension, or `nil` in memory.
        ///
        /// Hex never contains `_`, so a named store's file can never be `_default.sqlite`.
        var fileName: String? {
            guard builtIn else { return name.utf8.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() }
            return self == .default ? name : nil
        }

        /// The store kept in the file named `fileName`, or `nil` when no store has that file name.
        init?(fileName: String) {
            if fileName == Storage.default.name { self = .default; return }
            let digits = Array(fileName.utf8)
            guard !digits.isEmpty, digits.count.isMultiple(of: 2),
                  digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) })
            else { return nil }
            let bytes = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16) }
            guard let name = String(bytes: bytes, encoding: .utf8), (1...124).contains(name.utf8.count) else { return nil }
            self.init(name)
        }
    }

    /// The file that holds `storage`, or `nil` when it is kept in memory.
    public func url(for storage: Storage) -> URL? {
        guard let folder, let fileName = storage.fileName else { return nil }
        return folder.appending(component: "\(fileName).sqlite")
    }

    /// One store's connection.
    final class Store: Sendable {
        let connection: Mutex<Connection>

        init(path: String) throws(Database.Error) {
            let connection = try Connection(path: path)
            try connection.configure()
            self.connection = Mutex(connection)
        }
    }

    /// The store for `storage`, opening or creating its file.
    func store(_ storage: Storage) throws(Error) -> Store {
        guard let store = try self.store(storage, creating: true) else { preconditionFailure("A store was not created") }
        return store
    }

    /// The store for `storage`, or `nil` when it has no file yet.
    func store(ifExists storage: Storage) throws(Error) -> Store? {
        try store(storage, creating: false)
    }

    /// Every store, open or on disk, with the default store first.
    func storages() -> [Storage] {
        var storages = Set(stores.withLock { Array($0.keys) })
        if let folder, let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            for file in files where file.hasSuffix(".sqlite") {
                if let storage = Storage(fileName: String(file.dropLast(".sqlite".count))) { storages.insert(storage) }
            }
        }
        return storages.sorted { ($0 == .default ? "" : $0.name) < ($1 == .default ? "" : $1.name) }
    }

    private func store(_ storage: Storage, creating: Bool) throws(Error) -> Store? {
        try stores.withLock { (stores) throws(Error) -> Store? in
            if let store = stores[storage] { return store }
            let path: String
            if let url = url(for: storage) {
                path = url.path(percentEncoded: false)
                guard creating || FileManager.default.fileExists(atPath: path) else { return nil }
            } else {
                guard creating else { return nil }
                path = ":memory:"
            }
            let store = try Store(path: path)
            stores[storage] = store
            return store
        }
    }
}
