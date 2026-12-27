import Testing
import Foundation
import os
@testable import PrismCore

/// Work directories left behind by a session that never reached `stop()` —
/// killed, jetsammed, crashed — are reclaimed by a later session's sweep, and
/// nothing that is not provably abandoned is touched.
///
/// Every test sweeps a private root, never the real tmp other sessions use.
@Suite struct SessionDirectorySweepTests {
    private let root: URL
    private var fileManager: FileManager { .default }
    private let old = Date().addingTimeInterval(-2 * 3600)

    init() throws {
        // Deliberately not `PrismCore-<UUID>`, so a concurrent real sweep of
        // tmp cannot remove the fixture root.
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SweepTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func cleanUp() { try? fileManager.removeItem(at: root) }

    private func sweeper(uptime: @escaping @Sendable () -> TimeInterval = { 0 }) -> SessionDirectorySweeper {
        SessionDirectorySweeper(root: root, uptime: uptime)
    }

    /// A session directory with a marker and a segment, mtimes set last —
    /// creating the contents would otherwise refresh the directory's.
    @discardableResult
    private func sessionDirectory(modified: Date, marker: Bool = true) throws -> URL {
        let directory = root.appendingPathComponent("PrismCore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data([0]).write(to: directory.appendingPathComponent("segment0.m4s"))
        if marker {
            let path = directory.appendingPathComponent(SessionDirectorySweeper.markerName)
            try Data().write(to: path)
            try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
        }
        try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: directory.path)
        return directory
    }

    private func exists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
    }

    /// Holds an exclusive lock through its own `open()`: flock locks belong to
    /// the open file description, so the sweeper's separate open in the same
    /// process is refused exactly as another process's would be.
    private func lock(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDWR | O_CREAT, 0o600)
        try #require(fd >= 0)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        return fd
    }

    @Test func removesAnOldUnlockedDirectory() throws {
        defer { cleanUp() }
        let withMarker = try sessionDirectory(modified: old)
        let withoutMarker = try sessionDirectory(modified: old, marker: false)

        let removed = try #require(sweeper().sweep())

        #expect(Set(removed) == [withMarker.lastPathComponent, withoutMarker.lastPathComponent])
        #expect(!exists(withMarker))
        #expect(!exists(withoutMarker))
    }

    /// The crash-and-relaunch case: the marker is unlocked, so its owner is
    /// gone, and an hour's wait would only keep its segments on disk.
    @Test func removesAnUnlockedMarkedDirectoryPastTheGraceAge() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: Date().addingTimeInterval(-120))

        #expect(sweeper().sweep() == [directory.lastPathComponent])
        #expect(!exists(directory))
    }

    /// A new session's marker exists for a moment before it is locked.
    @Test func keepsAnUnlockedMarkedDirectoryWithinTheGraceAge() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: Date().addingTimeInterval(-10))

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))
    }

    /// Without a marker there is no proof of death, so the short grace age
    /// must not apply. (Past `maxAge`: `removesAnOldUnlockedDirectory`.)
    @Test func keepsAMarkerlessDirectoryUntilMaxAge() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: Date().addingTimeInterval(-120), marker: false)

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))
    }

    @Test func aRecentlyTouchedDirectoryIsKeptDespiteAnOldMarker() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old)
        try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))
    }

    @Test func aRecentlyTouchedMarkerKeepsAnOldDirectory() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old)
        try fileManager.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: directory.appendingPathComponent(SessionDirectorySweeper.markerName).path
        )

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))
    }

    @Test func keepsAnOldDirectoryWhoseMarkerIsLocked() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old)
        let fd = try lock(directory.appendingPathComponent(SessionDirectorySweeper.markerName).path)
        defer { close(fd) }

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))
    }

    /// The registry is the second guard: a live session whose marker is gone
    /// must still not be swept from under itself.
    @Test func keepsALiveSessionsDirectoryEvenWithoutItsMarker() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old, marker: false)
        let lease = try SessionDirectoryLease(directory: directory)
        try fileManager.removeItem(at: directory.appendingPathComponent(SessionDirectorySweeper.markerName))
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: directory.path)

        #expect(sweeper().sweep() == [])
        #expect(exists(directory))

        lease.release()
        #expect(sweeper().sweep() == [directory.lastPathComponent])
    }

    /// A lease that cannot take its marker must fail, not hand back a
    /// registry-only guard: another process's sweep cannot see this
    /// process's registry and would delete the directory under a live session.
    @Test func aLeaseThatCannotLockItsMarkerFails() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old, marker: false)
        // A directory where the marker belongs: `open(O_RDWR)` refuses it.
        try fileManager.createDirectory(
            at: directory.appendingPathComponent(SessionDirectorySweeper.markerName),
            withIntermediateDirectories: false
        )

        #expect(throws: POSIXError.self) { try SessionDirectoryLease(directory: directory) }
        let name = directory.lastPathComponent
        #expect(!SessionDirectorySweeper.liveDirectories.withLock { $0.contains(name) })
    }

    @Test func aLeaseHoldsTheMarkerUntilReleased() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old, marker: false)
        let lease = try SessionDirectoryLease(directory: directory)
        let marker = directory.appendingPathComponent(SessionDirectorySweeper.markerName).path
        let probe = open(marker, O_RDONLY)
        try #require(probe >= 0)
        defer { close(probe) }

        #expect(flock(probe, LOCK_EX | LOCK_NB) != 0)
        lease.release()
        lease.release()
        #expect(flock(probe, LOCK_EX | LOCK_NB) == 0)
    }

    @Test func touchesNothingButSessionDirectories() throws {
        defer { cleanUp() }
        let named = [
            "PrismCore-events-\(UUID().uuidString)",
            "PrismCore-not-a-uuid",
            "Other-\(UUID().uuidString)",
        ]
        for name in named {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
            try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let file = root.appendingPathComponent("PrismCore-\(UUID().uuidString)")
        try Data([1]).write(to: file)
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: file.path)

        #expect(sweeper().sweep() == [])
        for name in named { #expect(exists(root.appendingPathComponent(name))) }
        #expect(exists(file))
        #expect(exists(root.appendingPathComponent(SessionDirectorySweeper.lockFileName)))
    }

    @Test func doesNotFollowASymlink() throws {
        defer { cleanUp() }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: false)
        let payload = target.appendingPathComponent("keep")
        try Data([2]).write(to: payload)
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: target.path)
        let link = root.appendingPathComponent("PrismCore-\(UUID().uuidString)")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(sweeper().sweep() == [])
        #expect((try? fileManager.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(exists(payload))
    }

    @Test func sweepsAtMostOncePerInterval() throws {
        defer { cleanUp() }
        let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 1000)
        let subject = sweeper(uptime: { clock.withLock { $0 } })
        let first = try sessionDirectory(modified: old)
        #expect(subject.sweep() == [first.lastPathComponent])

        let second = try sessionDirectory(modified: old)
        clock.withLock { $0 += 599 }
        #expect(subject.sweep() == nil)
        #expect(exists(second))

        clock.withLock { $0 += 1 }
        #expect(subject.sweep() == [second.lastPathComponent])
    }

    @Test func skipsWhileAnotherSweepHoldsTheLock() throws {
        defer { cleanUp() }
        let directory = try sessionDirectory(modified: old)
        let fd = try lock(root.appendingPathComponent(SessionDirectorySweeper.lockFileName).path)

        #expect(sweeper().sweep() == nil)
        #expect(exists(directory))

        close(fd)
        #expect(sweeper().sweep() == [directory.lastPathComponent])
    }
}
