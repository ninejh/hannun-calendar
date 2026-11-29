import Darwin
import Foundation

enum RetainedDraftFilePhase: Sendable { case beforeReplace, afterReplace }

enum RetainedDraftSidecar: String {
    case snapshot = "retained-drafts"
    case status = "retained-drafts-status"

    var name: String { rawValue + ".json" }
    var maximumBytes: Int {
        switch self {
        case .snapshot: RetainedDraftSnapshot.maximumBytes
        case .status: RetainedDraftStatus.maximumBytes
        }
    }
}

enum RetainedDraftFile<Value> {
    case missing, valid(Value, RetainedDraftFiles.Stamp?), protected(RetainedSidecarIssue)

    var value: Value? {
        if case .valid(let value, _) = self { return value }
        return nil
    }
    var stamp: RetainedDraftFiles.Stamp? {
        if case .valid(_, let stamp) = self { return stamp }
        return nil
    }
    var issue: RetainedSidecarIssue? {
        if case .protected(let issue) = self { return issue }
        return nil
    }
}

struct RetainedDraftFiles {
    enum Failure: Error { case afterChange }
    typealias Fault = @Sendable (RetainedDraftFilePhase) throws -> Void

    struct Stamp: Equatable {
        let device: Int32
        let inode: UInt64
        let mode: UInt16
        let size: Int64
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; mode = info.st_mode; size = info.st_size
            modified = info.st_mtimespec.tv_sec; modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec; changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        var isPrivate: Bool { mode & 0o7777 == 0o600 }
    }

    let directory: Int32

    func load<Value: Decodable>(_ sidecar: RetainedDraftSidecar, backup: Bool = false) -> RetainedDraftFile<Value> {
        let file: Int32
        let stamp: Stamp
        do {
            guard let original = try openRegular(sidecar.name) else { return .missing }
            (file, stamp) = original
        } catch {
            return .protected((error as? RetainedSidecarIssue) ?? .unreadable)
        }
        defer { close(file) }
        do {
            guard stamp.isPrivate else { throw RetainedSidecarIssue.unsafePath }
            guard stamp.size >= 0, stamp.size <= sidecar.maximumBytes else { throw RetainedSidecarIssue.sizeLimit }
            let bytes = try read(file, limit: sidecar.maximumBytes + 1)
            guard bytes.count <= sidecar.maximumBytes else { throw RetainedSidecarIssue.sizeLimit }
            guard try Self.stamp(file) == stamp, bytes.count == stamp.size else { throw RetainedSidecarIssue.unreadable }
            guard String(data: bytes, encoding: .utf8) != nil else { throw RetainedSidecarIssue.invalidData }
            do { return .valid(try JSONDecoder().decode(Value.self, from: bytes), stamp) }
            catch { throw (error as? RetainedSidecarIssue) ?? .invalidData }
        } catch {
            if backup { try? preserve(file, stamp: stamp, sidecar: sidecar) }
            return .protected((error as? RetainedSidecarIssue) ?? .unreadable)
        }
    }

    func replace(_ bytes: Data, sidecar: RetainedDraftSidecar, expected: Stamp?,
                 deadline: ContinuousClock.Instant?, fault: Fault?) throws {
        let staging = "." + sidecar.rawValue + "-" + UUID().uuidString + ".tmp"
        try LocalStateFile.writePrivate(name: staging, directory: directory, removeOnFailure: true) { try LocalStateFile.writeAll(bytes, to: $0) }
        defer { unlinkat(directory, staging, 0) }
        guard let file = try openRegular(staging) else { throw RetainedDraftFailure.writeFailed }
        defer { close(file.0) }
        guard file.1.isPrivate, try read(file.0, limit: bytes.count + 1) == bytes else {
            throw RetainedDraftFailure.writeFailed
        }
        try fault?(.beforeReplace)
        try Self.check(deadline)
        try requireExpected(sidecar.name, expected)
        let result: Int32
        if expected == nil {
            result = renameatx_np(directory, staging, directory, sidecar.name, UInt32(RENAME_EXCL))
        } else {
            result = renameat(directory, staging, directory, sidecar.name)
        }
        guard result == 0 else { throw RetainedDraftFailure.writeFailed }
        do {
            try fault?(.afterReplace)
            guard fsync(directory) == 0, let final = try openRegular(sidecar.name) else { throw Failure.afterChange }
            defer { close(final.0) }
            guard final.1.inode == file.1.inode, final.1.device == file.1.device, final.1.isPrivate else {
                throw Failure.afterChange
            }
        } catch { throw Failure.afterChange }
    }

    func remove(_ sidecar: RetainedDraftSidecar, expected: Stamp?, deadline: ContinuousClock.Instant? = nil) throws {
        try Self.check(deadline)
        try requireExpected(sidecar.name, expected)
        guard expected != nil else { return }
        guard unlinkat(directory, sidecar.name, 0) == 0 else { throw RetainedDraftFailure.writeFailed }
        guard fsync(directory) == 0 else { throw Failure.afterChange }
    }

    static func check(_ deadline: ContinuousClock.Instant?) throws {
        if let deadline, ContinuousClock.now >= deadline { throw RetainedDraftFailure.deadlineElapsed }
    }

    private func requireExpected(_ name: String, _ expected: Stamp?) throws {
        let file = try openRegular(name)
        if let file { close(file.0) }
        guard file?.1 == expected else { throw RetainedDraftFailure.writeFailed }
    }

    private func openRegular(_ name: String) throws -> (Int32, Stamp)? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: return nil
            case ELOOP: throw RetainedSidecarIssue.unsafePath
            default: throw RetainedSidecarIssue.unreadable
            }
        }
        do { return (fd, try Self.stamp(fd)) }
        catch {
            close(fd)
            throw error
        }
    }

    private static func stamp(_ fd: Int32) throws -> Stamp {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RetainedSidecarIssue.unreadable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw RetainedSidecarIssue.unsafePath
        }
        return Stamp(info)
    }

    private func read(_ file: Int32, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        var bytes = Data()
        while bytes.count < limit, let part = try handle.read(upToCount: limit - bytes.count), !part.isEmpty {
            bytes.append(part)
        }
        return bytes
    }

    private func preserve(_ source: Int32, stamp: Stamp, sidecar: RetainedDraftSidecar) throws {
        let prefix = sidecar.rawValue + ".backup-"
        let listing = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { throw RetainedDraftFailure.writeFailed }
        guard let iterator = fdopendir(listing) else {
            close(listing)
            throw RetainedDraftFailure.writeFailed
        }
        defer { closedir(iterator) }
        while let record = readdir(iterator) {
            let name = withUnsafePointer(to: &record.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard name.hasPrefix(prefix), name.hasSuffix(".json") else { continue }
            if let existing = try? openRegular(name) {
                defer { close(existing.0) }
                if existing.1.isPrivate, existing.1.size == stamp.size,
                   (try? equalBytes(source, existing.0, size: stamp.size)) == true,
                   (try? Self.stamp(source)) == stamp, (try? Self.stamp(existing.0)) == existing.1 {
                    return
                }
            }
        }

        let name = prefix + UUID().uuidString + ".json"
        let staging = "." + name + ".tmp"
        try LocalStateFile.writePrivate(name: staging, directory: directory, removeOnFailure: true) { target in
            let input = FileHandle(fileDescriptor: source, closeOnDealloc: false)
            try input.seek(toOffset: 0)
            var remaining = stamp.size
            while remaining > 0 {
                guard let chunk = try input.read(upToCount: Int(min(remaining, 65_536))), !chunk.isEmpty else {
                    throw RetainedDraftFailure.writeFailed
                }
                try LocalStateFile.writeAll(chunk, to: target)
                remaining -= Int64(chunk.count)
            }
        }
        defer { unlinkat(directory, staging, 0) }
        guard let copy = try openRegular(staging) else { throw RetainedDraftFailure.writeFailed }
        defer { close(copy.0) }
        guard copy.1.isPrivate, copy.1.size == stamp.size, try equalBytes(source, copy.0, size: stamp.size),
              try Self.stamp(source) == stamp else { throw RetainedDraftFailure.writeFailed }
        try requireExpected(sidecar.name, stamp)
        guard renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0,
              fsync(directory) == 0 else { throw RetainedDraftFailure.writeFailed }
    }

    private func equalBytes(_ source: Int32, _ copy: Int32, size: Int64) throws -> Bool {
        guard lseek(source, 0, SEEK_SET) == 0, lseek(copy, 0, SEEK_SET) == 0 else { return false }
        var remaining = size
        while remaining > 0 {
            let length = Int(min(remaining, 65_536))
            let original = try read(source, limit: length)
            guard original.count == length, try read(copy, limit: length) == original else { return false }
            remaining -= Int64(length)
        }
        return true
    }
}
