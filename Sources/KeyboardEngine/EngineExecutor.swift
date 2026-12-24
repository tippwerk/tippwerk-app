import Foundation

/// Where engine work runs. The native dictionaries, the transformer LM and swipe decoding are not
/// thread safe, so everything that touches them (suggestions, swipes, learning, opening and
/// swapping dictionaries) goes through one executor, in order.
public protocol EngineExecutor: AnyObject {
    /// Runs `work` on the engine queue, then `completion` with its result on the main thread.
    /// Completions run in submission order.
    func async<T>(_ work: @escaping () -> T, then completion: @escaping (T) -> Void)
    /// Runs `work` on the engine queue; nothing comes back.
    func async(_ work: @escaping () -> Void)
    /// Runs `work` on the engine queue after everything submitted before, and waits for it.
    func sync<T>(_ work: () -> T) -> T
}

/// Runs everything immediately on the calling thread (tests, tools).
public final class InlineExecutor: EngineExecutor {
    public init() {}
    public func async<T>(_ work: @escaping () -> T, then completion: @escaping (T) -> Void) { completion(work()) }
    public func async(_ work: @escaping () -> Void) { work() }
    public func sync<T>(_ work: () -> T) -> T { work() }
}

/// One serial background queue for all engine work (the keyboard): the main thread only inserts
/// text and waits for the engine where a result is needed right away (auto-correction).
public final class EngineQueue: EngineExecutor {
    private let queue: DispatchQueue
    private let key = DispatchSpecificKey<Void>()

    public init(label: String = "tippwerk.engine") {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        queue.setSpecific(key: key, value: ())
    }

    private var isOnQueue: Bool { DispatchQueue.getSpecific(key: key) != nil }

    public func async<T>(_ work: @escaping () -> T, then completion: @escaping (T) -> Void) {
        queue.async {
            let result = work()
            DispatchQueue.main.async { completion(result) }
        }
    }

    public func async(_ work: @escaping () -> Void) { queue.async(execute: work) }

    public func sync<T>(_ work: () -> T) -> T {
        // Nested use from engine work must not deadlock.
        if isOnQueue { return work() }
        return queue.sync(execute: work)
    }
}

/// A counter written on the main thread and read by engine work, to skip superseded requests.
final class AtomicCounter {
    private let lock = NSLock()
    private var value = 0
    func set(_ v: Int) { lock.lock(); value = v; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}
