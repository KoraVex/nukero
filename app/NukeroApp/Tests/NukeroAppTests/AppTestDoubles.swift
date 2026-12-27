import Foundation
@testable import NukeroApp

final class ClosureCLIExecutor: CLIExecuting, @unchecked Sendable {
    private let handler: @Sendable ([String], Data?, TimeInterval) async -> CLIResult

    init(_ handler: @escaping @Sendable ([String], Data?, TimeInterval) async -> CLIResult) {
        self.handler = handler
    }

    func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
        await handler(arguments, stdinData, timeout)
    }
}

actor AsyncGate {
    private var isOpen = false
    private var arrived = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrived = true
        for cont in arrivalWaiters {
            cont.resume()
        }
        arrivalWaiters.removeAll()

        if isOpen { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { cont in
            arrivalWaiters.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
