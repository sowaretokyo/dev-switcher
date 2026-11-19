import Darwin
import Foundation
import Testing
@testable import DevSwitcherCore

@Suite("ローカル保存の保護")
struct PrivateFileStorageTests {
    @Test("新規・既存の保存先を所有者だけが読める権限にする")
    func restrictsPermissions() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let file = directory.appendingPathComponent("old.log")
        try Data("private".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try PrivateFileStorage.prepareDirectory(directory)
        try PrivateFileStorage.protectExistingFiles(in: directory)
        #expect(try permissions(directory) == 0o700)
        #expect(try permissions(file) == 0o600)
        #expect(try String(contentsOf: file, encoding: .utf8) == "private")
        // 権限保護の処理が、削除済みの世代を空ファイルとして再作成しない。
        let removed = directory.appendingPathComponent("old.log.1")
        #expect(throws: (any Error).self) { try PrivateFileStorage.protectExistingFile(removed) }
        #expect(!FileManager.default.fileExists(atPath: removed.path))
    }

    @Test("ログのsymlinkとhardlinkを拒否し、参照先を変更しない", arguments: [false, true])
    func refusesLinkedLogs(hardLink: Bool) throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.txt")
        let linked = root.appendingPathComponent("linked.log")
        try Data("keep".utf8).write(to: original)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: original.path)
        if hardLink { try FileManager.default.linkItem(at: original, to: linked) }
        else { try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: original) }
        #expect(throws: (any Error).self) { try PrivateFileStorage.protectExistingFile(linked) }
        #expect(try String(contentsOf: original, encoding: .utf8) == "keep")
        #expect(try permissions(original) == 0o644)
    }

    @Test("保存先ディレクトリのsymlinkを拒否する")
    func refusesLinkedDirectory() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("logs")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: target)
        #expect(throws: (any Error).self) { try PrivateFileStorage.prepareDirectory(linked) }
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? NSNumber).intValue
    }
}
