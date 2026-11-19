import Darwin
import Foundation

/// アプリ所有の保存先だけに適用する。リンク・別ユーザー所有物は変更しない。
enum PrivateFileStorage {
    static func canonicalPath(_ url: URL) throws -> String {
        guard let path = realpath(url.path, nil) else { throw failure(url) }
        defer { free(path) }
        return String(cString: path)
    }

    static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure(url) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              fchmod(fd, 0o700) == 0 else { throw failure(url) }
    }

    static func protectExistingFile(_ url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSFilePathErrorKey: url.path])
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              fchmod(fd, 0o600) == 0 else {
            throw failure(url)
        }
    }

    static func protectExistingFiles(in directory: URL) throws {
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            do {
                try protectExistingFile(url)
            } catch let error as NSError {
                // 列挙後にローテーションで消えた世代だけは対象から外す。
                // 権限不足や不正な保存先はそのまま起動元へ返す。
                if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { continue }
                throw error
            }
        }
    }

    private static func failure(_ url: URL) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                userInfo: [NSFilePathErrorKey: url.path])
    }
}
