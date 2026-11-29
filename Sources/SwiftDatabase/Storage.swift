import Foundation
import Synchronization

extension Database {
    /// Where values are kept: a file in `Database.rootURL` named for the store, or memory.
    ///
    /// Each store is its own SQLite file, so stores never block or slow each other, and a query limited to one
    /// store reads only its file.
    public struct Storage: Sendable, Hashable, ExpressibleByStringLiteral {
        /// The store's file name without its extension, such as `"work"`.
        public let name: String

        /// The store kept in the file `<name>.sqlite`.
        ///
        /// - Precondition: `name` is 1 to 100 lowercase letters, digits, `-` or `_`, not starting with `_`.
        public init(_ name: String) {
            precondition(name.isStorageName, "Invalid store name: \(name)")
            self.name = name
        }

        public init(stringLiteral name: String) {
            self.init(name)
        }

        /// A built-in store, whose name starts with `_` so it never matches an app's store.
        private init(reserved name: String) {
            self.name = name
        }

        /// The store used when none is named, kept in `_default.sqlite`.
        public static let `default` = Storage(reserved: "_default")
        /// A store with no file, gone when the database is released. A sync engine never sees its changes.
        public static let inMemory = Storage(reserved: "_memory")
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
                let name = String(file.dropLast(".sqlite".count))
                if name == Storage.default.name { storages.insert(.default) } else if name.isStorageName { storages.insert(Storage(name)) }
            }
        }
        return storages.sorted { ($0 == .default ? "" : $0.name) < ($1 == .default ? "" : $1.name) }
    }

    private func store(_ storage: Storage, creating: Bool) throws(Error) -> Store? {
        try stores.withLock { (stores) throws(Error) -> Store? in
            if let store = stores[storage] { return store }
            let path: String
            if let folder, storage != .inMemory {
                path = folder.appending(component: "\(storage.name).sqlite").path(percentEncoded: false)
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

extension String {
    /// Whether this can name a store: 1 to 100 lowercase letters, digits, `-` or `_`, not starting with `_`.
    ///
    /// Each store is a file, so names are limited to characters every file system keeps distinct.
    var isStorageName: Bool {
        (1...100).contains(utf8.count) && first != "_" && utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
        }
    }
}
