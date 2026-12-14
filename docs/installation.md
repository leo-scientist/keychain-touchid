# Installation

Installing, updating and removing the tool. Code: `Makefile`, and
`Sources/keychain_touchid/Handover.swift` for the update.

## Requirements

- macOS 15.6 or later. Xcode 26, the first with Swift 6.2, needs it, and the
  tool is built and tested on nothing older.
- A Swift 6.2 or later toolchain: Xcode or the Command Line Tools.
- `sudo`, because the binary and the settings file are owned by root. `make`
  calls it where it is needed: run `make install` and `make update` as
  yourself. Run as root, as in `sudo make install`, they refuse: an update
  moves the secrets of the user who runs it, and root has none.

The tool is installed only by building it from source. A package manager such
as Homebrew would put it under a prefix that you can write to
(`/opt/homebrew` on Apple Silicon), so any process running as you could replace
the binary that holds the Keychain's trust. That defeats what the tool is for
([security.md](security.md)).

For the same reason `/usr/local/bin` and `/usr/local/etc` must be owned by root
and not writable by anyone else. On a fresh macOS they are, or `make install`
creates them that way. Homebrew on an Intel Mac takes both over and makes them
writable by you, and there the tool does not work: `make verify` fails, every
command stops because of the settings directory, and an update refuses to hand
the secrets over. It would take giving both directories back to root, which
Homebrew does not expect.

## Checking the sources

Release tags after `0.1.0` are signed with the maintainer's GPG key, whose
fingerprint is:

```
0E28 689C 6D4F 4A1C 1F4E  6F6F C1F2 F51F D575 AFD3
```

To check a release before building it, import the key from GitHub, make sure
its fingerprint is the one above, and verify the tag, with the release's
version, such as `0.2.0`, in place of `<version>`:

```sh
curl -fsSL https://github.com/leo-scientist.gpg | gpg --import
gpg --fingerprint C1F2F51FD575AFD3
git verify-tag <version>
git switch --detach <version>
```

`git verify-tag` must say `Good signature`. The tag is signed with one of the
key's signing subkeys; where GPG prints a primary key fingerprint, it must be
the one above. GPG may add that the key is not
certified with a trusted signature; that only means you have not signed the key
yourself. A missing or bad signature means the sources are not the ones
released: do not build them.

## Commands

| Command | What it does |
| --- | --- |
| `make install` | Builds, signs, installs, then runs `make verify` |
| `make install DESTDIR=<dir>` | Builds, signs, and copies the files under `<dir>` for a package ([staging](#staging-for-a-package)) |
| `make update` | The same; use it after changing the sources. It never fetches sources itself |
| `make verify` | Checks an installation |
| `make uninstall` | Removes the binary, the settings file and the zsh completion |
| `make purge` | Deletes every secret the tool stored, after you confirm |
| `make build` | Builds the release binary only |
| `make test` | Runs the tests |
| `make clean` | Removes build products |

## What `make install` does

1. Builds the release binary (`swift build -c release`).
2. Signs it ad hoc with the hardened runtime
   (`codesign --sign - --force --options runtime`).
3. Checks existing binary and settings paths, then creates `/usr/local/bin`, `/usr/local/etc` and
   `/usr/local/share/zsh/site-functions` if they do not exist.
4. Installs the binary as `/usr/local/bin/keytap`, owner
   `root:wheel`, mode `755`. An identical installed binary stays in place.
   If a different build is already installed, the secrets are first
   [handed over](#updating) to the new one.
5. If there is no settings file, installs the commented sample as
   `/usr/local/etc/keytap.conf`, owner `root:wheel`, mode `644`. An
   existing file is left alone.
6. Installs the [zsh completion](#shell-completion) as
   `/usr/local/share/zsh/site-functions/_keytap`, owner `root:wheel`, mode
   `644`, unless the same file is already there.
7. Runs `make verify`.

The paths are fixed. The location must be owned by root, and the settings path
is built into the binary.

## Staging for a package

For building a package, `make install DESTDIR=<dir>` (or `DESTDIR` set in the
environment) builds and signs as usual, then only copies the files under
`<dir>`:

| File | Mode |
| --- | --- |
| `<dir>/usr/local/bin/keytap` | `755` |
| `<dir>/usr/local/etc/keytap.conf.sample` | `644` |
| `<dir>/usr/local/share/zsh/site-functions/_keytap` | `644` |

It uses no `sudo`, sets no owner, hands no secrets over and runs no
`make verify`; it ends by saying that nothing was installed, so a `DESTDIR`
left set in the shell does not pass for an install or an update. The sample is staged under its own name, so a package never
overwrites someone's settings file.

The paths under `<dir>` cannot be moved to another prefix: the binary has them
built in. The package must install the files at exactly these paths, owned by
`root:wheel`; anything else gives up the protection the tool exists for
([requirements](#requirements)). A package that replaces an installed build
does not hand the secrets over either: each of them then asks for the Mac
password until it is [stored again](#when-secrets-could-not-be-handed-over).

## Shell completion

In zsh, Tab completes the commands, then the service and account names of
stored secrets, taken from `keytap list`. It suggests names starting with a
dash only after `--`, as in `keytap get -- -svc`. For an account literally named
`--`, use `keytap get -- svc --`. Listing never reads a value and never
asks for Touch ID. The file comes from `completions/_keytap`; the directory it
is installed in is on zsh's default `fpath`. If completion does not start in a
new terminal, your `~/.zshrc` must call `compinit`.

## Updating

```sh
make update
```

**What you are asked for:** your password for `sudo`, once, and one Touch ID
confirmation to move the secrets. After that every secret works as before, with
Touch ID only. No Keychain password prompts.

An update moves the secrets of the account that runs it. On a Mac with several
accounts, what the other accounts stored with the old build stays behind: those
secrets still work, but ask for the Mac password until each is
[stored again](#when-secrets-could-not-be-handed-over).

### Why an update needs a step of its own

The Keychain identifies the program allowed to read a secret by its signature,
and an ad-hoc signature changes with every change of the code
([keychain.md](keychain.md#the-trust-list)). To the Keychain a new build is a
different program: it could read none of the secrets the installed build
stored, and macOS would ask for the Mac password on every read of every secret.

### What happens

While the installed build is still the one the Keychain trusts, it hands its
secrets over to the new build:

1. The installer takes an exclusive lock on `/usr/local/bin` for the live
   installation. Other installs, updates and uninstalls stop while it is held.
   It stages `/usr/local/bin/keytap.new` as root and checks both binary paths,
   their signatures and hardened runtime, and the settings before running any sender.
   This also protects the first transfer from `0.2.1` against invalid paths
   and settings. Staging a package under `DESTDIR` uses no lock.
2. The installed build runs `keytap handover`
   ([commands.md](commands.md#handover)). It asks for one authentication that
   names the number of secrets. A sender with recovery support creates a
   recovery copy in the login keychain before removing each original item
   and asking the new build to create it again. The new item trusts the new
   build, and only that one.
3. The new build replaces the old one.

If the transfer fails, the installed build tries to restore every item it
successfully removed. It reports any changes of name or failures to restore.
The installed build runs the transfer, so fixes to `handover` take effect on
updates started by a build that includes them.

`set`, `delete` and `purge` share the same directory lock. An update cannot
begin while one of them is running, and they cannot start during the update.
The sender and receiver can run under the installer's lock. Older writers
such as `0.2.1` do not participate. Avoid writes while updating those builds.

### Why this is safe

- **Secrets go only to a build that root installed.** `handover` gives them to
  the program at the one fixed path, and only if that file is owned by root and
  the file and its ancestors pass the [permission and ACL checks](settings.md#who-may-write-it).
  The sender checks that the program is executable, has a valid signature and
  uses the hardened runtime, even when called directly.
- **It still takes your confirmation.** The dialog says that all secrets are
  being handed to a new build, and who asked.
- **A secret is only ever written by creating an item.** Only an item's creator
  can read it silently. The new build never writes into an item that already
  exists. The sender retries only while the name is free.
- **Names and values travel as exact bytes** from one process to the other
  through a pipe. Nothing is written to a file, put on a command line or
  printed.
- **Recovery copies stay in the Keychain** until the transfer succeeds or
  the original item is restored. Rollback removes only items tagged with
  the matching transfer ID. A concurrent `set` is left alone and an item
  deleted after confirmation is not recreated at its original name. If restoration
  fails, see [If the update stops](#if-the-update-stops).
- **The old build loses access.** After the hand-over an item trusts only the
  new build.

From the start of the hand-over until the new build is in place, `make update`
ignores Ctrl+C, a closed terminal and requests to end it, so the hand-over
cannot stop halfway; to stop the update, cancel the Touch ID dialog. After a
Ctrl+C there, `make` stops once the new build is in place, without checking
it: run `make verify`.

A crash or `kill -9` can interrupt the update. If that happens, check
`keytap list` for `keytap-recovered-…` services under the original accounts
before retrying or running `purge`. In Keychain Access, open each recovery
copy in the login keychain. Its comment gives the original service name so
you can distinguish copies for the same account. A retry reports these copies
and leaves them with the old build. Reading one after an update may require
the Mac password. Items already moved may
require the Mac password until [stored again](#when-secrets-could-not-be-handed-over).

### If the update stops

After a cancellation or a handled error, `make update` removes `keytap.new`
and leaves the installed build in place. If the sender crashes or returns
an unknown status, both builds stay in place. Check the recovery copies and
which items were transferred before retrying.

| Situation | What to do |
| --- | --- |
| You denied the authentication | Nothing was changed. Run `make update` again |
| The keychain is locked | Unlock it (it unlocks when you log in) and run `make update` again |
| The tool reports `the hand-over was undone` | Every removed secret is back with the installed build. Fix the cause and run `make update` again |
| The tool reports `could not restore …` | Unlock the Keychain if necessary. Use the reported `keytap-recovered-…` service and original account with `keytap get`. Check any conflicting item before choosing where to keep the value. |
| The tool reports `could not remove recovery copy …` | Verify that the intended secret works. Then remove the extra copy by its exact service and account with `keytap delete`. |

One case is different: the hand-over worked, but the last step, moving the new
build into place with `sudo`, did not — after a mistyped password, say. The
secrets then trust the new build, which is still `/usr/local/bin/keytap.new`,
and every read asks for the Mac password. `make` says so and prints the command
that finishes the update. The installer stops if it finds an existing
`keytap.new`. Only use the following command after a confirmed successful
transfer. After an interrupted transfer, check the recovery copies and
both builds before deciding which build to keep.

```sh
sudo mv -f /usr/local/bin/keytap.new /usr/local/bin/keytap
```

### When secrets could not be handed over

The hand-over skips, and names, every secret the installed build is not trusted
to read. Such a secret still works, but macOS asks for the Mac password on every
read until it is stored again by the current build. Substitute the original
service and account in this example.

```sh
service='example-service'
account='example-account'
( /usr/local/bin/keytap get --no-cache -- "$service" "$account" && printf '\r\n' ) \
  | /usr/local/bin/keytap set -- "$service" "$account"
```

This asks for Touch ID and the Mac password one last time. **Allow** is enough.
`set` strips the extra CRLF from `printf`, preserving any line breaks in the
secret itself. It creates the item anew, so it then trusts the current build.
If the read is refused, nothing is changed.

Answering **Always Allow** at the Keychain prompt is the built-in alternative;
it keeps the old build on the item's trust list as well.

Installing the same build again changes nothing and needs no hand-over.

Never answer **Always Allow** for any other program
([security.md](security.md#keychain-prompts)).

## What `make verify` checks

- The binary exists, is owned by `root:wheel` and has mode `755`.
- `/usr/local/bin` is owned by root and not writable by others.
- The binary and settings paths pass the [ancestor and ACL checks](settings.md#who-may-write-it).
- The signature is valid and the hardened runtime is on.
- `keytap` found through `PATH` is the installed binary.
- No unfinished update is left behind.
- The zsh completion is installed.
- `/usr/local/etc` is owned by root and not writable by others.
- The settings file, if present, is owned by root, not writable by group or
  others, and accepted by the tool.

## Uninstalling

`make uninstall` lists the names that remain, then removes the binary, the
settings file and the zsh completion. To remove one secret beforehand, run
`keytap delete -- <service> <account>`. After uninstalling, open the login
keychain in Keychain Access and check the service, account and kind
(`keychain-touchid secret`) before deleting the item.

## Deleting every secret

```sh
make purge
```

Runs `keytap purge`, which lists the secrets and asks you to type `delete`.
Any other answer or EOF cancels the operation. The command keeps the original
names in memory and removes those entries and their remembered authentications.
Display formatting never determines which items to delete. An older installed
build without `purge` must be updated before using this target.

- The question guards against a slip of the hand, nothing more: deleting a
  Keychain item needs no authentication, so there is no Touch ID prompt
  ([keychain.md](keychain.md#what-another-program-can-do)).
- It is separate from `make uninstall` on purpose: removing the program should
  not cost you the secrets.
- It works before or after `make uninstall`: it uses the installed build, or the
  built one when nothing is installed.
- An item that carries the tool's kind but a name the tool would not have stored
  was put there by something else. It is reported as not removed; delete it in
  Keychain Access.
- Items of other programs are never touched.
