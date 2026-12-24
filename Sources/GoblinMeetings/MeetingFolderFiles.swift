import Foundation

/// A meeting folder as its list row reads it. Every file is looked at through here, which notes what the file was at
/// that moment, one that wasn't there included, so a row can be shown again for as long as all of them stay the same.
/// Whatever a row comes to need next is noted the same way: read it through this, never from `directory`.
final class MeetingFolderFiles {
    /// Which version of a file was read. The change time is the one no program can set, so an edit shows even when the
    /// size and the modification date are put back (a restored backup, a copy that keeps dates). A file replaced by
    /// another has a new inode.
    struct Stamp: Equatable, Sendable {
        var inode: UInt64
        var size: Int64
        var modified: Int64
        var changed: Int64
        var isLink: Bool

        /// False when the file could change again and keep this stamp: it's a link, whose target isn't in the stamp,
        /// or it changed in the last two seconds on a disk that counts time in steps as long as that (exFAT, HFS+),
        /// where another write can get the same time. A time in whole milliseconds says it's such a disk: APFS counts
        /// single nanoseconds.
        func isSettled(at now: Date) -> Bool {
            if isLink { return false }
            return changed % 1_000_000 != 0 || abs(now.timeIntervalSince1970 - Double(changed) / 1e9) > 2
        }
    }

    let directory: URL
    /// Each file looked at with its stamp from before its first read; nil when it wasn't there.
    private(set) var seen: [(file: String, stamp: Stamp?)] = []
    /// What was read holds for as long as `seen` does. False once anything depended on the time, or on a file that
    /// couldn't be read or stamped.
    private(set) var isKeepable = true

    init(_ directory: URL) {
        self.directory = directory
    }

    func data(_ file: String) -> Data? {
        let stamp = stamp(file)
        let data = try? Data(contentsOf: directory.appendingPathComponent(file))
        // There, but unreadable: it may be readable next time without having changed.
        if stamp != nil, data == nil { isKeepable = false }
        return data
    }

    func exists(_ file: String) -> Bool {
        stamp(file)
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
    }

    func bytes(_ file: String) -> Int {
        stamp(file)
        return MeetingStore.audioBytes(directory.appendingPathComponent(file))
    }

    /// Something in the folder changed in the last few seconds, which only holds now.
    func recentlyWritten() -> Bool {
        isKeepable = false
        return MeetingStore.recentlyWritten(directory)
    }

    /// The folder's creation date, which isn't in any stamp.
    func created() -> Date {
        isKeepable = false
        return MeetingStore.creationDate(directory)
    }

    @discardableResult
    func stamp(_ file: String) -> Stamp? {
        if let known = seen.first(where: { $0.file == file }) { return known.stamp }
        let stamp: Stamp?
        switch Self.look(directory.path + "/" + file) {
        case .there(let found):
            stamp = found
            if !found.isSettled(at: Date()) { isKeepable = false }
        case .missing:
            stamp = nil
        case .unknown:
            stamp = nil
            isKeepable = false
        }
        seen.append((file, stamp))
        return stamp
    }

    /// Whether every file in `seen` is still what it was, in `directory`.
    static func unchanged(_ seen: [(file: String, stamp: Stamp?)], in directory: URL) -> Bool {
        let path = directory.path + "/"
        return seen.allSatisfy { file, stamp in
            switch look(path + file) {
            case .there(let found): found == stamp
            case .missing: stamp == nil
            case .unknown: false
            }
        }
    }

    private enum Look {
        case there(Stamp), missing, unknown
    }

    private static func look(_ path: String) -> Look {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown }
        // Wraps instead of trapping on a date centuries away.
        func nanoseconds(_ time: timespec) -> Int64 { Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec) }
        return .there(Stamp(inode: UInt64(info.st_ino), size: Int64(info.st_size), modified: nanoseconds(info.st_mtimespec),
                            changed: nanoseconds(info.st_ctimespec), isLink: info.st_mode & S_IFMT == S_IFLNK))
    }
}
