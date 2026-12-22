import CryptoKit
import Foundation
@testable import VettIDPushSnapshot

struct TestKey: SnapshotKeyProvider {
    var bytes: [UInt8] = Array(repeating: 7, count: 32)
    func key() throws -> SymmetricKey { SymmetricKey(data: bytes) }
}

/// A software stand-in for the Secure Enclave key (tests only).
final class SoftwareWrapper: SeedCopyWrapper, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?
    private(set) var deletes = 0
    /// The next deletes of the key fail (tests).
    var failDelete = false

    var hasKey: Bool { lock.withLock { key != nil } }

    func wrap(_ seed: [UInt8]) throws -> [UInt8] {
        let k = lock.withLock { () -> SymmetricKey in
            if let key { return key }
            let made = SymmetricKey(size: .bits256)
            key = made
            return made
        }
        return try SeedCopyBlob.seal(k, seed)
    }

    func unwrap(_ blob: [UInt8]) throws -> [UInt8] {
        guard let k = lock.withLock({ key }) else { throw PushSnapshotError.unreadable }
        return try SeedCopyBlob.open(k, blob)
    }

    func deleteKey() throws {
        if failDelete { throw PushSnapshotError.unavailable }
        lock.withLock {
            key = nil
            deletes += 1
        }
    }
}

func scratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("vettid-push-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct Fixture {
    let directory: URL
    let wrapper = SoftwareWrapper()
    let store: PushSnapshotStore

    init(key: TestKey = TestKey()) throws {
        directory = try scratchDirectory().appendingPathComponent(PushSnapshotStore.directoryName, isDirectory: true)
        store = PushSnapshotStore(directory: directory, keys: key, wrapper: wrapper, coordination: NoCoordination())
    }

    func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    func bytes(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
}

/// A new input at each use: the keeper zeroes the seed of an input once it is wrapped.
var sampleKeys: PushKeysInput {
    PushKeysInput(
        sessions: "c2Vzc2lvbnM=", relayURL: "https://relay.example", vaultRelayKey: "cmVsYXlwaw==",
        relaySeed: Array(repeating: 9, count: 32), previews: .names, unlockID: "unlock-1"
    )
}

func sampleOpen(
    unlock: String = "unlock-1", previews: PushPreviews = .names, expires: Date = Date().addingTimeInterval(3600)
) -> PushOpenInput {
    PushOpenInput(
        unlockID: unlock, expiresAt: expires,
        names: PushNames(
            connections: [PushConnectionName(id: "c1", first: "Sam", last: "Lee", display: "Sam Lee")],
            devices: [PushDeviceName(id: "d1", name: "iPad")]
        ),
        cover: PushCover(boot: "boot-1", at: 1000), previews: previews
    )
}
