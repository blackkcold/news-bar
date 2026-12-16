import Foundation

/// Per-dispatch automatic budget visible to the production router inside the
/// deadline race. It lets retries stop before the single-source deadline
/// without changing manual or research search behavior.
enum ReaderAutoSearchCallBudget {
    @TaskLocal static var deadline: Date?
}

/// Absolute-deadline race that never waits for an uncooperative operation.
///
/// `withThrowingTaskGroup` still awaits its children after cancellation, so a
/// provider or URLSession task that ignores cancellation can keep the session
/// stream open past the deadline. This helper starts the operation in an
/// unstructured task and resumes the caller from whichever finishes first. If
/// the deadline wins, the caller continues immediately, the operation is
/// cancelled best-effort, and a late value is ignored.
///
/// The operation must not throw: callers map errors into a `Sendable` value so
/// nothing but ordinary data crosses the continuation.
enum ReaderAutoSearchDeadline {
    enum Outcome<T: Sendable>: Sendable {
        case value(T)
        case deadline
        case cancelled
    }

    static func run<T: Sendable>(
        deadline: Date,
        now: @escaping @Sendable () -> Date = { Date() },
        operation: @escaping @Sendable () async -> T
    ) async -> Outcome<T> {
        let remaining = deadline.timeIntervalSince(now())
        guard remaining > 0 else { return .deadline }

        let gate = Gate<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)

                let work = Task {
                    let value = await operation()
                    gate.finish(.value(value))
                }
                let timer = Task {
                    do {
                        try await Task.sleep(
                            nanoseconds: UInt64(max(1, remaining * 1_000_000_000))
                        )
                    } catch {
                        return
                    }
                    gate.finish(.deadline)
                }
                gate.add(work)
                gate.add(timer)
            }
        } onCancel: {
            gate.finish(.cancelled)
        }
    }

    /// Resumes exactly one continuation. The first outcome wins; later ones are
    /// ignored, including a value that arrives after the deadline.
    private final class Gate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome<T>, Never>?
        private var finished = false
        private var tasks: [Task<Void, Never>] = []

        func install(_ continuation: CheckedContinuation<Outcome<T>, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: .cancelled)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func add(_ task: Task<Void, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
                return
            }
            tasks.append(task)
            lock.unlock()
        }

        func finish(_ outcome: Outcome<T>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            let tasks = self.tasks
            self.tasks = []
            lock.unlock()

            // Cancel the losing work before waking the caller. This closes the
            // window in which expired work could still prepare a dispatch.
            for task in tasks {
                task.cancel()
            }
            continuation?.resume(returning: outcome)
        }
    }
}
