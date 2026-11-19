import Darwin
import Foundation
import Testing
@testable import DevSwitcherCore

@Suite("Supabase設定の読み取り保護")
struct SupabaseConfigSecurityTests {
    @Test("環境ファイルへのリンクは内容を読む前に拒否する", arguments: [".env", ".env.local", ".envrc"])
    func refusesEnvironmentLinks(name: String) throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("supabase/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let forbidden = root.appendingPathComponent(name)
        // 内容を持たないFIFO。読み込みへ進めば正規の禁止エラーにはならない。
        #expect(mkfifo(forbidden.path, 0o600) == 0)
        let link = root.appendingPathComponent("intermediate")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: forbidden)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: link)
        do {
            _ = try SupabaseConfigFile.projectID(inConfigDirectory: root)
            Issue.record("禁止ファイルを受け付けた")
        } catch let SupabaseConfigError.unreadable(_, reason) {
            #expect(reason.contains("環境設定ファイル"))
        }
    }

    @Test("通常の設定ファイルへのリンクは利用できる")
    func acceptsOrdinaryLinkedConfiguration() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("supabase/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = root.appendingPathComponent("shared.toml")
        try Data("project_id = \"demo\"".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        #expect(try SupabaseConfigFile.projectID(inConfigDirectory: root).rawValue == "demo")
    }

    @Test("FIFOを待たずに通常ファイル以外を拒否する")
    func refusesFIFO() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("supabase/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(mkfifo(config.path, 0o600) == 0)
        #expect(throws: SupabaseConfigError.self) { _ = try SupabaseConfigFile.projectID(inConfigDirectory: root) }
    }
}
