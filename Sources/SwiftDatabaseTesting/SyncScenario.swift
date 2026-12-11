/// One thing that happens to an app's data as it syncs, which a server must carry to every device the same way.
///
/// `SyncScenarios.run(_:)` plays each one on two devices, A and B, each a database in memory whose server comes from a
/// `SyncHarness`, then checks what each device holds. Run every case from a server's tests, as Swift Testing runs a
/// test once for each argument:
///
/// ```swift
/// @Test(arguments: SyncScenarios<MyCloud>.supported)
/// func syncs(_ scenario: SyncScenario) async throws {
///     try await SyncScenarios(MyCloud(), types: [Note.self, Tag.self]).run(scenario)
/// }
/// ```
///
/// A case that needs a fault the harness cannot bring about, such as signing a device out, is left out of `supported`.
public enum SyncScenario: String, CaseIterable, Sendable, CustomStringConvertible {
    // MARK: Values

    /// A value inserted on A reaches B.
    case insert
    /// An edit on A reaches B.
    case edit
    /// A edits one property and B another of the same value, and each device ends with both edits.
    case editsToDifferentKeys
    /// Both devices edit one property, and both end with the later edit, whichever device syncs first.
    case laterEditWins
    /// A value deleted on A is deleted on B.
    case delete
    /// A deletes a value while B edits it, and both devices end the same, with the value or without it.
    case editAgainstDelete
    /// Deleting every value in a zone on A deletes them on B.
    case deleteZone
    /// An `@Asset` file reaches B with the same bytes, and so does a new file in its place.
    case asset
    /// Three hundred values inserted together all reach B.
    case bulk

    // MARK: References

    /// A reference added on A reaches B, from both sides.
    case addReference
    /// A reference removed on A is removed on B, and both values stay.
    case removeReference
    /// Deleting a folder on A deletes its notes on B, as the `.cascade` rule did on A.
    case deleteFollowsRule

    // MARK: Faults

    /// The server sends every change again, such as after its token expired, and nothing changes.
    case redelivery
    /// A sync on A fails while offline, and A's edits go up once it is back online.
    case offlineEdits
    /// A signs in to another account and holds only that account's values, then signs back in and holds the first's.
    case accountSwitch
    /// A signs out and holds nothing, keeps what it inserts while signed out, and sends it once signed in again.
    case signOut
    /// The user deletes the app's data from the server, and every device deletes it too, rather than sending it back.
    case purge
    /// The server loses the encrypted data, such as after the user reset their encryption keys, and the devices send
    /// it again.
    case encryptedDataReset
    /// The server refuses a value for good, A keeps it with its failure and stops sending it, and sends it once edited.
    case refusal

    // MARK: Your types

    /// Samples of each type, from their schemas, come back from the server's `encode` and `decode` as the app wrote
    /// them, as `Database.validate()` checks.
    case roundTrip
    /// The same samples saved on A reach B as the app wrote them, and neither device has anything left to send.
    case roundTripThroughSync

    /// The faults the harness must bring about to play this scenario, each as the scenario first applies it.
    public var faults: [SyncFault] {
        switch self {
        case .redelivery: [.redeliver]
        case .offlineEdits: [.offline(true)]
        case .accountSwitch: [.account("First")]
        case .signOut: [.account(nil)]
        case .purge: [.purge]
        case .encryptedDataReset: [.encryptedDataReset]
        case .refusal: [.refuseNextSave]
        default: []
        }
    }

    public var description: String { rawValue }
}
