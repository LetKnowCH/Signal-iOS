// SPDX-License-Identifier: AGPL-3.0-only
// LetKnow Stage CDSI: versioned per-account, per-shard token checkpoint in protected Signal GRDB.

import Foundation

/// One durable KeyValueStore value ensures token, membership and interrupted-run marker
/// cannot be observed separately. The existing Signal database provides serialization.
final class LetKnowCdsiShardCheckpointStoreService: LetKnowCdsiShardCheckpointStoreProtocol, @unchecked Sendable {
    private static let store = KeyValueStore(collection: "LetKnowCdsiShardCheckpointV1")
    private static let key = "checkpoint"

    func load() async throws -> LetKnowCdsiShardCheckpointModel? {
        let bytes = SSKEnvironment.shared.databaseStorageRef.read { transaction in
            Self.store.getData(Self.key, transaction: transaction)
        }
        guard let bytes else { return nil }
        let checkpoint = try PropertyListDecoder().decode(LetKnowCdsiShardCheckpointModel.self, from: bytes)
        try checkpoint.validate()
        return checkpoint
    }

    func save(_ checkpoint: LetKnowCdsiShardCheckpointModel) async throws {
        try checkpoint.validate()
        let bytes = try PropertyListEncoder().encode(checkpoint)
        await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { transaction in
            Self.store.setData(bytes, key: Self.key, transaction: transaction)
        }
    }
}
