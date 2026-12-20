import Darwin
import Foundation

/// A same-volume exchange keeps a launchable bundle at the public path throughout.
struct UpdateTransaction {
    enum Phase: String, Codable { case prepared, exchanged, awaitingBackend, confirmed, completed, rolledBack }
    struct Journal: Codable {
        let id: UUID
        let owner: uid_t
        let previous: UInt64
        let candidate: UInt64
        var phase: Phase
    }
    enum Failure: Error { case invalid, busy, swap, launch }
    static let live = UpdateTransaction(root: URL(fileURLWithPath: "/Applications"))
    let root: URL
    var target: URL { root.appendingPathComponent("Nukero.app") }
    var folder: URL { root.appendingPathComponent(".Nukero.update.\(getuid())") }
    var alternate: URL { folder.appendingPathComponent("alternate.app") }
    private var record: URL { folder.appendingPathComponent("journal.json") }
    private let fm = FileManager.default

    private func inode(_ url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid }
        return UInt64(info.st_ino)
    }

    private func write(_ journal: Journal) throws {
        try JSONEncoder().encode(journal).write(to: record, options: .atomic)
    }

    func read() throws -> Journal {
        _ = try inode(folder)
        var info = stat()
        guard lstat(record.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_size < 4096 else { throw Failure.invalid }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: record))
        guard journal.owner == getuid(), journal.previous != journal.candidate else { throw Failure.invalid }
        return journal
    }

    func prepare(stage: URL) throws -> UUID {
        guard stage.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              stage.lastPathComponent.hasPrefix(".Nukero.app.staging."),
              UUID(uuidString: String(stage.lastPathComponent.dropFirst(".Nukero.app.staging.".count))) != nil
        else { throw Failure.invalid }
        let journal = Journal(id: UUID(), owner: getuid(), previous: try inode(target),
                              candidate: try inode(stage), phase: .prepared)
        // An interrupted mkdir before the journal write can leave an empty directory.
        // rmdir only succeeds on an empty directory. Never delete an unverified journal.
        if (try? inode(folder)) != nil { _ = rmdir(folder.path) }
        guard mkdir(folder.path, 0o700) == 0 else { throw Failure.busy }
        do {
            try write(journal)
            try fm.moveItem(at: stage, to: alternate)
            return journal.id
        } catch {
            if !fm.fileExists(atPath: alternate.path) { try? fm.removeItem(at: folder) }
            throw error
        }
    }

    // The monitor lock spans the launch wait. This second lock serializes short
    // transitions so a late acknowledgement cannot race the timeout swap.
    private func transitionLock() throws -> Int32 {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalid }
        for _ in 0..<100 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            usleep(10_000)
        }
        close(fd)
        throw Failure.busy
    }

    private func exchange() throws {
        guard renamex_np(target.path, alternate.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure.swap }
    }

    func install(id: UUID) throws {
        let fd = try transitionLock()
        defer { close(fd) }
        var j = try read()
        guard j.id == id, j.phase == .prepared, try inode(target) == j.previous,
              try inode(alternate) == j.candidate else { throw Failure.invalid }
        try exchange()
        j.phase = .exchanged
        try write(j)
    }

    /// Reconcile both sides even if interrupted between the swap and journal write.
    func rollback(id: UUID) throws {
        let fd = try transitionLock()
        defer { close(fd) }
        var j = try read()
        guard j.id == id, j.phase == .prepared || j.phase == .exchanged else { throw Failure.invalid }
        if try inode(target) == j.candidate {
            guard try inode(alternate) == j.previous else { throw Failure.invalid }
            try exchange()
        }
        guard try inode(target) == j.previous else { throw Failure.invalid }
        if fm.fileExists(atPath: alternate.path) {
            guard try inode(alternate) == j.candidate else { throw Failure.invalid }
        } else if j.phase != .prepared { throw Failure.invalid }
        j.phase = .rolledBack
        try write(j)
        try clean(j)
    }

    func acknowledge(id: UUID, compatible: Bool) throws {
        let fd = try transitionLock()
        defer { close(fd) }
        var j = try read()
        guard j.id == id, try inode(target) == j.candidate, try inode(alternate) == j.previous,
              [.prepared, .exchanged, .awaitingBackend].contains(j.phase) else { throw Failure.invalid }
        j.phase = compatible ? .confirmed : .awaitingBackend
        try write(j)
        if compatible { try clean(j) }
    }

    private func clean(_ journal: Journal) throws {
        var j = journal
        guard try read().id == j.id, [.confirmed, .completed, .rolledBack].contains(j.phase) else { throw Failure.invalid }
        let rolledBack = j.phase == .rolledBack
        guard try inode(target) == (rolledBack ? j.previous : j.candidate) else { throw Failure.invalid }
        if fm.fileExists(atPath: alternate.path) {
            guard try inode(alternate) == (rolledBack ? j.candidate : j.previous) else { throw Failure.invalid }
            try fm.removeItem(at: alternate)
        }
        if !rolledBack { j.phase = .completed; try write(j) }
        try fm.removeItem(at: folder)
    }

    /// Started through nohup using the old executable. No GUI or network is required.
    func monitor(id: UUID, parent: pid_t, attempts: Int = 150, launch: (URL) -> Bool) -> Bool {
        guard let j = try? read(), j.id == id, j.phase == .prepared else { return false }
        let lock = open(folder.appendingPathComponent("monitor.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return false }
        for _ in 0..<100 where kill(parent, 0) == 0 { usleep(100_000) }
        guard kill(parent, 0) != 0 else { try? rollback(id: id); return false }
        do {
            try install(id: id)
            guard launch(target) else { throw Failure.launch }
            for _ in 0..<attempts {
                usleep(200_000)
                guard let current = try? read() else { return (try? inode(target)) == j.candidate }
                guard current.id == id else { return false }
                if [.awaitingBackend, .confirmed, .completed].contains(current.phase) { return true }
            }
        } catch { /* Reconcile before trying to start the old app. */ }
        do { try rollback(id: id); _ = launch(target) } catch { return false }
        return false
    }

    func finishLaunch(compatible: Bool) {
        guard Bundle.main.bundleURL.path == target.path, let j = try? read() else { return }
        if [.confirmed, .completed, .rolledBack].contains(j.phase) {
            guard let fd = try? transitionLock() else { return }
            defer { close(fd) }
            try? clean(j)
            return
        }
        if j.phase == .prepared, (try? inode(target)) == j.previous {
            let lock = open(folder.appendingPathComponent("monitor.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { return }
            defer { close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
            try? rollback(id: j.id)
            return
        }
        try? acknowledge(id: j.id, compatible: compatible)
    }
}
