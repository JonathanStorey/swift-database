public import SwiftDatabase

/// A server's cloud as `SyncScenarios` drives it: it makes each device's server, every one syncing with the same
/// cloud, and brings about the faults a real service has, such as a device going offline.
///
/// A harness is the server's own fake of its service, kept in memory, such as `TestServer.Cloud`, or the live service
/// itself. Each scenario makes a new harness, so it starts empty.
///
/// ```swift
/// extension MyCloud: SyncHarness {
///     func makeServer() throws -> MyServer { MyServer(cloud: self) }
///
///     static func supports(_ fault: SyncFault) -> Bool { fault == .offline(true) }
///
///     func apply(_ fault: SyncFault, to device: MyServer) async throws {
///         if case .offline(let isOffline) = fault { device.isOffline = isOffline }
///     }
/// }
/// ```
public protocol SyncHarness: Sendable {
    associatedtype Server: SyncableServer

    /// The server of a new device, which syncs with this cloud.
    func makeServer() throws -> Server

    /// Whether `apply(_:to:)` can bring about `fault`, or one like it with another value. A scenario needing a fault
    /// the harness cannot bring about is left out of `SyncScenarios.supported`.
    ///
    /// The default supports none.
    static func supports(_ fault: SyncFault) -> Bool

    /// Brings about `fault`: for `device` alone when the fault is a device's, such as going offline, or for the whole
    /// cloud when it is the service's, such as a purge. The server learns of it as it would from the service, such as
    /// on its next sync.
    ///
    /// The default throws, since it supports none.
    func apply(_ fault: SyncFault, to device: Server) async throws
}

extension SyncHarness {
    public static func supports(_ fault: SyncFault) -> Bool { false }

    public func apply(_ fault: SyncFault, to device: Server) async throws {
        throw SyncScenarioFailure(lines: ["\(Self.self) cannot bring about \(fault)"])
    }
}

/// Something that happens to a device or to the cloud between syncs, which a server must handle as the real service
/// reports it.
public enum SyncFault: Hashable, Sendable, CustomStringConvertible {
    /// The device loses its connection, or gets it back when `false`. Each sync while offline throws.
    case offline(Bool)
    /// The device signs in to `account`, or signs out when `nil`. Every device starts signed in to the same account,
    /// which a scenario that switches accounts first names `"First"`.
    case account(String?)
    /// The user deletes everything the app saved in the cloud, such as from the system's iCloud settings.
    case purge
    /// The cloud loses everything it encrypted, such as after the user reset their encryption keys, and asks every
    /// device to send it again.
    case encryptedDataReset
    /// The cloud refuses the next value a device saves, for a reason that retrying will not fix.
    case refuseNextSave
    /// The cloud sends every device every change again on its next fetch, as when a token expires.
    case redeliver

    public var description: String {
        switch self {
        case .offline(let isOffline): isOffline ? "going offline" : "coming back online"
        case .account(let account): account.map { "signing in to \($0)" } ?? "signing out"
        case .purge: "a purge"
        case .encryptedDataReset: "an encrypted data reset"
        case .refuseNextSave: "refusing a save"
        case .redeliver: "sending every change again"
        }
    }
}

/// What went wrong in a scenario: a line for each thing a device held that it should not have, or the error a step
/// threw.
public struct SyncScenarioFailure: Error, CustomStringConvertible {
    /// The scenario that failed, or `nil` when the harness threw outside one.
    public internal(set) var scenario: SyncScenario?
    /// One line for each problem, such as `B has no Note "1"`.
    public internal(set) var lines: [String]

    init(_ scenario: SyncScenario? = nil, lines: [String]) {
        self.scenario = scenario
        self.lines = lines
    }

    public var description: String {
        let head: String = scenario.map { "\($0) failed" } ?? "failed"
        return ([head + ":"] + lines.map { "  " + $0 }).joined(separator: "\n")
    }
}
