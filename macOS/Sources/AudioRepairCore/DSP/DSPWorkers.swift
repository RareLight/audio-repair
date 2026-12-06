import Dispatch
import os

enum DSPWorkers {
    static let maximum = 4

    /// Join all workers before returning and deliver their results in input order.
    static func map<T: Sendable>(_ inputs: Range<Int>, _ transform: @Sendable (Int) throws -> T) throws -> [T] {
        guard inputs.count > 1 else { return try inputs.map(transform) }
        let results = OSAllocatedUnfairLock(initialState: [Result<T, Error>?](repeating: nil, count: inputs.count))
        DispatchQueue.concurrentPerform(iterations: inputs.count) { slot in
            let result = Result { try transform(inputs.lowerBound + slot) }
            results.withLock { $0[slot] = result }
        }
        return try results.withLock { try $0.map { try $0!.get() } }
    }
}
