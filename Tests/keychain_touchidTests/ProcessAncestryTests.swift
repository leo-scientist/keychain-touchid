import Darwin
import Testing
@testable import keychain_touchid

@Suite struct ProcessAncestryTests {
    @Test func describesProcessesOfOtherUsers() {
        // launchd belongs to root, like the `login` process that leads a Terminal tab's session.
        #expect(ProcessAncestry.info(of: 1) != nil)
        #expect(ProcessAncestry.info(of: getpid()) != nil)
        #expect(ProcessAncestry.info(of: .max) == nil)
    }

    @Test func chainStartsAtTheGivenProcessAndStopsBeforeLaunchd() throws {
        let chain = ProcessAncestry.chain(from: getpid())
        let own = try #require(chain.first)

        #expect(own.executablePath?.hasPrefix("/") == true)
        #expect(!own.name.isEmpty)
        #expect(chain.count > 1)
        #expect(ProcessAncestry.chain(from: 1).isEmpty)
        #expect(ProcessAncestry.chain(from: .max).isEmpty)
    }

    @Test func readsTheArgumentsOfAProcessOfTheSameUser() {
        let own = ProcessAncestry.arguments(of: getpid())

        #expect(own == CommandLine.arguments)
    }

    @Test func argumentsOfAnotherUsersProcessAreNotDisclosed() {
        #expect(ProcessAncestry.arguments(of: 1).isEmpty)
        #expect(ProcessAncestry.arguments(of: .max).isEmpty)
    }
}

/// The kernel lays the buffer out, but the arguments in it are whatever the process was started with.
@Suite struct ProcArgsRandomInputTests {
    @Test func argumentsAreReadBackAsTheProcessWasStarted() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            // The first argument is never empty here: the layout cannot tell an empty one from the padding.
            let arguments =
                [random.safeText(scalars: 1...20)] + (0..<random.int(in: 0...5)).map { _ in withoutZero(&random) }
            let environment = (0..<random.int(in: 0...3)).map { _ in "NAME=" + withoutZero(&random) }
            let buffer =
                withUnsafeBytes(of: Int32(arguments.count).littleEndian) { Array($0) }
                + bytes("/" + random.safeText(scalars: 1...30)) + Array(repeating: 0, count: random.int(in: 1...8))
                + (arguments + environment).flatMap { bytes($0) + [0] }

            try #require(ProcessAncestry.arguments(fromProcArgs: buffer) == arguments, "seed \(random.seed)")
        }
    }

    @Test func anyBufferGivesAtMostTheArgumentsItAnnounces() throws {
        var random = RandomInput()

        for _ in 0..<RandomInput.iterations {
            let announced = random.element(of: [
                Int32.min, -1, 0, 1, 3, Int32.max, Int32.random(in: 0...8, using: &random),
            ])
            let buffer = withUnsafeBytes(of: announced.littleEndian) { Array($0) } + random.bytes(upTo: 300)
            let arguments = ProcessAncestry.arguments(fromProcArgs: buffer)

            try #require(arguments.count <= max(0, Int(announced)), "seed \(random.seed)")
            try #require(ProcessAncestry.arguments(fromProcArgs: random.bytes(upTo: 4)).isEmpty, "seed \(random.seed)")
        }
    }

    private func withoutZero(_ random: inout RandomInput) -> String {
        String(String.UnicodeScalarView(random.text(upTo: 30).unicodeScalars.filter { $0 != "\0" }))
    }
}
