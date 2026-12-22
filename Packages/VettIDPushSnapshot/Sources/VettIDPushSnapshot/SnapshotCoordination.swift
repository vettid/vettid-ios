import Foundation

/// The one coordination the app and the extension read, write and erase the snapshot under (IOS-PLAN §6.9: "under one file
/// coordination on the app group"). Sections are short and never span a suspension.
public protocol SnapshotCoordination: Sendable {
    /// Runs [body] while no other process (or caller) is in a coordinated section on the snapshot. [creating]: whether the
    /// snapshot's directory is created for it when missing (an erase passes false: it never makes a directory to remove it).
    func run<T>(creating: Bool, _ body: () throws -> T) throws -> T
}

extension SnapshotCoordination {
    public func run<T>(_ body: () throws -> T) throws -> T { try run(creating: true, body) }
}

/// `NSFileCoordinator` over the snapshot's directory (the app group container's). With a [timeout] a section that cannot
/// be entered in time throws ``PushSnapshotError/coordinationTimeout`` (the extension then posts the public form); without
/// one it waits.
public struct FileCoordination: SnapshotCoordination {
    private let directory: URL
    private let timeout: TimeInterval?

    public init(directory: URL, timeout: TimeInterval? = nil) {
        self.directory = directory
        self.timeout = timeout
    }

    public func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
        // The coordinated item must exist.
        if creating { try SnapshotFiles.prepare(directory) }
        guard let timeout else { return try coordinate(body) }
        return try withoutActuallyEscaping(body) { escapable in
            let section = Section<T>(directory: directory, body: escapable)
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                section.run()
                done.signal()
            }
            if done.wait(timeout: .now() + timeout) == .timedOut {
                // Not entered: given up at once, and never waited for (a coordinator that does not answer its cancel cannot hold the
                // caller). Entered meanwhile, or finished: its body runs or ran and ends by itself, so that [body] never outlives this call.
                let phase = section.giveUp()
                if phase == .entered || phase == .finished { done.wait() }
            }
            switch section.result {
            case .success(let value)?: return value
            case .failure(let error)?:
                if error is CancelledSection { throw PushSnapshotError.coordinationTimeout }
                throw error
            case nil: throw PushSnapshotError.coordinationTimeout
            }
        }
    }

    private func coordinate<T>(_ body: () throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: directory, options: [], error: &error) { _ in
            result = Result { try body() }
        }
        if let error { throw error }
        guard let result else { throw PushSnapshotError.unavailable }
        return try result.get()
    }

    private struct CancelledSection: Error {}

    fileprivate enum Phase { case waiting, entered, finished, gaveUp }

    /// One coordinated section run on its own thread, so that the caller can stop waiting for it.
    private final class Section<T>: @unchecked Sendable {
        private let coordinator = NSFileCoordinator(filePresenter: nil)
        private let directory: URL
        private var body: (() throws -> T)?
        private let lock = NSLock()
        private var stored: Result<T, any Error>?
        private var phase = FileCoordination.Phase.waiting

        init(directory: URL, body: @escaping () throws -> T) {
            self.directory = directory
            self.body = body
        }

        var result: Result<T, any Error>? { lock.withLock { stored } }

        func run() {
            var error: NSError?
            coordinator.coordinate(writingItemAt: directory, options: [], error: &error) { _ in
                let work: (() throws -> T)? = lock.withLock {
                    guard phase == .waiting else { return nil }
                    phase = .entered
                    return body
                }
                guard let work else { return }
                let r = Result { try work() }
                lock.withLock {
                    stored = r
                    phase = .finished
                    body = nil
                }
            }
            lock.withLock {
                if case nil = stored { stored = .failure(CancelledSection()) }
                body = nil
            }
        }

        /// Stops waiting: a section not entered never runs its body after this. Returns the phase it was in.
        func giveUp() -> FileCoordination.Phase {
            let seen: FileCoordination.Phase = lock.withLock {
                let was = phase
                if was == .waiting {
                    phase = .gaveUp
                    body = nil
                    stored = .failure(CancelledSection())
                }
                return was
            }
            if seen == .waiting { coordinator.cancel() }
            return seen
        }
    }
}

/// No coordination (tests of one process).
public struct NoCoordination: SnapshotCoordination {
    private let lock = NSRecursiveLock()

    public init() {}

    public func run<T>(creating: Bool, _ body: () throws -> T) throws -> T { try lock.withLock(body) }
}
