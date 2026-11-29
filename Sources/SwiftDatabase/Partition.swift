import Foundation
import Synchronization

extension Database {
    /// One partition's file and its connection.
    final class Partition: Sendable {
        let connection: Mutex<Connection>

        init(path: String) throws(Database.Error) {
            let connection = try Connection(path: path)
            try connection.configure()
            self.connection = Mutex(connection)
        }
    }

    /// The partition named `name`, or the default partition when `nil`, opening or creating its file.
    func partition(_ name: String?) throws(Error) -> Partition {
        guard let partition = try self.partition(name, creating: true) else { preconditionFailure("A partition was not created") }
        return partition
    }

    /// The partition named `name`, or the default partition when `nil`, or `nil` when it has no file yet.
    func partition(ifExists name: String?) throws(Error) -> Partition? {
        try partition(name, creating: false)
    }

    /// The names of every partition, open or on disk, with `nil` for the default partition first.
    func partitionNames() -> [String?] {
        var names = Set(partitions.withLock { Array($0.keys) })
        if let folder, let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            for file in files where file.hasSuffix(".sqlite") {
                let name = String(file.dropLast(".sqlite".count))
                if name == "_default" { names.insert(nil) } else if name.isPartitionName { names.insert(name) }
            }
        }
        return names.sorted { ($0 ?? "") < ($1 ?? "") }
    }

    private func partition(_ name: String?, creating: Bool) throws(Error) -> Partition? {
        try partitions.withLock { (partitions) throws(Error) -> Partition? in
            if let partition = partitions[name] { return partition }
            let path: String
            if let folder {
                path = folder.appending(component: "\(name ?? "_default").sqlite").path(percentEncoded: false)
                guard creating || FileManager.default.fileExists(atPath: path) else { return nil }
            } else {
                guard creating else { return nil }
                path = ":memory:"
            }
            let partition = try Partition(path: path)
            partitions[name] = partition
            return partition
        }
    }
}

extension String {
    /// Whether this can name a partition: 1 to 100 lowercase letters, digits, `-` or `_`, not starting with `_`.
    ///
    /// Each partition is a file, so names are limited to characters every file system keeps distinct.
    var isPartitionName: Bool {
        (1...100).contains(utf8.count) && first != "_" && utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
        }
    }
}
