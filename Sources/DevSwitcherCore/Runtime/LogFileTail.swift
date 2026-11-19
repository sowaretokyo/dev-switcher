import Darwin
import Foundation

public struct ServiceLogFiles: Equatable, Sendable {
    public let standardOutput: URL
    public let standardError: URL

    public init(directory: URL, serviceID: UUID) {
        standardOutput = directory
            .appendingPathComponent("\(serviceID.uuidString)-stdout.log", isDirectory: false)
        standardError = directory
            .appendingPathComponent("\(serviceID.uuidString)-stderr.log", isDirectory: false)
    }
}

enum LogFileReadError: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable(path: String, code: Int32)
    case notRegularFile(path: String)
    case collectorFailed(path: String)

    var description: String {
        switch self {
        case let .unreadable(path, code):
            L10n.text("ログファイルを読み取れません（\(path) / errno \(code): \(CStringDecoding.errorMessage(code))）。")
        case let .collectorFailed(path):
            L10n.text("ログの保存処理に失敗しました（\(path)）。プロセスの状態を確認してください。")
        case let .notRegularFile(path):
            L10n.text("ログの保存先が通常のファイルではありません（\(path)）。")
        }
    }
}

/// 改行のない出力でメモリを無制限に使わないよう、一定長でも行を確定する。
struct LineAssembler {
    static let maxLineLength = 8192

    private var buffer: [UInt8] = []

    mutating func append(_ bytes: [UInt8]) -> [[UInt8]] {
        buffer.append(contentsOf: bytes)
        var lines: [[UInt8]] = []
        var lineStart = buffer.startIndex
        var index = buffer.startIndex
        while index < buffer.endIndex {
            if buffer[index] == UInt8(ascii: "\n") {
                lines.append(Array(buffer[lineStart..<index]))
                index += 1
                lineStart = index
            } else if index - lineStart >= LineAssembler.maxLineLength {
                lines.append(Array(buffer[lineStart...index]))
                index += 1
                lineStart = index
            } else {
                index += 1
            }
        }
        buffer = Array(buffer[lineStart...])
        return lines
    }

    mutating func flush() -> [UInt8]? {
        guard !buffer.isEmpty else { return nil }
        let remainder = buffer
        buffer = []
        return remainder
    }
}

/// 世代ごとにinodeと読み取り位置を記録する。ローテーションと共有ロックで排他し、
/// バッチ間はfdを閉じるため、削除済み世代がディスクを占有し続けない。
final class LogFileTail: @unchecked Sendable {
    typealias BatchHandler = @Sendable ([LogLine]) -> Void
    private static let maxBytesPerBatch = 256 * 1024

    private struct Source {
        let url: URL
        let stream: LogLine.Stream
        var inode: ino_t?
        var device: dev_t?
        var offset: off_t = 0
        var assembler = LineAssembler()
        var failed = false
        var collectorFailureReported = false
    }

    private let queue: DispatchQueue
    private let onBatch: BatchHandler
    private let onFailure: @Sendable (LogFileReadError) -> Void
    private var sources: [Source]
    private var timer: DispatchSourceTimer?
    private var nextID: UInt64 = 0
    private var isCancelled = false

    init(
        files: [(url: URL, stream: LogLine.Stream)], label: String,
        interval: Duration = .milliseconds(40),
        onBatch: @escaping BatchHandler,
        onFailure: @escaping @Sendable (LogFileReadError) -> Void
    ) throws {
        queue = DispatchQueue(label: "jp.devswitcher.log.\(label)")
        self.onBatch = onBatch
        self.onFailure = onFailure
        sources = files.map { Source(url: $0.url, stream: $0.stream) }
        for file in files {
            let lockFD = try Self.acquireSharedLock(for: file.url)
            defer { Self.releaseSharedLock(lockFD) }
            let fd = try Self.openRegular(file.url)
            close(fd)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval.seconds)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.readBatch()
        }
        self.timer = timer
        timer.resume()
    }

    deinit { timer?.cancel() }

    func drain() {
        queue.sync {
            guard !isCancelled else { return }
            readToEnd()
        }
    }

    func cancel() {
        queue.sync {
            guard !isCancelled else { return }
            isCancelled = true
            readToEnd()
            timer?.cancel()
            timer = nil
        }
    }

    private func readToEnd() {
        // 保存量は有限でも実行中の出力は続く。終了処理を無期限に占有しない。
        let deadline = ContinuousClock.now + .seconds(2)
        while readBatch() {
            if ContinuousClock.now >= deadline {
                // 読み切れなかったことを通知し、未読分を黙って破棄しない。
                onFailure(.unreadable(path: sources.map { $0.url.path }.joined(separator: ", "), code: ETIMEDOUT))
                break
            }
        }
        var lines: [LogLine] = []
        for index in sources.indices {
            if let remainder = sources[index].assembler.flush() {
                lines.append(makeLine(bytes: remainder, stream: sources[index].stream))
            }
        }
        if !lines.isEmpty { onBatch(lines) }
    }

    @discardableResult
    private func readBatch() -> Bool {
        var lines: [LogLine] = []
        var pending = false
        for index in sources.indices where !sources[index].failed {
            do {
                // 両ストリームに同量の読み取り枠を配る。
                let more = try readSource(index, budget: Self.maxBytesPerBatch / max(1, sources.count), into: &lines)
                pending = pending || more
            } catch let error as LogFileReadError {
                sources[index].failed = true
                onFailure(error)
            } catch {
                preconditionFailure("Unexpected log read error: \(error)")
            }
        }
        if !lines.isEmpty { onBatch(lines) }
        return pending
    }

    private func readSource(_ index: Int, budget: Int, into lines: inout [LogLine]) throws -> Bool {
        var source = sources[index]
        defer { sources[index] = source }
        let lockFD = try Self.acquireSharedLock(for: source.url)
        defer { Self.releaseSharedLock(lockFD) }
        if !source.collectorFailureReported, let fd = try Self.openOptional(source.url.appendingPathExtension("error")) {
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw LogFileReadError.unreadable(path: source.url.path, code: errno) }
            if info.st_size > 0 {
                source.collectorFailureReported = true
                onFailure(.collectorFailed(path: source.url.path))
            }
        }
        var files: [(Int32, stat)] = []
        defer { for (fd, _) in files { close(fd) } }
        for url in [source.url.appendingPathExtension("1"), source.url] {
            let fd: Int32
            if url == source.url { fd = try Self.openRegular(url) }
            else { guard let previous = try Self.openOptional(url) else { continue }; fd = previous }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                close(fd)
                throw LogFileReadError.unreadable(path: url.path, code: errno)
            }
            files.append((fd, info))
        }
        let matching = files.firstIndex { $0.1.st_ino == source.inode && $0.1.st_dev == source.device }
        if source.inode != nil && matching == nil {
            source.assembler = LineAssembler()
            lines.append(makeLine(bytes: Array(L10n.text("保存上限を超えた古いログは削除されました。").utf8), stream: source.stream))
        }
        var remaining = budget
        for position in (matching ?? 0)..<files.count {
            let (fd, info) = files[position]
            if source.inode != info.st_ino || source.device != info.st_dev {
                source.inode = info.st_ino; source.device = info.st_dev; source.offset = 0
            } else if source.offset > info.st_size {
                source.offset = 0
                source.assembler = LineAssembler()
            }
            guard lseek(fd, source.offset, SEEK_SET) >= 0 else {
                throw LogFileReadError.unreadable(path: source.url.path, code: errno)
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while remaining > 0 {
                let count = read(fd, &buffer, min(buffer.count, remaining))
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw LogFileReadError.unreadable(path: source.url.path, code: errno) }
                if count == 0 { break }
                source.offset += off_t(count); remaining -= count
                for bytes in source.assembler.append(Array(buffer.prefix(count))) {
                    lines.append(makeLine(bytes: bytes, stream: source.stream))
                }
            }
            if remaining == 0 { return true }
        }
        return false
    }

    private static func acquireSharedLock(for url: URL) throws -> Int32? {
        let lockURL = url.appendingPathExtension("lock")
        // 旧版が起動した、ローテーションしないログにはlockファイルが無い。
        guard let fd = try openOptional(lockURL) else { return nil }
        var result: Int32
        repeat { result = flock(fd, LOCK_SH) } while result < 0 && errno == EINTR
        guard result == 0 else {
            let code = errno
            close(fd)
            throw LogFileReadError.unreadable(path: lockURL.path, code: code)
        }
        return fd
    }

    private static func releaseSharedLock(_ fd: Int32?) {
        guard let fd else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }

    private static func openOptional(_ url: URL) throws -> Int32? {
        do { return try openRegular(url) }
        catch LogFileReadError.unreadable(_, let code) where code == ENOENT { return nil }
    }

    private static func openRegular(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw LogFileReadError.unreadable(path: url.path, code: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else {
            close(fd)
            throw LogFileReadError.notRegularFile(path: url.path)
        }
        guard fchmod(fd, 0o600) == 0 else {
            let code = errno; close(fd)
            throw LogFileReadError.unreadable(path: url.path, code: code)
        }
        return fd
    }

    private func makeLine(bytes: [UInt8], stream: LogLine.Stream) -> LogLine {
        var slice = bytes[...]
        if slice.last == UInt8(ascii: "\r") { slice = slice.dropLast() }
        let line = LogLine(id: nextID, timestamp: Date(), stream: stream, text: String(decoding: slice, as: UTF8.self))
        nextID += 1
        return line
    }
}
