import Foundation
import os

/// Proof that a session's work directory belongs to a running process.
///
/// `stop()` removes the directory, but a session that never reaches it —
/// killed, jetsammed, crashed — leaves up to `segmentCacheBytes` (1 GiB by
/// default) in tmp until the OS gets round to it, and on iOS/tvOS that is the
/// common way a session ends. The sweeper cleans those up on a later run; this
/// lease is what tells it a directory is NOT abandoned.
///
/// Two signals, because either alone has a hole:
/// - an exclusive `flock` on `.live` inside the directory, held for the
///   session's life. It is tied to the open file description, so the kernel
///   drops it the instant the process dies — no stale-pid guessing — and it
///   is visible across processes sharing tmp (an app and its extension);
/// - the directory's name in a process-wide registry, which still protects
///   the directory if something deletes the marker from under the session.
///
/// The marker is not optional: creating it throws rather than degrading to
/// the registry alone. The registry is invisible to another process, whose
/// sweep would treat a markerless directory idle for an hour (a long pause)
/// as abandoned and delete a session that is still playing.
final class SessionDirectoryLease: Sendable {
    private let name: String
    /// `nil` once released.
    private let descriptor: OSAllocatedUnfairLock<Int32?>

    init(directory: URL) throws {
        let marker = directory.appendingPathComponent(SessionDirectorySweeper.markerName).path
        // Acquired before any stored property is set, so a throw here leaves
        // nothing behind: no registry entry, no descriptor, no `deinit`.
        let fd = open(marker, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = Self.posixError()
            close(fd)
            throw error
        }
        let name = directory.lastPathComponent
        self.name = name
        descriptor = OSAllocatedUnfairLock(initialState: Optional(fd))
        SessionDirectorySweeper.liveDirectories.withLock { _ = $0.insert(name) }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Idempotent. Called by `stop()`; `deinit` covers the session that is
    /// released without ever being stopped, which would otherwise leak the
    /// descriptor and keep the directory "live" for the rest of the process.
    func release() {
        let held = descriptor.withLock { fd -> Int32? in
            defer { fd = nil }
            return fd
        }
        guard let held else { return }
        close(held)
        SessionDirectorySweeper.liveDirectories.withLock { _ = $0.remove(name) }
    }

    deinit { release() }
}

/// Removes `PrismCore-<UUID>` work directories that no live session holds.
///
/// A directory is removed only when every check agrees it is abandoned: the
/// exact name shape (so nothing else in tmp — another library's files, the
/// sweep lock, a symlink — is ever touched), old enough by both its own and
/// its marker's mtime, absent from this process's registry, and its marker
/// lockable — a marker someone else holds is a running session.
///
/// "Old enough" depends on what else there is to go on. An unlocked marker
/// already proves its owner is gone, so `markerGraceAge` only has to cover a
/// session being created; without a marker, age is the only evidence and
/// `maxAge` applies.
final class SessionDirectorySweeper: Sendable {
    static let shared = SessionDirectorySweeper(root: FileManager.default.temporaryDirectory)

    static let namePrefix = "PrismCore-"
    static let markerName = ".live"
    /// Not `PrismCore-<UUID>`, so the sweep can never delete its own lock.
    static let lockFileName = "PrismCore-sweep.lock"

    /// Names of directories owned by sessions alive in this process.
    static let liveDirectories = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static let logger = Logger(subsystem: PrismCoreLog.subsystem, category: "sweep")

    let root: URL
    let maxAge: TimeInterval
    let markerGraceAge: TimeInterval
    let minimumInterval: TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    private let now: @Sendable () -> Date
    private let lastSweep = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

    /// - Parameters:
    ///   - maxAge: for a directory without a marker. An hour — long past any
    ///     startup, so a directory whose marker is not created yet is never
    ///     mistaken for an orphan.
    ///   - markerGraceAge: for a directory with one. A minute, not an hour: an
    ///     app relaunched right after a crash or jetsam would otherwise carry
    ///     up to 1 GiB of the dead session's segments next to its own.
    ///   - minimumInterval: ten minutes per process; a host opening sessions
    ///     back to back should not re-walk tmp each time.
    ///   - uptime: monotonic, so a wall-clock change cannot re-arm or stall
    ///     the throttle.
    init(
        root: URL,
        maxAge: TimeInterval = 3600,
        markerGraceAge: TimeInterval = 60,
        minimumInterval: TimeInterval = 600,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.maxAge = maxAge
        self.markerGraceAge = markerGraceAge
        self.minimumInterval = minimumInterval
        self.uptime = uptime
        self.now = now
    }

    /// Off the session's critical path: the walk does file I/O on a tmp that
    /// may hold gigabytes, and nothing about starting playback waits on it.
    func sweepInBackground() {
        Task.detached(priority: .utility) { [self] in _ = sweep() }
    }

    /// Returns the names removed, or `nil` when this call was throttled or
    /// another process is sweeping the same root.
    @discardableResult
    func sweep() -> [String]? {
        let at = uptime()
        let due = lastSweep.withLock { last -> Bool in
            if let last, at - last < minimumInterval { return false }
            last = at
            return true
        }
        guard due else { return nil }

        // Two processes walking the same tmp would race each other's removals
        // for nothing; whoever holds this lock does the work for both.
        let lockPath = root.appendingPathComponent(Self.lockFileName).path
        let lockFD = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return nil }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return nil }

        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return [] }
        let live = Self.liveDirectories.withLock { $0 }
        var removed: [String] = []
        var failed = 0
        for name in names where Self.isSessionDirectoryName(name) && !live.contains(name) {
            let path = root.appendingPathComponent(name).path
            // `attributesOfItem` does not traverse a symlink, so a link named
            // like a session directory reads as a link and is left alone —
            // following it could delete whatever it points at.
            guard let attributes = try? fileManager.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  var newest = attributes[.modificationDate] as? Date
            else { continue }

            let markerPath = (path as NSString).appendingPathComponent(Self.markerName)
            var markerFD: Int32 = -1
            if let marker = try? fileManager.attributesOfItem(atPath: markerPath) {
                guard marker[.type] as? FileAttributeType == .typeRegular else { continue }
                if let date = marker[.modificationDate] as? Date, date > newest { newest = date }
                // Before the `flock`, never after: a new session creates its
                // marker and locks it in two steps, and in between the marker
                // is unlocked. Taking the lock there would fail that
                // session's own `flock` — its initializer throws — and then
                // delete its directory.
                guard now().timeIntervalSince(newest) >= markerGraceAge else { continue }
                markerFD = open(markerPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard markerFD >= 0 else { continue }
                // Held by a running session, in this process or another.
                guard flock(markerFD, LOCK_EX | LOCK_NB) == 0 else {
                    close(markerFD)
                    continue
                }
            } else {
                // No marker: a build from before markers existed, or a crash
                // between creating the directory and the marker. Age decides.
                guard now().timeIntervalSince(newest) >= maxAge else { continue }
            }
            do {
                try fileManager.removeItem(atPath: path)
                removed.append(name)
            } catch {
                failed += 1
            }
            if markerFD >= 0 { close(markerFD) }
        }
        if !removed.isEmpty || failed > 0 {
            // Its own category rather than `PrismCoreLog.notice`: a sweep can
            // land in the middle of any session's life, and tests that count
            // the engine's notices must not see a stranger's housekeeping.
            Self.logger.notice(
                "Swept \(removed.count, privacy: .public) abandoned session directories; \(failed, privacy: .public) could not be removed"
            )
        }
        return removed
    }

    static func isSessionDirectoryName(_ name: String) -> Bool {
        name.hasPrefix(namePrefix) && UUID(uuidString: String(name.dropFirst(namePrefix.count))) != nil
    }
}
