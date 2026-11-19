@testable import DevSwitcherCore
import Darwin
import Foundation
import Synchronization
import Testing

@Suite("ログファイルの追尾")
struct LogFileTailTests {
    @Test("ローテーション後も未読の旧世代と新世代を重複なく追尾する")
    func followsRotation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try makeLogFiles(in: directory)
        let recorder = BatchRecorder()
        let tail = try makeTail(files: files, recorder: recorder)
        defer { tail.cancel() }
        try Data("first\n".utf8).write(to: files.standardOutput)
        tail.drain()
        let writer = try FileHandle(forWritingTo: files.standardOutput)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("old-tail\n".utf8))
        try writer.close()
        try withRotationLock(for: files.standardOutput) {
            try FileManager.default.moveItem(at: files.standardOutput, to: files.standardOutput.appendingPathExtension("1"))
            try Data("new\n".utf8).write(to: files.standardOutput)
        }
        tail.drain()
        tail.drain()
        #expect(recorder.received.flatMap { $0 }.map(\.text) == ["first", "old-tail", "new"])
    }

    @Test("追尾より速い世代交代は欠落を明示し、保持されている末尾へ進む")
    func reportsSkippedGeneration() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try makeLogFiles(in: directory)
        let recorder = BatchRecorder()
        let tail = try makeTail(files: files, recorder: recorder)
        defer { tail.cancel() }
        try Data("first\n".utf8).write(to: files.standardOutput)
        tail.drain()
        try withRotationLock(for: files.standardOutput) {
            // 元inodeの再利用を避けるため、このテスト内だけ別名で残す。
            try FileManager.default.moveItem(at: files.standardOutput, to: directory.appendingPathComponent("retired"))
            try Data("previous\n".utf8).write(to: files.standardOutput.appendingPathExtension("1"))
            try Data("latest\n".utf8).write(to: files.standardOutput)
        }
        tail.drain()
        let lines = recorder.received.flatMap { $0 }.map(\.text)
        #expect(lines == ["first", "保存上限を超えた古いログは削除されました。", "previous", "latest"])
    }

    @Test("ローテーション途中に追尾を開始しても、排他解除後に旧世代と新世代を読める")
    func initializationWaitsForRotation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try makeLogFiles(in: directory)
        try Data("previous\n".utf8).write(to: files.standardOutput)
        let recorder = BatchRecorder()
        let result = Mutex<Result<LogFileTail, any Error>?>(nil)
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var completedDuringRotation = false
        try withRotationLock(for: files.standardOutput) {
            try FileManager.default.moveItem(at: files.standardOutput, to: files.standardOutput.appendingPathExtension("1"))
            DispatchQueue.global().async {
                started.signal()
                let outcome = Result { try makeTail(files: files, recorder: recorder) }
                result.withLock { $0 = outcome }
                finished.signal()
            }
            #expect(started.wait(timeout: .now() + 2) == .success)
            // 現行ファイルが無い間に失敗せず、writerの排他解除を待つ。
            completedDuringRotation = finished.wait(timeout: .now() + .milliseconds(100)) == .success
            try Data("latest\n".utf8).write(to: files.standardOutput)
        }
        #expect(!completedDuringRotation)
        if !completedDuringRotation {
            try #require(finished.wait(timeout: .now() + 2) == .success)
        }
        let outcome = try #require(result.withLock { $0 })
        let tail = try outcome.get()
        defer { tail.cancel() }
        tail.drain()
        #expect(recorder.received.flatMap { $0 }.map(\.text) == ["previous", "latest"])
    }

    @Test("大量の未読ログも分割して通知し、末尾まで読み切る", arguments: [false, true])
    func batchesUnreadLogsWhenFinishing(cancel: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try makeLogFiles(in: directory)
        let recorder = BatchRecorder()
        let tail = try makeTail(files: files, recorder: recorder)
        defer { tail.cancel() }

        // 空の状態で追尾を開始し、次の定期読み取りより先に終了時の読み切りを行う。
        tail.drain()
        let output = (0..<600).map { paddedLine("out-\($0)") }
        let errors = (0..<600).map { paddedLine("err-\($0)") }
        try Data((output.joined(separator: "\n") + "\nlast-out").utf8)
            .write(to: files.standardOutput)
        try Data((errors.joined(separator: "\n") + "\nlast-err").utf8)
            .write(to: files.standardError)

        if cancel {
            tail.cancel()
        } else {
            tail.drain()
        }

        let received = recorder.received
        let lines = received.flatMap { $0 }
        #expect(received.count > 1)
        #expect(received.allSatisfy { batch in
            batch.reduce(0) { $0 + $1.text.utf8.count } <= 256 * 1024
        })
        #expect(lines.filter { $0.stream == .stdout }.map(\.text) == output + ["last-out"])
        #expect(lines.filter { $0.stream == .stderr }.map(\.text) == errors + ["last-err"])
        #expect(lines.map(\.id) == (0..<lines.count).map { UInt64($0) })
    }

    @Test("読み切り後は追記を受け取り、追尾停止後は再度読み切っても通知しない")
    func doesNotReadAfterCancellation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try makeLogFiles(in: directory)
        let recorder = BatchRecorder()
        let tail = try makeTail(files: files, recorder: recorder)
        defer { tail.cancel() }
        let writer = try FileHandle(forWritingTo: files.standardOutput)
        defer { try? writer.close() }

        try writer.write(contentsOf: Data("before".utf8))
        tail.drain()
        tail.drain()
        #expect(recorder.received.flatMap { $0 }.map(\.text) == ["before"])

        try writer.write(contentsOf: Data("after\npartial".utf8))
        tail.cancel()
        #expect(recorder.received.flatMap { $0 }.map(\.text) == ["before", "after", "partial"])

        try writer.write(contentsOf: Data("must-not-appear\n".utf8))
        tail.cancel()
        tail.drain()
        #expect(recorder.received.flatMap { $0 }.map(\.text) == ["before", "after", "partial"])
    }

    private func makeLogFiles(in directory: URL) throws -> ServiceLogFiles {
        let files = ServiceLogFiles(directory: directory, serviceID: UUID())
        try Data().write(to: files.standardOutput)
        try Data().write(to: files.standardError)
        for url in [files.standardOutput, files.standardError] {
            try Data().write(to: url.appendingPathExtension("lock"))
        }
        return files
    }

    /// 本番のwriterと同じ排他契約で、renameと現行ファイルの再作成をまとめる。
    private func withRotationLock(for url: URL, _ body: () throws -> Void) throws {
        let fd = open(url.appendingPathExtension("lock").path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        defer { flock(fd, LOCK_UN) }
        try body()
    }

    private func makeTail(
        files: ServiceLogFiles,
        recorder: BatchRecorder
    ) throws -> LogFileTail {
        try LogFileTail(
            files: [
                (files.standardOutput, .stdout),
                (files.standardError, .stderr),
            ],
            label: UUID().uuidString,
            interval: .seconds(60),
            onBatch: { recorder.append($0) },
            onFailure: { Issue.record("ログの読み取りに失敗: \($0)") }
        )
    }

    /// 改行込みで1024 bytesとし、256 KiBの読み取り境界をまたぐ未読量を作る。
    private func paddedLine(_ prefix: String) -> String {
        prefix + String(repeating: "x", count: 1023 - prefix.utf8.count)
    }

    private final class BatchRecorder: Sendable {
        private let batches = Mutex<[[LogLine]]>([])

        var received: [[LogLine]] { batches.withLock { $0 } }

        func append(_ batch: [LogLine]) {
            batches.withLock { $0.append(batch) }
        }
    }
}
