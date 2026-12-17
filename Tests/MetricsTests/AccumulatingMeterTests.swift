//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Metrics API open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift Metrics API project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Metrics API project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import CoreMetrics
import Foundation
import Testing

#if canImport(Dispatch)
import Dispatch

/// A backend without native meter support, so `makeMeter` falls back to the default accumulating meter.
///
/// The first call to `record` is held up until the test releases it, which lets the test decide how two
/// concurrent updates interleave.
private final class HoldingRecorderFactory: MetricsFactory, @unchecked Sendable {
    let recorder = HoldingRecorder()

    func makeCounter(label: String, dimensions: [(String, String)]) -> CounterHandler { fatalError("not used") }
    func makeTimer(label: String, dimensions: [(String, String)]) -> TimerHandler { fatalError("not used") }
    func makeRecorder(label: String, dimensions: [(String, String)], aggregate: Bool) -> RecorderHandler {
        self.recorder
    }
    func destroyCounter(_ handler: CounterHandler) {}
    func destroyTimer(_ handler: TimerHandler) {}
    func destroyRecorder(_ handler: RecorderHandler) {}
}

private final class HoldingRecorder: RecorderHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    private var heldFirstCall = false

    /// Signalled when the first call to `record` has started.
    let firstRecordStarted = DispatchSemaphore(value: 0)
    /// The first call to `record` does not return until this is signalled.
    let releaseFirstRecord = DispatchSemaphore(value: 0)

    var values: [Double] { self.lock.withLock { self._values } }

    func record(_ value: Int64) { self.record(Double(value)) }

    func record(_ value: Double) {
        let isFirst = self.lock.withLock { () -> Bool in
            defer { self.heldFirstCall = true }
            return !self.heldFirstCall
        }
        if isFirst {
            self.firstRecordStarted.signal()
            _ = self.releaseFirstRecord.wait(timeout: .now() + 10)
        }
        self.lock.withLock { self._values.append(value) }
    }
}

struct AccumulatingMeterTests {
    /// Two threads update a meter while the backend is slow to take the first value. The backend must
    /// see the values in the order they were computed, so that the last value it holds is the current one.
    private func lastRecordedValue(
        afterConcurrently first: @escaping @Sendable (Meter) -> Void,
        and second: @escaping @Sendable (Meter) -> Void
    ) -> Double? {
        let factory = HoldingRecorderFactory()
        let meter = Meter(label: "depth", dimensions: [], factory: factory)
        let done = DispatchGroup()
        let secondDone = DispatchSemaphore(value: 0)

        DispatchQueue.global().async(group: done) { first(meter) }
        // Wait until the backend is inside the first `record`.
        #expect(factory.recorder.firstRecordStarted.wait(timeout: .now() + 10) == .success)

        DispatchQueue.global().async(group: done) {
            second(meter)
            secondDone.signal()
        }
        // A meter that records outside of its lock finishes the second update right away. One that records
        // under the lock holds the second update back until the first value has been taken, so this times out.
        _ = secondDone.wait(timeout: .now() + 0.5)

        factory.recorder.releaseFirstRecord.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)
        return factory.recorder.values.last
    }

    @Test func concurrentIncrementsReachTheBackendInOrder() {
        let last = self.lastRecordedValue(
            afterConcurrently: { $0.increment() },
            and: { $0.increment() }
        )
        #expect(last == 2)
    }

    @Test func concurrentDecrementsReachTheBackendInOrder() {
        let last = self.lastRecordedValue(
            afterConcurrently: { $0.decrement() },
            and: { $0.decrement() }
        )
        #expect(last == -2)
    }

    @Test func concurrentSetsReachTheBackendInOrder() {
        // Whichever `set` takes the lock last wins; the backend must end up with that value.
        let last = self.lastRecordedValue(
            afterConcurrently: { $0.set(1.0) },
            and: { $0.set(2.0) }
        )
        #expect(last == 2.0)
    }
}
#endif
