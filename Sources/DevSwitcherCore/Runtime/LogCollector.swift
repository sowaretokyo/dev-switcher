import Darwin
import Foundation

/// 開発プロセスとは別グループで動き、アプリ終了後もEOFまでログを保存する。
struct LogCollector {
    static let maximumFileBytes = 10 * 1024 * 1024
    let stdout: Int32
    let stderr: Int32
    let process: ChildProcess

    static func appendDiagnostic(_ message: String, files: ServiceLogFiles) async throws {
        let collector = try start(output: files.standardOutput, error: files.standardError, append: true)
        close(collector.stdout)
        let writer = FileHandle(fileDescriptor: collector.stderr, closeOnDealloc: true)
        defer { try? writer.close() }
        guard fcntl(collector.stderr, F_SETNOSIGPIPE, 1) == 0 else {
            throw ProcessSpawnError.logFileUnavailable(path: files.standardError.path)
        }
        try writer.write(contentsOf: Data(("\n[Dev Switcher] " + message + "\n").utf8))
        try writer.close()
        guard let status = await collector.process.waitForExit(timeout: .seconds(5)), status.isSuccess else {
            throw ProcessSpawnError.logFileUnavailable(path: files.standardError.path)
        }
    }

    static func start(output: URL, error: URL, append: Bool) throws -> Self {
        try PrivateFileStorage.prepareDirectory(output.deletingLastPathComponent())
        try PrivateFileStorage.prepareDirectory(error.deletingLastPathComponent())
        let executable = try executableURL()
        var descriptors: [Int32] = []
        defer { for fd in descriptors { close(fd) } }
        let stdoutPipe = try makePipe()
        descriptors += [stdoutPipe.read, stdoutPipe.write]
        let stderrPipe = try makePipe()
        descriptors += [stderrPipe.read, stderrPipe.write]
        let readinessPipe = try makePipe()
        descriptors += [readinessPipe.read, readinessPipe.write]
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // ヘルパーとの固定契約: fd 3/4で出力を回収し、fd 5で準備完了を返す。
        for (source, destination) in [(stdoutPipe.read, Int32(3)), (stderrPipe.read, 4), (readinessPipe.write, 5)] {
            try check(posix_spawn_file_actions_adddup2(&actions, source, destination))
        }
        for fd in 0...2 {
            try check(posix_spawn_file_actions_addopen(&actions, Int32(fd), "/dev/null", O_RDWR, 0))
        }
        var empty = sigset_t(), all = sigset_t()
        sigemptyset(&empty); sigfillset(&all)
        try check(posix_spawnattr_setsigmask(&attributes, &empty))
        try check(posix_spawnattr_setsigdefault(&attributes, &all))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        let arguments = [executable.path, try PrivateFileStorage.canonicalPath(output.deletingLastPathComponent()) + "/" + output.lastPathComponent,
                         try PrivateFileStorage.canonicalPath(error.deletingLastPathComponent()) + "/" + error.lastPathComponent,
                         append ? "append" : "reset", String(maximumFileBytes)]
        var pid: pid_t = 0
        let result = withCStringArray(arguments) { argv in
            withCStringArray(["PATH=/usr/bin:/bin"]) { env in
                posix_spawn(&pid, executable.path, &actions, &attributes, argv, env)
            }
        }
        guard result == 0 else { throw ProcessSpawnError.spawnFailed(errno: result, executable: executable.path) }
        // 終了時だけ回収する。アプリ終了時にはシグナルを送らない。
        let child = ChildProcess(pid: pid, processGroupID: pid)
        defer { Task { _ = await child.waitForExit(timeout: nil); child.release() } }
        close(readinessPipe.write)
        descriptors.removeAll { $0 == readinessPipe.write }
        var pollFD = pollfd(fd: readinessPipe.read, events: Int16(POLLIN), revents: 0)
        var status: Int32 = EIO
        let ready = poll(&pollFD, 1, 5_000)
        guard ready > 0, read(readinessPipe.read, &status, MemoryLayout<Int32>.size) == MemoryLayout<Int32>.size,
              status == 0 else {
            // まだ開発コマンドは起動していない。起動できなかった自前の補助プロセスだけを回収する。
            if child.snapshot.ownsProcessGroup { kill(-pid, SIGKILL) }
            throw ProcessSpawnError.logFileUnavailable(path: output.path)
        }
        // 起動元へ渡す書き込み側だけ、ここでの解放対象から外す。
        descriptors.removeAll { $0 == stdoutPipe.write || $0 == stderrPipe.write }
        return Self(stdout: stdoutPipe.write, stderr: stderrPipe.write, process: child)
    }

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var pair: [Int32] = [-1, -1]
        guard pipe(&pair) == 0 else { throw ProcessSpawnError.pipeCreationFailed(errno: errno) }
        defer { for fd in pair { close(fd) } }
        // dup2の宛先3/4/5と元fdが衝突しないよう、起動前に退避する。
        let readFD = fcntl(pair[0], F_DUPFD_CLOEXEC, 10)
        guard readFD >= 0 else { throw ProcessSpawnError.pipeCreationFailed(errno: errno) }
        let writeFD = fcntl(pair[1], F_DUPFD_CLOEXEC, 10)
        guard writeFD >= 0 else {
            let code = errno
            close(readFD)
            throw ProcessSpawnError.pipeCreationFailed(errno: code)
        }
        return (readFD, writeFD)
    }

    private static func executableURL() throws -> URL {
        guard let current = Bundle(for: LogCollectorBundleAnchor.self).executableURL else {
            throw ProcessSpawnError.logFileUnavailable(path: "DevSwitcherLogWriter")
        }
        let directory = current.deletingLastPathComponent()
        var candidates = [directory.appendingPathComponent("DevSwitcherLogWriter")]
        if let testBundle = current.pathComponents.firstIndex(where: { $0.hasSuffix(".xctest") }) {
            let root = NSString.path(withComponents: Array(current.pathComponents.prefix(testBundle)))
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent("DevSwitcherLogWriter"))
        }
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ProcessSpawnError.spawnFailed(errno: ENOENT, executable: candidates[0].path)
        }
        return found
    }

    private static func check(_ result: Int32) throws {
        guard result == 0 else { throw ProcessSpawnError.attributeSetupFailed(errno: result) }
    }
}

private final class LogCollectorBundleAnchor: NSObject {}
