// SPDX-FileCopyrightText: 2026 The ntfy-macos contributors
// SPDX-License-Identifier: MIT

import Foundation

/// Runs asynchronous operations with the same key one at a time, in the order they were added.
/// Operations with different keys don't wait for each other. Each operation calls its `done`
/// argument exactly once when it has finished.
///
/// `@unchecked Sendable` is safe because `lock` guards all mutable state.
final class CompletionQueue: @unchecked Sendable {
    typealias Operation = @Sendable (_ done: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    /// Waiting operations of each key that has one running
    private var pending: [String: [Operation]] = [:]

    /// Starts `operation` at once if none with this key is running, otherwise after those before it.
    func run(key: String, _ operation: @escaping Operation) {
        lock.lock()
        if pending[key] != nil {
            pending[key]?.append(operation)
            lock.unlock()
            return
        }
        pending[key] = []
        lock.unlock()
        operation { self.runNext(key) }
    }

    private func runNext(_ key: String) {
        lock.lock()
        guard var waiting = pending[key], !waiting.isEmpty else {
            pending[key] = nil
            lock.unlock()
            return
        }
        let operation = waiting.removeFirst()
        pending[key] = waiting
        lock.unlock()
        operation { self.runNext(key) }
    }
}
