import Foundation
@testable import keychain_touchid

/// The libFuzzer entry point for everything that parses untrusted bytes. See docs/development.md#how-the-code-is-tested.
///
/// Apple's Swift toolchain cannot link libFuzzer on macOS (`-sanitize=fuzzer` is not supported for the target), and
/// the tool depends on frameworks only macOS has, so it cannot be fuzzed on Linux either. `FuzzTargetTests` runs this
/// entry point instead, on every `make test`: random and mutated inputs, without coverage guidance. OpenSSF
/// Scorecard counts property-based testing as fuzzing for other languages, but recognises Swift only by this symbol.
///
/// Swift checks array bounds, integer overflow and exclusive access at run time, so a defect in these parsers traps
/// instead of corrupting memory; their only unsafe access, reading the argument count of a process, comes after a
/// length check. A trap, or a broken invariant below, is what this target looks for.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzOneInput(_ data: UnsafePointer<UInt8>?, _ size: Int) -> Int32 {
    let bytes = data.map { Array(UnsafeBufferPointer(start: $0, count: size)) } ?? []

    if let violation = FuzzTarget.violation(in: bytes) {
        fatalError(violation)
    }

    return 0
}

enum FuzzTarget {
    /// The first byte picks the parser; the rest is its input.
    static let parsers: [@Sendable ([UInt8]) -> String?] = [
        handoverRecord, settings, processArguments, commandLine, displayText,
    ]

    /// Valid inputs to start mutating from, one per parser.
    static let corpus: [[UInt8]] = [
        [0] + HandoverRecord.encode(bytes("token"), for: ItemID(service: "op-token", account: "sam")),
        [1] + bytes("cache_seconds = 60\npolicy = biometry # Touch ID only\n"),
        [2] + withUnsafeBytes(of: Int32(2).littleEndian) { Array($0) }
            + bytes("/bin/zsh\0\0\0zsh\0script.sh\0PATH=/bin\0"),
        [3] + bytes("get\0--no-cache\0--\0-svc\0sam"),
        [4] + bytes("Terminal \u{202E}txt.exe"),
    ]

    /// What the parsers treat specially, for a mutation to insert whole, as a libFuzzer dictionary would be.
    static let dictionary: [[UInt8]] =
        [
            "\u{2028}", "\u{2029}", "\u{202E}", "\u{2066}", "\u{200B}", "\u{FEFF}", "\u{E0041}", "\u{1B}[", "\n",
            "\r\n",
            "\0", "=", "#", "--", "--no-cache", "cache_seconds", "policy", "biometry", "86400", "86401", "-1",
            "99999999999999999999", AuthCache.servicePrefix, String(repeating: "x", count: Arguments.maxNameLength),
        ].map(bytes) + [[0, 0, 0, 0], [0xFF, 0xFF, 0xFF, 0xFF], [0x7F, 0xFF, 0xFF, 0xFF], [0xC0], [0xF4, 0x90]]

    /// What goes wrong for `bytes`, if anything.
    static func violation(in bytes: [UInt8]) -> String? {
        guard let selector = bytes.first else {
            return nil
        }

        return parsers[Int(selector) % parsers.count](Array(bytes.dropFirst()))
    }

    private static func handoverRecord(_ input: [UInt8]) -> String? {
        do {
            let (item, secret, _) = try HandoverRecord.decode(input)

            guard (try? Arguments.item(service: item.service, account: item.account)) != nil else {
                return "hand-over record accepted names the tool would not store"
            }

            return (1...SecretInput.maxPipedBytes).contains(secret.count) ? nil : "hand-over secret out of bounds"
        } catch is HandoverError {
            return nil
        } catch {
            return "hand-over record failed with \(error)"
        }
    }

    private static func settings(_ input: [UInt8]) -> String? {
        do {
            let settings = try Settings.parse(String(decoding: input, as: UTF8.self))

            return (0...Settings.maxCacheSeconds).contains(settings.cacheSeconds) ? nil : "cache_seconds out of range"
        } catch is SettingsError {
            return nil
        } catch {
            return "settings failed with \(error)"
        }
    }

    private static func processArguments(_ input: [UInt8]) -> String? {
        let arguments = ProcessAncestry.arguments(fromProcArgs: input)

        guard input.count > MemoryLayout<Int32>.size else {
            return arguments.isEmpty ? nil : "arguments read from a buffer without a count"
        }

        let announced = input.prefix(MemoryLayout<Int32>.size).reversed().reduce(Int32(0)) { $0 << 8 | Int32($1) }

        return arguments.count <= max(0, Int(announced)) ? nil : "more arguments than the buffer announces"
    }

    private static func commandLine(_ input: [UInt8]) -> String? {
        let arguments = input.split(separator: 0, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }

        do {
            let shown: [String]

            switch try Arguments.parse(arguments, defaultAccount: "sam") {
            case let .get(item, _), let .set(item), let .delete(item):
                shown = [item.service, item.account]
            case let .list(service):
                shown = service.map { [$0] } ?? []
            case .handover, .receive, .purge:
                shown = []
            }

            return shown.contains(where: canDisguise) ? "a name that can disguise the dialog was accepted" : nil
        } catch let error as UsageError {
            return canDisguise(error.message) ? "a usage message can disguise the terminal" : nil
        } catch {
            return "command line failed with \(error)"
        }
    }

    private static func displayText(_ input: [UInt8]) -> String? {
        let maxLength = 64
        let shown = DisplayText.sanitized(String(decoding: input, as: UTF8.self), maxLength: maxLength)

        guard !canDisguise(shown) else {
            return "sanitized text can disguise the dialog"
        }

        return shown.unicodeScalars.count <= maxLength + 1 ? nil : "sanitized text is too long"
    }
}
