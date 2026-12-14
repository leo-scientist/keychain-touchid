import Darwin
import Foundation
import Testing
@testable import keychain_touchid

@Suite struct RootOwnedTests {
    @Test func acceptsWhatOnlyTheOwnerCanChange() {
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o644, type: S_IFREG) == nil)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o600, type: S_IFREG) == nil)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o444, type: S_IFREG) == nil)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o755, type: S_IFREG) == nil)
        #expect(RootOwned.problem(owner: 0, mode: S_IFDIR | 0o755, type: S_IFDIR) == nil)
        #expect(RootOwned.problem(owner: 501, mode: S_IFREG | 0o600, type: S_IFREG, requiredOwner: 501) == nil)
    }

    @Test func reportsWhatIsWrong() {
        #expect(RootOwned.problem(owner: 0, mode: S_IFIFO | 0o644, type: S_IFREG) == .wrongType)
        #expect(RootOwned.problem(owner: 0, mode: S_IFDIR | 0o755, type: S_IFREG) == .wrongType)
        #expect(RootOwned.problem(owner: 501, mode: S_IFREG | 0o644, type: S_IFREG) == .wrongOwner)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o664, type: S_IFREG) == .writableByOthers)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o646, type: S_IFREG) == .writableByOthers)
        #expect(RootOwned.problem(owner: 0, mode: S_IFLNK | 0o755, type: S_IFREG) == .wrongType)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o755, type: S_IFDIR) == .wrongType)
        #expect(RootOwned.problem(owner: 501, mode: S_IFREG | 0o755, type: S_IFREG) == .wrongOwner)
        #expect(RootOwned.problem(owner: 0, mode: S_IFREG | 0o775, type: S_IFREG) == .writableByOthers)
        #expect(RootOwned.problem(owner: 0, mode: S_IFDIR | 0o757, type: S_IFDIR) == .writableByOthers)
    }
}

@Suite struct TrustedPathTests {
    private let directory: URL
    private let path: String

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = directory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        path = nested.appendingPathComponent("file").path
    }

    private func grant(_ permission: String, on target: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "everyone allow \(permission)", target]
        try process.run()
        process.waitUntilExit()

        try #require(process.terminationStatus == 0)
    }

    @Test func aWritableAncestorInvalidatesBothPathsEvenWithAMissingConfig() throws {
        defer { try? FileManager.default.removeItem(at: directory) }

        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: directory.path)

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }

        try Data().write(to: URL(fileURLWithPath: path))

        #expect(throws: HandoverError.self) {
            try InstalledSuccessor(path: path, trust: .temporary()).verify()
        }
    }

    @Test func anACLMayGrantReadButNotWrite() throws {
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data().write(to: URL(fileURLWithPath: path))
        try grant("read", on: path)

        #expect(try Settings.load(from: path, trust: .temporary()) == .defaults)

        try grant("write", on: path)

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }

        #expect(throws: HandoverError.self) {
            try InstalledSuccessor(path: path, trust: .temporary()).verify()
        }
    }

    @Test func anAncestorACLCannotGrantRemoval() throws {
        defer { try? FileManager.default.removeItem(at: directory) }

        try grant("delete_child", on: directory.path)

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }
    }
}
