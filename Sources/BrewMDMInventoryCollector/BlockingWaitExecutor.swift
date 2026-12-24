import Dispatch

/// Where the daemon's tasks wait on child processes.
///
/// Swift's cooperative executor has about one thread for each core, so a task that sleeps or polls
/// on it holds up unrelated tasks and timers. A task that prefers this executor still sees its own
/// cancellation.
package final class BlockingWaitExecutor: TaskExecutor {
    package static let shared = BlockingWaitExecutor()

    package func enqueue(_ job: consuming ExecutorJob) {
        let scheduled = UnownedJob(job)
        // A shared concurrent queue can run out of workers while its children
        // wait for the caller to cancel. Give each blocking job its own queue.
        DispatchQueue(label: "app.brewmdm.blocking-wait").async {
            scheduled.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }

    package func asUnownedTaskExecutor() -> UnownedTaskExecutor {
        UnownedTaskExecutor(ordinary: self)
    }

    /// Runs work that waits, and passes this task's cancellation on to it.
    package static func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(executorPreference: shared) { try work() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
