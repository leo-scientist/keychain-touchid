import Foundation
import Testing
@testable import keychain_touchid

@Suite struct SettingsTests {
    // MARK: parse

    @Test(arguments: ["", "\n\n", "# only a comment\n", "   \n#cache_seconds = 60\n"])
    func nothingSetMeansDefaults(text: String) throws {
        #expect(try Settings.parse(text) == Settings(cacheSeconds: 0, policy: .any))
    }

    @Test func readsBothSettings() throws {
        let text = """
            # reuse for five minutes
            cache_seconds = 300
            policy=biometry   # Touch ID only
            """

        #expect(try Settings.parse(text) == Settings(cacheSeconds: 300, policy: .biometry))
    }

    @Test func readsWindowsLineEndings() throws {
        let text = "# header\r\ncache_seconds = 300\r\npolicy = biometry\r\n"

        #expect(try Settings.parse(text) == Settings(cacheSeconds: 300, policy: .biometry))

        #expect(throws: SettingsError(message: "line 2: unknown setting")) {
            try Settings.parse("# header\r\ncolour = blue\r\n")
        }
    }

    @Test func acceptsTheBoundsOfTheCacheWindow() throws {
        #expect(try Settings.parse("cache_seconds = 0").cacheSeconds == 0)
        #expect(try Settings.parse("cache_seconds = 86400").cacheSeconds == 86_400)
        #expect(try Settings.parse("policy = any").policy == .any)
    }

    @Test(arguments: [
        "cache_seconds = 86401",
        "cache_seconds = -1",
        "cache_seconds = 1.5",
        "cache_seconds = ten",
        "cache_seconds =",
        "policy = Any",
        "policy = password",
        "policy",
        "timeout = 5",
        "cache_seconds = 10\ncache_seconds = 20",
        "= 5",
    ])
    func rejectsInvalidContent(text: String) {
        #expect(throws: SettingsError.self) {
            try Settings.parse(text)
        }
    }

    @Test func errorNamesTheLine() {
        #expect(throws: SettingsError(message: "line 3: unknown setting")) {
            try Settings.parse("# header\n\ncolour = blue\n")
        }
    }

    // MARK: load

    @Test func missingFileMeansDefaults() throws {
        #expect(try Settings.load(from: temporaryPath(), trust: .temporary()) == .defaults)
    }

    @Test func loadsAFileOwnedByTheRequiredUser() throws {
        let path = try writeSettings("cache_seconds = 120\n", permissions: 0o644)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        #expect(try Settings.load(from: path, trust: .temporary()).cacheSeconds == 120)
    }

    @Test func emptyFileMeansDefaults() throws {
        let path = try writeSettings("", permissions: 0o644)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        #expect(try Settings.load(from: path, trust: .temporary()) == .defaults)
    }

    @Test func refusesAnOversizedFile() throws {
        let path = try writeSettings(String(repeating: "# padding\n", count: 10_000), permissions: 0o644)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }
    }

    @Test func refusesAFileOwnedBySomeoneElse() throws {
        let path = try writeSettings("cache_seconds = 120\n", permissions: 0o644)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        let trust = RootOwned(root: (path as NSString).deletingLastPathComponent, owner: getuid() + 1)
        let error = try #require(throws: SettingsError.self) {
            try Settings.load(from: path, trust: trust)
        }

        #expect(error.message.hasPrefix("\(path) must be owned"))
    }

    @Test func refusesAFileOthersCanWrite() throws {
        let path = try writeSettings("cache_seconds = 120\n", permissions: 0o666)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }
    }

    @Test func refusesASymbolicLink() throws {
        let target = try writeSettings("cache_seconds = 120\n", permissions: 0o644)
        let link = temporaryPath()
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(atPath: target)
        }

        #expect(throws: SettingsError.self) {
            try Settings.load(from: link, trust: .temporary())
        }
    }

    @Test func opensSettingsWithoutBlocking() throws {
        let path = try writeSettings("", permissions: 0o600)

        defer { try? FileManager.default.removeItem(atPath: path) }

        let file = try #require(try RootOwned.temporary().openFile(at: path))
        let flags = fcntl(file.fileDescriptor, F_GETFL)
        try #require(flags != -1)
        #expect(flags & O_NONBLOCK != 0)
    }

    @Test func rejectsAFIFO() throws {
        let path = temporaryPath()
        try #require(mkfifo(path, 0o600) == 0)

        defer { try? FileManager.default.removeItem(atPath: path) }

        // Keep both ends open so a missing O_NONBLOCK cannot hang the suite.
        let peer = open(path, O_RDWR | O_NONBLOCK)
        try #require(peer >= 0)

        defer { close(peer) }

        #expect(throws: SettingsError(message: "\(path) is not a regular file")) {
            try Settings.load(from: path, trust: .temporary())
        }
    }

    @Test func refusesInvalidContentInsteadOfFallingBack() throws {
        let path = try writeSettings("cache_seconds = forever\n", permissions: 0o644)

        defer {
            try? FileManager.default.removeItem(atPath: path)
        }

        #expect(throws: SettingsError.self) {
            try Settings.load(from: path, trust: .temporary())
        }
    }

    // MARK: the directory

    /// Whoever can write the directory can remove the file, so the defaults must not come back that way.
    @Test(arguments: [0o775, 0o757])
    func refusesADirectoryOthersCanWriteWhetherOrNotTheFileExists(permissions: Int) throws {
        let directory = try makeDirectory(permissions: permissions)
        let path = directory + "/keytap.conf"
        let refusal = SettingsError(
            message: "\(directory) must be owned by user id \(getuid()) "
                + "and not writable by group or others")

        defer {
            try? FileManager.default.removeItem(atPath: directory)
        }

        #expect(throws: refusal) {
            try Settings.load(from: path, trust: .temporary())
        }

        try Data("cache_seconds = 120\n".utf8).write(to: URL(fileURLWithPath: path))

        #expect(throws: refusal) {
            try Settings.load(from: path, trust: .temporary())
        }
    }

    @Test func refusesADirectoryOwnedBySomeoneElseEvenWithoutAFile() {
        #expect(throws: SettingsError.self) {
            try Settings.load(from: temporaryPath(), trust: .temporary(owner: getuid() + 1))
        }
    }

    @Test func refusesASymbolicLinkInPlaceOfTheDirectory() throws {
        let directory = try makeDirectory(permissions: 0o755)
        let link = temporaryPath()
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory)

        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(atPath: directory)
        }

        #expect(try Settings.load(from: directory + "/keytap.conf", trust: .temporary()) == .defaults)

        #expect(throws: SettingsError.self) {
            try Settings.load(from: link + "/keytap.conf", trust: .temporary())
        }
    }

    @Test func missingDirectoryMeansDefaults() throws {
        #expect(try Settings.load(from: temporaryPath() + "/keytap.conf", trust: .temporary()) == .defaults)
    }

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-touchid-test-\(UUID().uuidString).conf").path
    }

    private func makeDirectory(permissions: Int) throws -> String {
        let path = temporaryPath()
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)

        return path
    }

    private func writeSettings(_ text: String, permissions: Int) throws -> String {
        let path = temporaryPath()
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)

        return path
    }
}

@Suite struct SettingsRandomInputTests {
    @Test func anyTextIsRefusedOrGivesValuesInRange() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let text = (0..<random.int(in: 0...30)).map { _ in randomToken(&random) }.joined()

            do {
                let settings = try Settings.parse(text)

                try #require((0...Settings.maxCacheSeconds).contains(settings.cacheSeconds), "seed \(random.seed)")
            } catch is SettingsError {
                continue
            }
        }
    }

    @Test func validSettingsAreReadBackWhateverTheLayout() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let expected = Settings(
                cacheSeconds: random.int(in: 0...Settings.maxCacheSeconds),
                policy: random.element(of: [.any, .biometry])
            )
            let lines = [
                "cache_seconds\(space(&random))=\(space(&random))\(expected.cacheSeconds)",
                "policy\(space(&random))=\(space(&random))\(expected.policy.rawValue)",
            ].map { $0 + (random.bool() ? "" : " # \(random.safeText(scalars: 0...20))") }
            let filler = (0..<random.int(in: 0...3)).map { _ in random.element(of: ["", "   ", "# a comment"]) }
            let text = (random.bool() ? lines : Array(lines.reversed())) + filler

            try #require(try Settings.parse(text.joined(separator: "\n")) == expected, "seed \(random.seed)")
        }
    }

    private func randomToken(_ random: inout RandomInput) -> String {
        random.element(of: [
            "cache_seconds", "policy", "any", "biometry", "=", " ", "\t", "\n", "\r\n", "#", "-", "+",
            String(random.int(in: Int.min...Int.max)), "99999999999999999999", random.text(upTo: 8),
        ])
    }

    private func space(_ random: inout RandomInput) -> String {
        random.element(of: ["", " ", "\t", "  "])
    }
}
