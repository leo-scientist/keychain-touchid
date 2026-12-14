#!/bin/sh
# Use the new build's checks even when the installed sender predates them.
set -eu
sources=$(cat Sources/keychain_touchid/RootOwned.swift Sources/keychain_touchid/Settings.swift)
swift - "$@" <<EOF
$sources
let args = CommandLine.arguments
let optional = args[2] == "--allow-missing"

do {
    _ = try Settings.load(from: args[1])

    for path in args.dropFirst(optional ? 3 : 2) {
        try RootOwned.system.verifyBuild(at: path, allowMissing: optional)
    }
} catch {
    FileHandle.standardError.write(Data("Cannot verify installation paths: \(error)\n".utf8))
    exit(1)
}
EOF
