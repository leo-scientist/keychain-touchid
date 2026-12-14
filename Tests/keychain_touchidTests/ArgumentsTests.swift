import Testing
@testable import keychain_touchid

private func parse(_ arguments: [String], defaultAccount: String? = "sam") throws -> Command {
    try Arguments.parse(arguments, defaultAccount: defaultAccount)
}

/// Swift compares strings by meaning, so only the bytes show which form a name has.
private func nameBytes(_ command: Command) -> [[UInt8]] {
    switch command {
    case let .get(item, _), let .set(item), let .delete(item):
        [Array(item.service.utf8), Array(item.account.utf8)]
    case let .list(service):
        service.map { [Array($0.utf8)] } ?? []
    case .handover, .receive, .purge:
        []
    }
}

@Suite struct ArgumentsTests {
    private let item = ItemID(service: "op-token", account: "sam")

    @Test func parsesEachCommand() throws {
        #expect(try parse(["get", "op-token", "sam"]) == .get(item, useCache: true))
        #expect(try parse(["set", "op-token", "sam"]) == .set(item))
        #expect(try parse(["delete", "op-token", "sam"]) == .delete(item))
        #expect(try parse(["list"]) == .list(service: nil))
        #expect(try parse(["list", "op-token"]) == .list(service: "op-token"))
        #expect(try parse(["handover"]) == .handover)
        #expect(try parse(["receive"]) == .receive)
        #expect(try parse(["purge"]) == .purge)
    }

    @Test(arguments: [
        ["get", "--no-cache", "op-token", "sam"],
        ["get", "op-token", "--no-cache", "sam"],
        ["get", "op-token", "sam", "--no-cache"],
    ])
    func noCacheOptionIsAcceptedAnywhere(arguments: [String]) throws {
        #expect(try parse(arguments) == .get(item, useCache: false))
    }

    @Test func omittedAccountIsTheDefault() throws {
        #expect(try parse(["get", "op-token"]) == .get(item, useCache: true))
        #expect(try parse(["get", "--no-cache", "op-token"]) == .get(item, useCache: false))
        #expect(try parse(["set", "op-token"]) == .set(item))
        #expect(try parse(["delete", "op-token"]) == .delete(item))
    }

    @Test func omittedAccountWithoutDefaultIsAnError() {
        #expect(throws: UsageError.self) {
            try parse(["get", "op-token"], defaultAccount: nil)
        }
    }

    @Test func defaultAccountFollowsTheNameRules() {
        #expect(throws: UsageError.self) {
            try parse(["get", "op-token"], defaultAccount: "line\nbreak")
        }
    }

    @Test func namesAfterTerminatorMayStartWithDash() throws {
        let expected = Command.get(ItemID(service: "-svc", account: "--no-cache"), useCache: true)

        #expect(try parse(["get", "--", "-svc", "--no-cache"]) == expected)
    }

    @Test(arguments: [
        [],
        ["frobnicate"],
        ["get"],
        ["get", "op-token", "sam", "extra"],
        ["get", "--no-cache"],
        ["set"],
        ["delete"],
        ["list", "a", "b"],
        ["handover", "now"],
        ["handover", "--force"],
        ["receive", "op-token", "sam"],
        ["purge", "--force"],
        ["get", "--cache", "op-token", "sam"],
        ["set", "--no-cache", "op-token", "sam"],
        ["get", "-x", "op-token", "sam"],
    ])
    func rejectsMalformedInvocations(arguments: [String]) {
        #expect(throws: UsageError.self) {
            try parse(arguments)
        }
    }

    @Test(arguments: [
        "",
        "line\nbreak",
        "escape\u{1B}[2J",
        "bidi\u{202E}override",
        "separator\u{2028}",
        String(repeating: "a", count: Arguments.maxNameLength + 1),
        // `x` has no composed form with the accent, so every mark stays a scalar of its own.
        "x" + String(repeating: "\u{0301}", count: Arguments.maxNameLength),
    ])
    func rejectsNamesThatCouldDisguiseThePrompt(name: String) {
        #expect(throws: UsageError.self) {
            try parse(["get", "--", name, "sam"])
        }

        #expect(throws: UsageError.self) {
            try parse(["get", "--", "op-token", name])
        }

        #expect(throws: UsageError.self) {
            try parse(["list", "--", name])
        }
    }

    @Test func acceptsNamesAtTheLengthLimitAndNonASCII() throws {
        let longest = String(repeating: "a", count: Arguments.maxNameLength)

        #expect(
            try parse(["set", longest, "користувач 🙂"])
                == .set(ItemID(service: longest, account: "користувач 🙂")))
    }

    /// The Keychain compares names byte for byte, and a program that starts the tool may pass them decomposed.
    @Test(arguments: [
        ("cafe\u{301}", "caf\u{E9}"),
        ("\u{438}\u{306}\u{456}\u{308}", "\u{439}\u{457}"),
        ("\u{1112}\u{1161}\u{11AB}", "\u{D55C}"),
    ])
    func namesAreComposedHoweverTheyArrive(decomposed: String, composed: String) throws {
        let expected = Array(composed.utf8)

        #expect(nameBytes(try parse(["get", decomposed, decomposed])) == [expected, expected])
        #expect(nameBytes(try parse(["set", composed, composed])) == [expected, expected])
        #expect(nameBytes(try parse(["delete", decomposed], defaultAccount: decomposed)) == [expected, expected])
        #expect(nameBytes(try parse(["list", decomposed])) == [expected])
    }

    @Test func lengthLimitCountsTheComposedName() throws {
        let composed = String(repeating: "\u{439}", count: Arguments.maxNameLength)
        let decomposed = String(repeating: "\u{438}\u{306}", count: Arguments.maxNameLength)

        #expect(nameBytes(try parse(["get", decomposed, "sam"])) == [Array(composed.utf8), bytes("sam")])
    }

    @Test func rejectsServiceInTheCacheNamespace() {
        #expect(throws: UsageError.self) {
            try parse(["set", AuthCache.servicePrefix + "op-token", "sam"])
        }
    }

    @Test func recognisesHelpRequests() {
        #expect(Arguments.isHelpRequest(["help"]))
        #expect(Arguments.isHelpRequest(["-h"]))
        #expect(Arguments.isHelpRequest(["--help", "get"]))
        #expect(!Arguments.isHelpRequest([]))
        #expect(!Arguments.isHelpRequest(["get", "--help", "x"]))
    }

    @Test func recognisesVersionRequests() {
        #expect(Arguments.isVersionRequest(["--version"]))
        #expect(Arguments.isVersionRequest(["version"]))
        #expect(!Arguments.isVersionRequest([]))
        #expect(!Arguments.isVersionRequest(["get", "--version"]))
    }
}

/// Any process running as the user can start `keytap` with any arguments.
@Suite struct ArgumentsRandomInputTests {
    @Test func acceptedNamesCannotDisguiseThePrompt() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let service = random.element(of: [AuthCache.servicePrefix, ""]) + randomName(&random)
            let account = randomName(&random)

            guard let item = try? Arguments.item(service: service, account: account) else {
                continue
            }

            try #require(item == ItemID(service: service, account: account), "seed \(random.seed)")
            try #require(!service.hasPrefix(AuthCache.servicePrefix), "seed \(random.seed)")

            for name in [service, account] {
                try #require(!name.isEmpty && !canDisguise(name), "seed \(random.seed)")
                try #require(name.unicodeScalars.count <= Arguments.maxNameLength, "seed \(random.seed)")
            }
        }
    }

    @Test func anyCommandLineIsParsedOrRefusedWithAMessageThatCannotDisguise() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let arguments = (0..<random.int(in: 0...4)).map { _ in
                random.element(of: ["get", "set", "delete", "list", "--no-cache", "--", "-x", randomName(&random)])
            }

            do {
                _ = try parse(arguments)
            } catch let error as UsageError {
                try #require(!canDisguise(error.message), "seed \(random.seed)")
            }
        }
    }

    private func randomName(_ random: inout RandomInput) -> String {
        random.bool() ? random.safeText(scalars: 0...140) : random.text(upTo: 140)
    }
}
