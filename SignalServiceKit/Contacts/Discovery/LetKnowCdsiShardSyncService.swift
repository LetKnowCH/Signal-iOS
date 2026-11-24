import Foundation

/// Serializable logical state. Production persistence MUST use the protected Signal database.
/// The `hasUnfinishedRun` marker is written before the first network request.
struct LetKnowCdsiShardCheckpointModel: Codable, Sendable, Equatable {

    struct ShardModel: Codable, Sendable, Equatable {
        let id: Int
        var e164s: [UInt64]
        var token: Data?
    }

    struct PreparedTokenModel: Codable, Sendable, Equatable {
        let shardID: Int
        let token: Data
    }

    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let accountScope: String
    var nextShardID: Int
    var shards: [ShardModel]
    var hasUnfinishedRun: Bool
    var unfinishedShardIDs: [Int]
    var preparedTokens: [PreparedTokenModel]

    init(accountScope: String) {
        schemaVersion = Self.currentSchemaVersion
        self.accountScope = accountScope
        nextShardID = 0
        shards = []
        hasUnfinishedRun = false
        unfinishedShardIDs = []
        preparedTokens = []
    }

    /// Build a versioned checkpoint from the LEGACY single-token state after the caller
    /// has verified that the legacy account and E.164 set belong to the current account.
    /// This function does not itself read or delete the legacy database keys.
    static func migrateLegacy(
        accountScope: String,
        token: Data?,
        previousE164s: Set<UInt64>
    ) throws -> Self {
        var checkpoint = Self(accountScope: accountScope)
        if !previousE164s.isEmpty {
            checkpoint.nextShardID = 1
            checkpoint.shards = [.init(id: 0, e164s: previousE164s.sorted(), token: token)]
        } else if token != nil {
            throw ErrorEnum.invalidShardState
        }
        try checkpoint.validate()
        return checkpoint
    }

    enum ErrorEnum: Error, Equatable {
        case unsupportedSchema
        case invalidAccountScope
        case invalidShardState
        case invalidToken
        case inconsistentUnfinishedRun
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else { throw ErrorEnum.unsupportedSchema }
        guard !accountScope.isEmpty else { throw ErrorEnum.invalidAccountScope }
        guard nextShardID >= 0 else { throw ErrorEnum.invalidShardState }

        var seenShardIDs = Set<Int>()
        var seenNumbers = Set<UInt64>()
        for shard in shards {
            guard shard.id >= 0, shard.id < nextShardID, seenShardIDs.insert(shard.id).inserted else {
                throw ErrorEnum.invalidShardState
            }
            guard !shard.e164s.isEmpty,
                  shard.e164s.count <= LetKnowCdsiShardPlannerEnum.maxE164sPerRequest,
                  shard.e164s == Array(Set(shard.e164s)).sorted(),
                  shard.e164s.allSatisfy({ (1...999_999_999_999_999).contains($0) })
            else {
                throw ErrorEnum.invalidShardState
            }
            guard seenNumbers.isDisjoint(with: shard.e164s) else {
                throw ErrorEnum.invalidShardState
            }
            seenNumbers.formUnion(shard.e164s)
            if let token = shard.token, token.count != 65 {
                throw ErrorEnum.invalidToken
            }
        }

        guard unfinishedShardIDs == Array(Set(unfinishedShardIDs)).sorted(),
              unfinishedShardIDs.allSatisfy({ $0 >= 0 && $0 < nextShardID })
        else {
            throw ErrorEnum.inconsistentUnfinishedRun
        }
        var preparedIDs = Set<Int>()
        for prepared in preparedTokens {
            guard unfinishedShardIDs.contains(prepared.shardID),
                  preparedIDs.insert(prepared.shardID).inserted,
                  prepared.token.count == 65
            else {
                throw ErrorEnum.inconsistentUnfinishedRun
            }
        }
        if !hasUnfinishedRun && (!unfinishedShardIDs.isEmpty || !preparedTokens.isEmpty) {
            throw ErrorEnum.inconsistentUnfinishedRun
        }
    }

    /// A crash or interrupted lookup invalidates every potentially touched token.
    /// Keep shard membership to avoid losing deterministic assignment of numbers.
    mutating func invalidateUnfinishedRun() {
        guard hasUnfinishedRun else { return }
        let touched = Set(unfinishedShardIDs)
        for index in shards.indices where touched.contains(shards[index].id) {
            shards[index].token = nil
        }
        hasUnfinishedRun = false
        unfinishedShardIDs = []
        preparedTokens = []
    }
}

/// Implement with existing Signal protected DB and a durable transaction.
/// No file, UserDefaults, or in-memory implementation is appropriate in production.
protocol LetKnowCdsiShardCheckpointStoreProtocol: Sendable {
    func load() async throws -> LetKnowCdsiShardCheckpointModel?
    func save(_ checkpoint: LetKnowCdsiShardCheckpointModel) async throws
}

/// Writes the prepared token DURABLY before the network implementation acknowledges it.
/// All updates are serialized; there can be only one CDSI lookup at a time.
private actor LetKnowCdsiPreparedTokenWriterService {

    private let store: any LetKnowCdsiShardCheckpointStoreProtocol
    private var checkpoint: LetKnowCdsiShardCheckpointModel
    private var writing = false

    init(store: any LetKnowCdsiShardCheckpointStoreProtocol, checkpoint: LetKnowCdsiShardCheckpointModel) {
        self.store = store
        self.checkpoint = checkpoint
    }

    enum ErrorEnum: Error {
        case unexpectedShard
        case duplicatePreparedToken
        case concurrentPreparation
        case invalidToken
    }

    func record(shardID: Int, token: Data) async throws {
        guard !writing else { throw ErrorEnum.concurrentPreparation }
        guard checkpoint.hasUnfinishedRun, checkpoint.unfinishedShardIDs.contains(shardID) else {
            throw ErrorEnum.unexpectedShard
        }
        guard token.count == 65 else { throw ErrorEnum.invalidToken }
        guard !checkpoint.preparedTokens.contains(where: { $0.shardID == shardID }) else {
            throw ErrorEnum.duplicatePreparedToken
        }

        writing = true
        defer { writing = false }
        checkpoint.preparedTokens.append(.init(shardID: shardID, token: token))
        try await store.save(checkpoint)
    }

    func snapshot() -> LetKnowCdsiShardCheckpointModel { checkpoint }
}

/// Executes the real Nitro lookup via a production-supplied lookup closure; does NOT emulate CDSI.
/// Callers supply a complete snapshot for contact intersection or an additive subset for outgoing lookup.
actor LetKnowCdsiShardSyncService {

    typealias RequestModel = LetKnowCdsiShardPlannerEnum.RequestModel

    struct ResultModel: Sendable, Equatable {
        let requestCount: Int
        let inputCount: Int
        let returnedCount: Int
        let recoveredIncompleteRun: Bool
    }

    enum ErrorEnum: Error, Equatable {
        case alreadySynchronizing
        case invalidAccountScope
        case missingPreparedToken
        case duplicateResponseNumber
        case unexpectedResponseNumber
    }

    private let store: any LetKnowCdsiShardCheckpointStoreProtocol
    private var isSynchronizing = false

    init(store: any LetKnowCdsiShardCheckpointStoreProtocol) {
        self.store = store
    }

    /// `performLookup` MUST durably save the authentic prepared token before ACK.
    /// This method commits the token checkpoint after all shard responses are validated.
    /// The existing Signal task queue subsequently merges the returned records.
    /// A crash before that merge is recovered by the next full contact intersection.
    func execute<Record: Sendable>(
        accountScope: String,
        currentE164s: Set<UInt64>,
        retainsUnrequestedNumbers: Bool,
        performLookup: @Sendable (
            _ request: RequestModel,
            _ token: Data?,
            _ onPreparedToken: @escaping @Sendable (Data) async throws -> Void
        ) async throws -> [Record],
        e164Of: @Sendable (Record) -> UInt64
    ) async throws -> (result: ResultModel, records: [Record]) {
        guard !isSynchronizing else { throw ErrorEnum.alreadySynchronizing }
        guard !accountScope.isEmpty else { throw ErrorEnum.invalidAccountScope }
        isSynchronizing = true
        defer { isSynchronizing = false }

        var checkpoint = try await store.load() ?? .init(accountScope: accountScope)
        try checkpoint.validate()
        if checkpoint.accountScope != accountScope {
            // Never reuse another account's CDSI tokens.
            checkpoint = .init(accountScope: accountScope)
            try await store.save(checkpoint)
        }
        let recovered = checkpoint.hasUnfinishedRun
        if recovered {
            checkpoint.invalidateUnfinishedRun()
            try checkpoint.validate()
            try await store.save(checkpoint)
        }

        let effectiveE164s = retainsUnrequestedNumbers
            ? currentE164s.union(checkpoint.shards.flatMap(\.e164s))
            : currentE164s
        let plan = try LetKnowCdsiShardPlannerEnum.plan(
            fullCurrentE164s: effectiveE164s,
            existingShards: checkpoint.shards.map { .init(id: $0.id, e164s: Set($0.e164s)) },
            nextShardID: checkpoint.nextShardID
        )
        let oldTokens = Dictionary(uniqueKeysWithValues: checkpoint.shards.map { ($0.id, $0.token) })

        // If a shard was invalidated, replay its entire current membership as a NEW request.
        // Never send previousE164s with an absent/invalid token.
        let requests: [RequestModel] = plan.requests.map { request in
            if let previous = oldTokens[request.shardID], previous != nil {
                return request
            }
            return RequestModel(
                shardID: request.shardID,
                previousE164s: [],
                newE164s: (request.previousE164s + request.newE164s).sorted(),
                discardE164s: []
            )
        }

        checkpoint.nextShardID = plan.nextAvailableShardID
        checkpoint.hasUnfinishedRun = true
        checkpoint.unfinishedShardIDs = requests.map(\.shardID).sorted()
        checkpoint.preparedTokens = []
        try checkpoint.validate()

        // Persist the intent BEFORE the first network request, so a crash cannot silently
        // leave a possibly-invalidated old token marked as reusable.
        try await store.save(checkpoint)
        let tokenWriter = LetKnowCdsiPreparedTokenWriterService(store: store, checkpoint: checkpoint)

        var allRecords: [Record] = []
        var received = Set<UInt64>()
        for request in requests {
            let current = Set(request.previousE164s + request.newE164s)
            let records = try await performLookup(request, oldTokens[request.shardID] ?? nil) { token in
                try await tokenWriter.record(shardID: request.shardID, token: token)
            }
            for record in records {
                let e164 = e164Of(record)
                guard current.contains(e164) else { throw ErrorEnum.unexpectedResponseNumber }
                guard received.insert(e164).inserted else { throw ErrorEnum.duplicateResponseNumber }
            }
            allRecords.append(contentsOf: records)
        }

        let prepared = await tokenWriter.snapshot()
        var tokens = [Int: Data]()
        for candidate in prepared.preparedTokens {
            tokens[candidate.shardID] = candidate.token
        }
        guard requests.allSatisfy({ tokens[$0.shardID] != nil }) else {
            throw ErrorEnum.missingPreparedToken
        }

        // Signal merges these results after this method returns. The caller must request
        // a complete snapshot on contact intersection to make post-token crash replay safe.

        let newShards: [LetKnowCdsiShardCheckpointModel.ShardModel] = requests.map { request in
            .init(
                id: request.shardID,
                e164s: (request.previousE164s + request.newE164s).sorted(),
                token: tokens[request.shardID]
            )
        }
        var finished = prepared
        finished.shards = newShards
        finished.hasUnfinishedRun = false
        finished.unfinishedShardIDs = []
        finished.preparedTokens = []
        try finished.validate()
        try await store.save(finished)

        let result = ResultModel(
            requestCount: requests.count,
            inputCount: effectiveE164s.count,
            returnedCount: allRecords.count,
            recoveredIncompleteRun: recovered
        )
        return (result, allRecords)
    }
}
