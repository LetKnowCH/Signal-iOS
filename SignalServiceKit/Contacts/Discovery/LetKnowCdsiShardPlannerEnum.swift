import Foundation

/// Pure, deterministic CDSI shard planning. No tokens, persistence, network I/O or recipient merge.
/// IMPORTANT: `fullCurrentE164s` must contain the complete address-book snapshot, not a delta-only list.
/// Existing shards must map one-to-one to separately persisted server-issued CDSI tokens.
enum LetKnowCdsiShardPlannerEnum {

    static let maxE164sPerRequest = 5_000

    struct ExistingShardModel: Sendable, Equatable {
        let id: Int
        let e164s: Set<UInt64>
    }

    struct RequestModel: Sendable, Equatable {
        let shardID: Int
        let previousE164s: [UInt64]
        let newE164s: [UInt64]
        let discardE164s: [UInt64]

        var requestedCount: Int { previousE164s.count + newE164s.count }
        var previousAndDiscardCount: Int { previousE164s.count + discardE164s.count }
        var conservativeCount: Int { requestedCount + discardE164s.count }
    }

    struct PlanModel: Sendable, Equatable {
        let requests: [RequestModel]
        let shardIDsToDiscard: [Int]
        let nextAvailableShardID: Int
    }

    enum ErrorEnum: Error, Equatable {
        case invalidNextShardID
        case invalidShardID
        case duplicateShardID
        case emptyExistingShard
        case overlappingShardNumbers
        case shardExceedsLimit
        case invalidPhoneNumber
        case shardIDOverflow
        case invalidPlan
    }

    static func plan(
        fullCurrentE164s: Set<UInt64>,
        existingShards: [ExistingShardModel],
        nextShardID: Int
    ) throws -> PlanModel {
        guard nextShardID >= 0 else { throw ErrorEnum.invalidNextShardID }
        let validE164Range: ClosedRange<UInt64> = 1...999_999_999_999_999
        guard fullCurrentE164s.allSatisfy(validE164Range.contains) else {
            throw ErrorEnum.invalidPhoneNumber
        }

        let sortedShards = existingShards.sorted { $0.id < $1.id }
        var seenIDs = Set<Int>()
        var previouslyAssigned = Set<UInt64>()
        for shard in sortedShards {
            guard shard.id >= 0, shard.id < nextShardID else {
                throw ErrorEnum.invalidShardID
            }
            guard seenIDs.insert(shard.id).inserted else {
                throw ErrorEnum.duplicateShardID
            }
            guard !shard.e164s.isEmpty else {
                throw ErrorEnum.emptyExistingShard
            }
            guard shard.e164s.count <= maxE164sPerRequest else {
                throw ErrorEnum.shardExceedsLimit
            }
            guard shard.e164s.allSatisfy(validE164Range.contains) else {
                throw ErrorEnum.invalidPhoneNumber
            }
            guard previouslyAssigned.isDisjoint(with: shard.e164s) else {
                throw ErrorEnum.overlappingShardNumbers
            }
            previouslyAssigned.formUnion(shard.e164s)
        }

        let pending = fullCurrentE164s.subtracting(previouslyAssigned).sorted()
        var pendingIndex = 0
        var requests: [RequestModel] = []
        var shardIDsToDiscard: [Int] = []

        for shard in sortedShards {
            let previous = shard.e164s.intersection(fullCurrentE164s).sorted()
            let discard = shard.e164s.subtracting(fullCurrentE164s).sorted()

            // Reserve space for the complete pre-existing shard, including all discards.
            // This avoids relying on undocumented server counting rules.
            let available = maxE164sPerRequest - shard.e164s.count
            let count = min(available, pending.count - pendingIndex)
            let nextIndex = pendingIndex + count
            let additions = Array(pending[pendingIndex..<nextIndex])
            pendingIndex = nextIndex

            if previous.isEmpty && additions.isEmpty {
                // A CDSI lookup with zero requested numbers is invalid. The owner must
                // delete this shard's token and number set transactionally.
                shardIDsToDiscard.append(shard.id)
            } else {
                requests.append(RequestModel(
                    shardID: shard.id,
                    previousE164s: previous,
                    newE164s: additions,
                    discardE164s: discard
                ))
            }
        }

        var availableShardID = nextShardID
        while pendingIndex < pending.count {
            guard availableShardID < Int.max else {
                throw ErrorEnum.shardIDOverflow
            }
            let nextIndex = min(pendingIndex + maxE164sPerRequest, pending.count)
            requests.append(RequestModel(
                shardID: availableShardID,
                previousE164s: [],
                newE164s: Array(pending[pendingIndex..<nextIndex]),
                discardE164s: []
            ))
            pendingIndex = nextIndex
            availableShardID += 1
        }

        // Validate total coverage without duplicating a number across requests.
        let requested = requests.flatMap { $0.previousE164s + $0.newE164s }
        guard requested.count == fullCurrentE164s.count,
              Set(requested) == fullCurrentE164s,
              requests.allSatisfy({ $0.requestedCount > 0 &&
                  $0.conservativeCount <= maxE164sPerRequest &&
                  $0.previousAndDiscardCount <= maxE164sPerRequest })
        else {
            throw ErrorEnum.invalidPlan
        }

        return PlanModel(
            requests: requests,
            shardIDsToDiscard: shardIDsToDiscard,
            nextAvailableShardID: availableShardID
        )
    }
}
