import Darwin
import Foundation
import Testing
@testable import DevSwitcherCore

@Suite("ログ収集プロセスの接続")
struct LogCollectorTests {
    @Test("実際の起動経路でもログのsymlinkを辿らず、コマンドを起動しない")
    func rejectsLinkedOutputBeforeStarting() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("private.txt")
        try Data("keep".utf8).write(to: original)
        let linked = directory.appendingPathComponent("out.log")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: original)
        #expect(throws: ProcessSpawnError.self) {
            _ = try ProcessRunner.spawn(
                ResolvedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/touch"),
                                arguments: ["must-not-exist"], workingDirectory: directory),
                environment: [:], output: .files(standardOutput: linked, standardError: directory.appendingPathComponent("err.log")))
        }
        #expect(try String(contentsOf: original, encoding: .utf8) == "keep")
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("must-not-exist").path))
    }

    @Test("本番の10 MiB境界を超えても開発コマンドが成功し、末尾を保存する")
    func preservesLatestOutputAtProductionLimit() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("out.log")
        let spawned = try ProcessRunner.spawn(
            ResolvedCommand(executableURL: URL(fileURLWithPath: "/bin/sh"),
                            arguments: ["-c", "/usr/bin/head -c 22020096 /dev/zero; printf AUDIT_END"], workingDirectory: directory),
            environment: ["PATH": "/usr/bin:/bin"],
            output: .files(standardOutput: output, standardError: directory.appendingPathComponent("err.log")))
        let child = ChildProcess(pid: spawned.pid, processGroupID: spawned.processGroupID)
        defer { if child.snapshot.ownsProcessGroup { kill(-spawned.processGroupID, SIGKILL) }; child.release() }
        #expect(await child.waitForExit(timeout: .seconds(10)) == .exited(code: 0))
        let collector = try #require(spawned.logCollector)
        #expect(await collector.waitForExit(timeout: .seconds(5)) == .exited(code: 0))
        let current = try Data(contentsOf: output)
        #expect(current.suffix(9) == Data("AUDIT_END".utf8))
        #expect(current.count <= LogCollector.maximumFileBytes)
        #expect(try Data(contentsOf: output.appendingPathExtension("1")).count == LogCollector.maximumFileBytes)
    }
}
