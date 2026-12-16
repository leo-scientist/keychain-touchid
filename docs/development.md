# Development

Working on the tool itself. For installing it see [installation.md](installation.md).

## Layout

```
Sources/keychain_touchid/      the tool; one file per responsibility, see INDEX.md
Tests/keychain_touchidTests/   one test file per source file, plus TestSupport.swift
Makefile                       build, test, coverage, lint, sign, install, verify, uninstall
keytap.conf.sample             settings file with every setting commented out
completions/_keytap            zsh completion
docs/                          this documentation
.github/                       CI, CodeQL, Gitleaks and Scorecard workflows, Dependabot, issue and pull request templates
.swift-format                  formatter configuration
```

The package has no dependencies. It is one executable target and one test
target.

## Building and testing

```sh
make build    # release binary in .build/release/
make test     # the whole suite
make coverage # the suite with line coverage of Sources/; fails below 80%
make lint     # formatting and style, strict
make format   # fixes what lint reports, in place
make smoke    # runs the built binary: help, version, usage errors
```

CI (`.github/workflows/ci.yml`) runs `make lint`, `make coverage` and
`make smoke` on every push to `main` and every pull request, and sends the
coverage report (`.build/coverage.lcov`) to Codecov for the README badge; a
failed upload does not fail the build. Two more workflows run on the same
events: CodeQL analyses the code and the workflows, and Gitleaks looks for
secrets anywhere in the history. Its container image is pinned by digest,
which Dependabot does not update, so a new version means changing the tag and
the digest in `.github/workflows/gitleaks.yml` by hand.

[`codecov.yml`](../codecov.yml) limits Codecov comments to pull requests
that lower project coverage.

`make build`, and so `make install`, adds `SWIFTFLAGS` to the Swift compiler's
flags and `LDFLAGS` to the linker's, from the command line or the environment.
`LDFLAGS` go to the clang driver that links, so they take their usual form:

```sh
make build SWIFTFLAGS=-sanitize=address
make build LDFLAGS=-Wl,-dead_strip
```

`swift format` comes with the toolchain; `.swift-format` holds the few settings
that differ from its defaults. The formatter has the last word on layout.

`make smoke` checks the entry point and exit codes of the real binary,
including a usage error when the reader of a stderr pipe has exited.
It stays away from the Keychain and the settings file,
so it runs anywhere, CI included. It also checks that the version the binary
prints has an entry in `CHANGELOG.md`. `Tests/completion.zsh` tests completion
with a stubbed `keytap list`, including quoted names and names after `--`.

To run one suite or test, pass the plugin path yourself:

```sh
P="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
swift test -Xswiftc -plugin-path -Xswiftc "$P" --filter CommandsTests
```

Use `make test` rather than `swift test`. With only the Command Line Tools
installed, SwiftPM does not find the Swift Testing macro plugin by itself; the
Makefile passes its location when the directory exists.

The build prints deprecation warnings for a few `SecKeychain…` calls. They are
expected ([keychain.md](keychain.md#why-the-file-based-keychain)).

A development build (`swift build`, `swift run`) is a different program to the
Keychain than the installed one and has no hardened runtime. Do not point it at
real secrets, and never let the Keychain "Always Allow" it.

## Reproducible builds

Two builds of the same sources give the same binary, bit for bit, signature
included, when four things are the same:

- the toolchain (`swift --version`) and the macOS SDK it uses;
- the directory the sources are built in, since the compiler records paths in
  the binary;
- `SWIFTFLAGS` and `LDFLAGS`, if any, including those set in the environment;
- the build's file name, `keytap`, since an ad-hoc signature carries it.

`make build` and `make sign` meet the last one by themselves. To check, build
and sign twice from a clean state and compare:

```sh
make clean sign && shasum -a 256 .build/release/keytap
make clean sign && shasum -a 256 .build/release/keytap
```

This matters beyond auditing: the Keychain trusts a build by its signature, so
rebuilding the installed sources gives the same program, and `make install`
finds nothing to hand over.

## How the code is tested

- **Command flows** (`CommandsTests`, `HandoverTests`) run the real flows over
  fakes for the Keychain store, the authenticator and the successor build. This
  is where the central properties are proven: a refused authentication never
  reaches the Keychain, a missing item never prompts, a reuse does not extend
  the window, a concurrent replacement survives rollback, and a failed
  restoration leaves a recovery copy in the Keychain.
- **Keychain code** (`KeychainStoreTests`, `AuthCacheTests` and the Unicode
  cases in `CommandsTests`) runs against a
  throwaway keychain file created for each test and deleted afterwards. It is
  never added to the user's keychain search list, so a test cannot touch the
  login keychain. Keychain user interaction is switched off for the whole test
  process and never back on, so no test can show a dialog; for the same reason
  no test reads from a keychain it has locked. Such a keychain has no partition
  list, so these tests do not show what happens between different programs on
  the login keychain; that was checked by hand and is recorded in
  [keychain.md](keychain.md#what-another-program-can-do).
- **Pure logic** — argument parsing, input normalisation, settings parsing and
  trust checks, display sanitizing, error-to-exit-code mapping — is tested
  directly.
- **Untrusted input** is also checked with random inputs: names and command
  lines, process names and arguments, the argument buffer the kernel returns,
  reuse-window records, hand-over records and the settings file. Each property
  test (the `…RandomInputTests` suites) runs 2,000 inputs, biased towards
  control, formatting and bidi characters, and checks what must hold for any
  input: nothing that can disguise the dialog gets through, a damaged record is
  refused, a value out of range is never accepted. Every run draws a new seed,
  and a failure reports it; `KEYTAP_TEST_SEED=<seed> make test` replays it.
- **Fuzzing.** `Tests/keychain_touchidTests/FuzzTarget.swift` is a libFuzzer
  entry point (`LLVMFuzzerTestOneInput`) over the same parsers. Apple's Swift
  toolchain cannot link libFuzzer on macOS, and the code depends on macOS-only
  frameworks, so `FuzzTargetTests` runs it instead on every `make test`: 10,000
  inputs, half random bytes and half valid inputs with a few bytes changed,
  without coverage guidance. Swift checks bounds, overflow and exclusive access
  at run time, so what such a defect would cause is a trap, which the fuzz
  target reports like a broken invariant.

What automated tests cannot cover is the authentication dialog, the hidden
prompt and the installation. Those are in the checklist below. The decisions
around them are tested: what counts as a confirmation, and which entry from the
hidden prompt is accepted. Also left to `make smoke` and the checklist:
`Main.swift`, which only wires the parts together; opening the login keychain,
which no test may touch; and failures of system calls that a test cannot
provoke, such as `sysctl` or `fstat` failing.

The tests were checked against deliberate defects: each security check in turn
was broken — a guard removed, a condition inverted, a bound moved by one — and
the suite run. A change to a security check should come with a test that fails
when the check is broken this way.

To run the suite with a controlling terminal, which exercises the other branch
of the session-scope test, run `make test` from a terminal tab.

## Conventions

- Immutable values; new collections instead of mutation, except for local
  accumulation.
- A blank line around every compound statement and before `return`.
- Comments say only what the code cannot: a reason, a contract, a trap. Detail
  lives in these documents, and the code points here.
- Errors are specific types per part (`UsageError`, `InputError`, `StoreError`,
  `AuthenticationError`, `SettingsError`, `HandoverError`); `Failure` maps them
  to exit codes in one place.
- The security rules in [security.md](security.md#rules-for-changing-the-code).
- A change of behaviour gets a line under *Unreleased* in `CHANGELOG.md`.

## Releasing

1. Set `version` in `Main.swift`.
2. In `CHANGELOG.md`, turn *Unreleased* into a section for that version and
   date, and add an empty *Unreleased* above it. `make smoke` fails until the
   two agree.
3. Open a pull request with these changes: `main` takes changes only through
   pull requests whose CI passed.
4. After the merge, tag the merge commit on `main` with the version, signed
   with the maintainer's GPG key
   ([installation.md](installation.md#checking-the-sources)), and push the tag:

   ```sh
   git tag -s <version> -m <version>
   git push origin <version>
   ```

## Acceptance checklist

Run with the installed binary and a test item, here `kt-accept`. Automated tests
do not cover any of this.

### Every read asks

| # | Action | Expected |
| --- | --- | --- |
| A1 | `printf 'value-1' \| keytap set kt-accept "$USER"` | Exit 0; Keychain Access shows the kind `keychain-touchid secret` |
| A2 | `keytap get kt-accept "$USER"`, twice | A dialog each time, naming the item, the requester and the application; prints `value-1` |
| A3 | The same, then Deny | Exit 3, nothing on stdout |
| A4 | In the dialog choose the password instead of Touch ID | Works with the Mac password |
| A5 | `security find-generic-password -s kt-accept -a "$USER" -w` | The macOS password prompt; press Deny; no value |
| A6 | `DYLD_INSERT_LIBRARIES=<a test dylib> keytap get …`; `lldb -p <pid>` | The dylib is not loaded; the debugger cannot attach |
| A7 | `keytap set kt-accept "$USER"` in a terminal, Ctrl+C at the prompt | `stty -a` still shows `echo`; the old value is intact |
| A8 | A 4000-character secret through a pipe, then `get \| wc -c` | The same length |
| A9 | `set` over the existing item, then `get` | The new value; no Mac password prompt |
| A10 | With two secrets stored: change the code, `make update`, then `get` each secret | One `sudo` password and one Touch ID dialog that says both secrets are handed to the new build; afterwards each `get` asks for Touch ID only, never for the Mac password |
| A11 | `security add-generic-password -s kt-foreign -a "$USER" -w x`, then `set`, `get`, `list` on it | `set` refuses with a hint, `get` exits 4, `list` does not show it |
| A12 | `keytap list` | Shows `kt-accept`; no dialog |
| A13 | `keytap delete kt-accept "$USER"`, then `get` | Exit 0, then exit 4 without a dialog |
| A14 | `get` from a script, from an editor's terminal, and from inside `tmux` | The dialog shows the script's name, `running in` the editor, `started by tmux` |
| A15 | `security add-generic-password -D "keychain-touchid secret" -s kt-planted -a "$USER" -w x`, then `printf v \| keytap set kt-planted "$USER"`, then `get` | `set` reports `updated …`; `get` asks for Touch ID only and prints `v` |
| A16 | `security lock-keychain`, then `printf v2 \| keytap set kt-accept "$USER"`; unlock, then `get` | `set` exits 1 saying the keychain is locked; `get` prints the old value |
| A17 | `HOME=/nonexistent keytap list` | The same list as without it |
| A18 | In a new zsh tab: `keytap get <Tab>`, then `keytap get kt-accept <Tab>` | The stored services, then the accounts of `kt-accept`; no dialog |
| A19 | Change the code, `make update`, cancel the Touch ID dialog | `make` says the update was stopped; `/usr/local/bin/keytap.new` is gone; `get` asks for Touch ID only |
| A20 | Change the code, `make update`, press Ctrl+C at the Touch ID dialog, then confirm | Ctrl+C does nothing; the secrets move, the new build is installed, then `make` stops; `make verify` passes; `get` asks for Touch ID only |
| A21 | `make purge`, answer anything but `delete` | `Nothing was removed.`; `keytap list` is unchanged |
| A22 | With only test items stored, one of them `printf v \| keytap set 'kt\tback' "$USER"`: `make purge`, answer `delete` | The list shows `kt\tback` as typed; every item is reported `removed`; `keytap list` prints nothing |
| A23 | `sudo make update` | Refused before anything is built, with a hint to run it without `sudo`; the installed build is untouched |

Afterwards remove the `kt-foreign` test entry in Keychain Access after
checking its account and keychain.

### Reuse window

| # | Action | Expected |
| --- | --- | --- |
| B1 | No settings file; `get` twice | A dialog each time |
| B2 | `cache_seconds = 60`; `get` twice in one tab | The dialog says the terminal may read again for 1 minute; no dialog the second time; a line on stderr about the reuse |
| B3 | Straight away, `get` in another tab | A dialog |
| B4 | `get` after more than 60 seconds | A dialog |
| B5 | `set` a new value, then `get` within the window | A dialog |
| B6 | `get --no-cache` within the window | A dialog |
| B7 | `get` from a process without a terminal (`osascript -e 'do shell script "…"'`) within the window | A dialog |
| B8 | `sudo chown "$USER"` on the settings file, then `get` | Exit 1 with an explanation; `make verify` fails |
| B9 | `policy = biometry`, then `get` | The dialog offers no password |
| B10 | An unknown setting in the file | Exit 1 |
| B11 | `sudo chmod g+w /usr/local/etc`, then `get`; afterwards `sudo chmod g-w /usr/local/etc` | Exit 1 with an explanation, and `make verify` fails, until the permission is taken back |
