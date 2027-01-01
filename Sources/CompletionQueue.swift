// SPDX-FileCopyrightText: 2026 The ntfy-macos contributors
// SPDX-License-Identifier: MIT

import Foundation

/// Runs asynchronous operations one at a time, in the order they were added. Each operation
/// calls its `done` argument exactly once when it has finished.
///
/// `@unchecked Sendable` is safe because `lock` guards all mutable state.
final class CompletionQueue: @unchecked Sendable {
    typealias Operation = @Sendable (_ done: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private var pending: [Operation] = []
    private var isRunning = false

    /// Starts `operation` at once if the queue is idle, otherwise after those before it.
    func run(_ operation: @escaping Operation) {
        lock.lock()
        pending.append(operation)
        let isIdle = !isRunning
        isRunning = true
        lock.unlock()
        if isIdle { runNext() }
    }

    private func runNext() {
        lock.lock()
        guard !pending.isEmpty else {
            isRunning = false
            lock.unlock()
            return
        }
        let operation = pending.removeFirst()
        lock.unlock()
        operation { self.runNext() }
    }
}
