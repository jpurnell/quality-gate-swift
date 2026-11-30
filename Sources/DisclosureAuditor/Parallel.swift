import Foundation

/// Runs blocking work (subprocesses) across the cores and keeps the results in order.
enum Parallel {

    /// Results written by index from concurrent iterations.
    // Justification: every read and write of `values` holds `lock`, and each index is written by exactly one iteration.
    private final class Slots<R: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [R?]
        init(count: Int) { values = Array(repeating: nil, count: count) }
        func set(_ index: Int, _ value: R) {
            lock.lock()
            values[index] = value
            lock.unlock()
        }
        func all() -> [R?] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// `items.map(body)`, with the calls running concurrently. The result keeps the order of `items`.
    static func map<T: Sendable, R: Sendable>(_ items: [T], _ body: @Sendable (T) -> R) -> [R] {
        guard items.count > 1 else { return items.map(body) }
        let slots = Slots<R>(count: items.count)
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            slots.set(index, body(items[index]))
        }
        return slots.all().compactMap { $0 }
    }
}
