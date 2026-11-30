import Testing
@testable import keychain_touchid

/// Runs the fuzz target the way libFuzzer would, without its coverage guidance: half the inputs are random bytes,
/// half are valid inputs from the corpus with a few bytes changed, inserted or removed, or a dictionary entry put in.
@Suite struct FuzzTargetTests {
    private static let inputs = 5 * RandomInput.iterations

    @Test func noInputBreaksAParser() throws {
        var random = RandomInput()

        for _ in 0..<Self.inputs {
            let input =
                random.bool() ? random.bytes(upTo: 300) : mutated(random.element(of: FuzzTarget.corpus), &random)
            let violation = FuzzTarget.violation(in: input)

            try #require(violation == nil, "seed \(random.seed): \(violation ?? "")")
        }
    }

    @Test func corpusIsValidForEveryParser() {
        #expect(FuzzTarget.corpus.count == FuzzTarget.parsers.count)

        for input in FuzzTarget.corpus {
            #expect(FuzzTarget.violation(in: input) == nil)
        }
    }

    @Test func entryPointTakesWhatLibFuzzerPasses() {
        #expect(fuzzOneInput(nil, 0) == 0)

        for input in FuzzTarget.corpus {
            #expect(input.withUnsafeBufferPointer { fuzzOneInput($0.baseAddress, $0.count) } == 0)
        }
    }

    private func mutated(_ input: [UInt8], _ random: inout RandomInput) -> [UInt8] {
        (0..<random.int(in: 1...4)).reduce(input) { bytes, _ in
            // The first byte picks the parser; it stays as it is.
            let position = random.int(in: 1...max(1, bytes.count))
            let byte = UInt8.random(in: .min ... .max, using: &random)

            switch random.int(in: 0...3) {
            case 0 where position < bytes.count:
                return bytes.enumerated().map { index, old in index == position ? byte : old }
            case 1:
                return Array(bytes.prefix(position)) + [byte] + Array(bytes.dropFirst(position))
            case 2:
                return Array(bytes.prefix(position)) + random.element(of: FuzzTarget.dictionary)
                    + Array(bytes.dropFirst(position))
            default:
                return Array(bytes.prefix(position)) + Array(bytes.dropFirst(position + 1))
            }
        }
    }
}
