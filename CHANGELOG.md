# Changelog

Notable changes, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
versions follow [Semantic Versioning](https://semver.org/). `keytap --version` prints the installed one.

## [Unreleased]

### Changed

- Codecov comments on pull requests only when project coverage drops.

### Security

- The Scorecard workflow grants no permissions by default. Its analysis
  job keeps the permissions it needs to publish results.

## [0.3.0] - 2026-12-14

**Upgrading from 0.2.1.** Avoid `set`, `delete` and `make purge` while
`make update` runs. The installed build sends the secrets. Version `0.2.1`
does not create recovery copies or lock out concurrent writes. These
protections apply when updating **from** `0.3.0` or later. See the
[update guide](docs/installation.md#updating).

### Added

- `keytap purge` lists the stored secrets by name and asks you to type
  `delete` before removing them. `make purge` now runs this command.
- Recipes for reading a secret from Proton Pass with a token stored by keytap, and for one command that every
  project calls in place of a password manager.
- A diagram at the top of the README of what keytap guards against and how a read goes.

### Fixed

- An update checks both builds and settings before hand-over. Live installs
  and uninstalls take an exclusive lock. An unfinished update is left intact.
  Reinstalling an identical binary skips the copy.
- A broken stderr pipe no longer overrides the command's exit code.
- Reads, cache writes and deletion check the item's marker, names and
  generation again in case another process edited them in place.
- The manual recovery example preserves trailing line breaks and handles
  service and account names that start with a dash.
- `set` preserves other writers' changes during input and after removal.
  It reports a failed write after removal even if the Keychain becomes unavailable.
  `set`, `delete` and `purge` stop while the installer holds the lock.
- The installer keeps the staged build if the sender crashes.
  Each recovery copy records the original service in its Keychain comment.
  A retry reports these copies and leaves them intact.
- Rollback respects concurrent deletion of a confirmed item. `purge` skips
  items replaced during confirmation.
- `set` and cache writes leave unmarked Keychain items alone. The new sender
  makes a recovery copy in the Keychain before deleting the original by reference.
  Rollback preserves concurrent replacements and reports any remaining copies.
- A Keychain lock during confirmation or transfer stops the update.
- Commands find older Unicode spellings and report ambiguous names. `make purge`
  uses the original names it listed, even when the displayed text differs.
- The settings loader rejects a FIFO without waiting for a writer.
- Gitleaks propagates a failed scan through `tee`. The Proton Pass recipe also
  cleans up its temporary directory when logout fails.
- Packaging handles spaces in `DESTDIR`. Zsh completion suggests names that
  start with a dash only after `--`, including the literal account `--`.
- Deletion guidance now identifies the intended keychain and item.

### Security

- Both builds must have valid signatures and hardened runtime before transfer.
  The new sender checks the successor even when called directly.
- `get` rejects an approval for a different generation before reading the
  replacement's value. It checks the original Keychain reference before
  printing a secret, even when a replacement has the same UUID.
  A delayed write to stdout cannot approve a replacement with the same value.
- A delayed `get` no longer leaves a cache record after `delete` or `purge`
  removes the secret. Overlapping cache writes recheck the confirmation
  time to preserve the newest valid approval.
- Remembered approvals carry their original duration and policy. Time spent
  reading the Keychain or writing the secret counts against that duration,
  including fractions of a second. Expiry is checked after the final Keychain operation.
  A successful `set` invalidates the old approval even if cache cleanup fails.
- `get` rejects invalid UTF-8, control and formatting characters and line
  separators on a terminal. Redirect output to a pipe or file for the exact bytes.
- Settings, successor and installation checks cover ancestor directories and
  macOS ACLs that grant modification rights.

## [0.2.1] - 2026-12-04

### Added

- Property tests with random inputs for everything that reads untrusted input: names and command lines, process
  names and arguments, reuse-window and hand-over records, the settings file.
- `make coverage` runs the tests with line coverage and fails below 80%; CI runs it and sends the report to Codecov.
- Gitleaks looks for secrets in the history on every push to `main` and every pull request.
- README badges for CI, CodeQL, Gitleaks, coverage and the license.
- A fuzz target for every parser of untrusted input, run with random and mutated inputs on every `make test`.
- Tests for what an untrusted Keychain read returns, how an answer from the authentication dialog is taken, which
  entry from the hidden prompt is accepted, and a new build that cannot be started.

### Changed

- The README badges spell their labels in their usual capitals.
- macOS 15.6 is the oldest supported, in the requirements and in the package: nothing older runs a toolchain with
  Swift 6.2. Both said macOS 13, where the tool cannot be built.
- The documentation says what an update means on a Mac with several accounts, and what the reuse window means for
  a secret that can be guessed.

### Fixed

- A login keychain whose file does not exist is an error. Before, every command took it for an empty keychain, so
  `handover` found nothing to move and let the update go on.
- `make install` and `make update` refuse to run as root (`sudo make install`). The hand-over then looked in root's
  keychain, found nothing, and the update replaced the only build that could read the user's secrets.
- `make update` says how to finish when the secrets were handed over but the new build could not be moved into
  place.
- A name with a letter such as `é`, `й` or `ї` reaches the same secret however the caller passed it. A program that
  started the tool with the letter decomposed got "not found" for a secret stored from a shell. Names from the
  command line are now used composed (Unicode normalization form C).
- zsh completion offers the accounts of a service whose name has to be quoted, such as one with a space.

### Security

- The directory of the settings file, `/usr/local/etc`, must be owned by root and not writable by group or others,
  whether or not the file exists; otherwise every command stops, and `make verify` fails. Where a process running
  as the user could write it, as on an Intel Mac with Homebrew, it could remove the file and so turn
  `policy = biometry` back into the default.

## [0.2.0] - 2026-11-30

### Added

- OpenSSF Scorecard: a weekly supply-chain check with its results behind a badge in the README.
- CodeQL analysis of the Swift code and the workflows.
- OpenSSF Best Practices badge (passing level) in the README.
- `make install DESTDIR=<dir>` stages the files under `<dir>` for a package, without `sudo` or a hand-over.
- `make build` and `make install` add `SWIFTFLAGS` to the compiler's flags and `LDFLAGS` to the linker's.
- `CODE_OF_CONDUCT.md`, `GOVERNANCE.md` and `ROADMAP.md`.
- An assurance case in `docs/security.md`, and how to reproduce a build bit for bit in `docs/development.md`.

### Changed

- `SECURITY.md` links straight to private vulnerability reporting and describes each step from report to disclosure.
- Release tags are signed with GPG, from this release on; `docs/installation.md` says how to check one.
- Contributions need a DCO sign-off (`git commit -s`).

## [0.1.0] - 2026-11-27

First release. What it does is described in the [README](README.md).

[Unreleased]: https://github.com/leo-scientist/keychain-touchid/compare/0.3.0...HEAD
[0.3.0]: https://github.com/leo-scientist/keychain-touchid/compare/0.2.1...0.3.0
[0.2.1]: https://github.com/leo-scientist/keychain-touchid/compare/0.2.0...0.2.1
[0.2.0]: https://github.com/leo-scientist/keychain-touchid/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/leo-scientist/keychain-touchid/releases/tag/0.1.0
