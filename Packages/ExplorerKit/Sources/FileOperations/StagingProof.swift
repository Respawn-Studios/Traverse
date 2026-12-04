import CryptoKit
import Darwin
import Foundation

/// Fixed-size durable evidence of a completed, verified and synced unpublished copy.
/// The source of this proof is successful descriptor-copy receipts, never a remnant scan.
internal struct JournalStagingProof: Codable, Equatable, Sendable {
    let version: Int
    let payload: VerifiedTree
    let identityDigest: String
    let nodeCount: Int
    let stepCount: Int
    /// Version 2 only: one descriptor-bound APFS UUID for all copied nodes.
    let volumeUUID: Data?

    init(version: Int, payload: VerifiedTree, identityDigest: String, nodeCount: Int,
         stepCount: Int, volumeUUID: Data? = nil) {
        self.version = version; self.payload = payload; self.identityDigest = identityDigest
        self.nodeCount = nodeCount; self.stepCount = stepCount; self.volumeUUID = volumeUUID
    }

    func validate(area: JournalArea, stepCount currentSteps: Int) throws {
        func digest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard [1, 2].contains(version), (1...OperationLimits.maximumNodes).contains(nodeCount),
              (0...currentSteps).contains(stepCount), payload.identity.device == area.identity.device,
              digest(payload.digest), digest(identityDigest) else { throw FileOperationFailure.recoveryUncertain }
        if version == 1 {
            guard volumeUUID == nil else { throw FileOperationFailure.recoveryUncertain }
        } else {
            guard let volumeUUID, volumeUUID.count == 16,
                  volumeUUID.contains(where: { $0 != 0 }) else { throw FileOperationFailure.recoveryUncertain }
        }
    }

    func requireIdentities(in anchor: DirectoryAnchor, name: String, cancellation: OperationCancellation) throws {
        let nodes = try snapshotTree(parent: anchor.fd, name: name, cancellation: cancellation)
        let volume: PersistentVolumeBinding?
        if version == 2 {
            let observed = try PersistentVolumeBinding.qualified(in: anchor)
            guard let observed, observed.uuid == volumeUUID,
                  nodes.values.allSatisfy({ $0.snapshot.device == observed.device }) else {
                throw FileOperationFailure.sourceChanged
            }
            volume = observed
        } else { volume = nil }
        guard nodes.count == nodeCount, stagingIdentityDigest(nodes, persistentVolume: volume) == identityDigest else {
            throw FileOperationFailure.sourceChanged
        }
    }
}

/// Bounded, operation-local receipts; descriptor copying invokes this synchronously.
internal final class StagingCopyReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var nodes: [String: EntrySnapshot] = [:]

    func completed(_ relative: String, _ identity: EntrySnapshot) throws {
        try lock.withLock {
            guard nodes.count < OperationLimits.maximumNodes, nodes[relative] == nil else {
                throw FileOperationFailure.unsupported
            }
            nodes[relative] = identity
        }
    }

    /// The descriptor copier completed exactly one regular file before sync.
    func completedRegularRoot() throws -> EntrySnapshot {
        try lock.withLock {
            guard nodes.count == 1, let root = nodes[""], root.type == S_IFREG else {
                throw FileOperationFailure.sourceChanged
            }
            return root
        }
    }

    /// Only directory trees made up of checked directories and regular files
    /// can use the copier's full snapshots through sync.
    func completedDirectory() throws -> [String: EntrySnapshot]? {
        try lock.withLock {
            guard let root = nodes[""], root.isDirectory,
                  nodes.values.allSatisfy({ $0.device == root.device }) else { throw FileOperationFailure.sourceChanged }
            guard nodes.values.allSatisfy({ $0.isDirectory || $0.type == S_IFREG }) else { return nil }
            return nodes
        }
    }

    /// Accept the full, freshly verified after-sync observation of that same file.
    func proof(forSyncedRegularFile payload: VerifiedTree, stepCount: Int, persistentVolume: PersistentVolumeBinding?) throws -> JournalStagingProof {
        guard try completedRegularRoot() == payload.identity else { throw FileOperationFailure.sourceChanged }
        return try proof(identities: ["": payload.identity], payload: payload, stepCount: stepCount, persistentVolume: persistentVolume)
    }

    func proof(forSyncedDirectory payload: VerifiedTree, comparison: CopyComparison, stepCount: Int,
               persistentVolume: PersistentVolumeBinding) throws -> JournalStagingProof {
        let identities = comparison.nodes.mapValues(\.identity)
        guard let completed = try completedDirectory(), identities == completed,
              identities[""] == payload.identity else { throw FileOperationFailure.sourceChanged }
        return try proof(identities: identities, payload: payload, stepCount: stepCount, persistentVolume: persistentVolume)
    }

    func proof(parent: Int32, payload: VerifiedTree, stepCount: Int,
               persistentVolume: PersistentVolumeBinding? = nil,
               cancellation: OperationCancellation) throws -> JournalStagingProof {
        let observed = try snapshotTree(parent: parent, name: "payload", cancellation: cancellation)
        return try proof(identities: observed.mapValues(\.snapshot), payload: payload,
                         stepCount: stepCount, persistentVolume: persistentVolume)
    }

    /// Check the entire synced copy and its previously observed identities in
    /// one walk, using the descriptor-copy receipts as the proof of origin.
    func verifiedProof(parent: Int32, payload: VerifiedTree, comparison: CopyComparison,
                       stepCount: Int, persistentVolume: PersistentVolumeBinding?,
                       cancellation: OperationCancellation) throws -> JournalStagingProof {
        let identities = comparison.nodes.mapValues(\.identity)
        let budget = TraversalBudget()
        let checked = try verifiedTree(parent: parent, name: "payload", cancellation: cancellation,
                                       budget: budget, expectedIdentities: identities)
        guard budget.nodes == identities.count, payload.matches(checked) else { throw FileOperationFailure.sourceChanged }
        return try proof(identities: identities, payload: checked, stepCount: stepCount, persistentVolume: persistentVolume)
    }

    private func proof(identities: [String: EntrySnapshot], payload: VerifiedTree, stepCount: Int,
                       persistentVolume: PersistentVolumeBinding?) throws -> JournalStagingProof {
        let expected = lock.withLock { nodes }
        guard !expected.isEmpty, identities.count == expected.count,
              expected.allSatisfy({ relative, identity in
                  identities[relative].map { identity.sameObject(as: $0) } ?? false
              }) else { throw FileOperationFailure.sourceChanged }
        if let persistentVolume {
            try persistentVolume.validateRepresentation()
            guard payload.identity.device == persistentVolume.device,
                  identities.values.allSatisfy({ $0.device == persistentVolume.device }) else {
                throw FileOperationFailure.sourceChanged
            }
        }
        return JournalStagingProof(version: persistentVolume == nil ? 1 : 2, payload: payload,
            identityDigest: stagingIdentityDigest(identities, persistentVolume: persistentVolume),
            nodeCount: identities.count, stepCount: stepCount, volumeUUID: persistentVolume?.uuid)
    }
}

internal func stagingIdentityDigest(_ nodes: [String: TreeNode],
                                    persistentVolume: PersistentVolumeBinding? = nil) -> String {
    stagingIdentityDigest(nodes.mapValues(\.snapshot), persistentVolume: persistentVolume)
}

private func stagingIdentityDigest(_ identities: [String: EntrySnapshot],
                                   persistentVolume: PersistentVolumeBinding?) -> String {
    var digest = SHA256()
    if let persistentVolume {
        digest.update(data: Data("staging-identity-v2-apfs\n".utf8))
        digest.update(data: persistentVolume.uuid)
    }
    for relative in identities.keys.sorted() {
        let identity = identities[relative]!
        let name = Data(relative.utf8)
        digest.update(data: Data("\(name.count):".utf8)); digest.update(data: name)
        if persistentVolume != nil {
            digest.update(data: Data("|\(identity.inode):\(identity.type):\(identity.birthSeconds):\(identity.birthNanos);".utf8))
        } else {
            digest.update(data: Data("|\(identity.device):\(identity.inode):\(identity.type):\(identity.birthSeconds):\(identity.birthNanos);".utf8))
        }
    }
    return digest.finalize().lowercaseHex
}
