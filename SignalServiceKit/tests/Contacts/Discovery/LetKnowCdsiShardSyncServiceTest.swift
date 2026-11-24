// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import XCTest

@testable import SignalServiceKit

private actor LetKnowCdsiTestStoreService: LetKnowCdsiShardCheckpointStoreProtocol {
    private var state: LetKnowCdsiShardCheckpointModel?

    func load() async throws -> LetKnowCdsiShardCheckpointModel? { state }

    func save(_ checkpoint: LetKnowCdsiShardCheckpointModel) async throws {
        try checkpoint.validate()
        state = checkpoint
    }
}

private enum LetKnowCdsiTestErrorEnum: Error {
    case interrupted
}

final class LetKnowCdsiShardSyncServiceTest: XCTestCase {
    private func run(
        service: LetKnowCdsiShardSyncService,
        numbers: Set<UInt64>,
        additive: Bool = false,
        interruptedShard: Int? = nil
    ) async throws -> (LetKnowCdsiShardSyncService.ResultModel, [UInt64]) {
        let result = try await service.execute(
            accountScope: "test-aci",
            currentE164s: numbers,
            retainsUnrequestedNumbers: additive,
            performLookup: { request, _, onPreparedToken in
                try await onPreparedToken(Data(repeating: UInt8(request.shardID % 256), count: 65))
                if request.shardID == interruptedShard {
                    throw LetKnowCdsiTestErrorEnum.interrupted
                }
                return request.previousE164s + request.newE164s
            },
            e164Of: { $0 }
        )
        return (result.result, result.records)
    }

    func testBoundaries5000And5001() async throws {
        for (count, expectedRequests) in [(5000, 1), (5001, 2), (10001, 3)] {
            let store = LetKnowCdsiTestStoreService()
            let service = LetKnowCdsiShardSyncService(store: store)
            let numbers = Set((1...count).map(UInt64.init))
            let (stats, records) = try await run(service: service, numbers: numbers)
            XCTAssertEqual(stats.requestCount, expectedRequests)
            XCTAssertEqual(Set(records), numbers)
            let loaded = try await store.load()
            let state = try XCTUnwrap(loaded)
            XCTAssertFalse(state.hasUnfinishedRun)
            XCTAssertEqual(state.shards.count, expectedRequests)
        }
    }

    func testOutgoingLookupPreservesExistingShards() async throws {
        let store = LetKnowCdsiTestStoreService()
        let service = LetKnowCdsiShardSyncService(store: store)
        _ = try await run(service: service, numbers: [1, 2])
        let (_, records) = try await run(service: service, numbers: [3], additive: true)
        XCTAssertEqual(Set(records), Set([1, 2, 3]))
    }

    func testInterruptedRunRecoversWithoutReusingAmbiguousTokens() async throws {
        let store = LetKnowCdsiTestStoreService()
        let service = LetKnowCdsiShardSyncService(store: store)
        let numbers = Set((1...5001).map(UInt64.init))
        do {
            _ = try await run(service: service, numbers: numbers, interruptedShard: 1)
            XCTFail("Expected interruption")
        } catch LetKnowCdsiTestErrorEnum.interrupted {
            // Intentionally interrupted between shards.
        }
        let pending = try await store.load()
        XCTAssertEqual(pending?.hasUnfinishedRun, true)
        let restarted = LetKnowCdsiShardSyncService(store: store)
        let (stats, records) = try await run(service: restarted, numbers: numbers)
        XCTAssertTrue(stats.recoveredIncompleteRun)
        XCTAssertEqual(Set(records), numbers)
    }
}
