# Recipes

Ways to use a stored secret from other programs.

## The pattern

Run `keytap get` where the secret is needed and use its output.

- Call the binary by its full path, `/usr/local/bin/keytap`, so a
  directory earlier in `PATH` cannot stand in for it.
- Check the exit code: a refused authentication prints nothing and returns 3
  ([commands.md](commands.md#exit-codes)).
- The caller does not need a terminal. Anything in your login session that can
  run a program gets the same prompt.

## A tool with a "password command" setting

Many tools can run a command to obtain a password. For example restic:

```sh
export RESTIC_PASSWORD_COMMAND='/usr/local/bin/keytap get restic my-repo'
```

## A secret for one program only

A shell function that puts the secret into the environment of a single process
and nowhere else. Here the 1Password CLI, in `~/.zshrc`:

```sh
op() {
  local token
  token="$(/usr/local/bin/keytap get op-service-account)" || return 1
  OP_SERVICE_ACCOUNT_TOKEN="$token" command op "$@"
}
```

## A script another tool runs

Here an Ansible `vault-pass.sh`, which fetches the vault password from
1Password using the token above:

```sh
#!/bin/sh
token="$(/usr/local/bin/keytap get op-service-account)" || exit 1

OP_SERVICE_ACCOUNT_TOKEN="$token" exec op read "op://<vault>/<item>/<field>"
```

The same script for Proton Pass, with a personal access token stored by
`keytap`. A token login in `pass-cli` opens a session that outlives the
command, so the script gives the read a session of its own and ends it on exit:

```sh
#!/bin/sh
set -eu
token="$(/usr/local/bin/keytap get proton-pass-token)" || exit 1

PROTON_PASS_SESSION_DIR="$(mktemp -d)"
export PROTON_PASS_SESSION_DIR PROTON_PASS_KEY_PROVIDER=fs

cleanup() {
  status=$?
  pass-cli logout --force >/dev/null 2>&1 || echo "Proton Pass logout failed" >&2
  rm -rf "$PROTON_PASS_SESSION_DIR" || echo "Could not remove the session directory" >&2
  exit "$status"
}
trap cleanup EXIT

PROTON_PASS_PERSONAL_ACCESS_TOKEN="$token" pass-cli login >/dev/null
pass-cli item view "pass://<vault>/<item>/<field>"
```

- `PROTON_PASS_KEY_PROVIDER=fs` keeps the session key in that directory rather
  than the Keychain, so it goes away with the session.

## One command for every project

When several projects read secrets from a password manager, give them a small
command of your own, say `secret <vault>/<item>/<field>`, and let them call
only that. The command holds the token lookup and the manager's CLI, as in the
scripts [above](#a-script-another-tool-runs). A project's script shrinks to one
line:

```sh
#!/bin/sh
exec secret <vault>/<item>/<field>
```

Moving to another password manager then changes that one command, not the
projects.

- Make it a script on `PATH`, not a shell function: a tool such as Ansible runs
  the project's script as a separate process, which does not see the functions
  in `~/.zshrc`.
- Inside it, call `keytap` by its full path, as everywhere else.

## Several reads in a row

A script that needs the secret many times can read it once into a variable. If
separate commands in one terminal each need it, consider the
[reuse window](reuse-window.md).

## Moving an existing secret

A secret that already sits in the Keychain has to be stored again by
`keytap`. It cannot take over the old item, because that item would
keep trusting the programs that could read it before
([keychain.md](keychain.md#own-foreign-absent)). Pick the source keychain
explicitly and keep the original until you have checked the new entry.

```sh
security find-generic-password -s 'old-service' -a 'account' -w "$HOME/Library/Keychains/login.keychain-db" \
  | /usr/local/bin/keytap set 'new-service' 'account'
```

- The new item needs a different service or account name while the old one
  exists.
- macOS may ask for the Mac password to read the old item.
- This example is for single-line ASCII secrets: `security` prints anything
  else as hex, and that hex text is what would be stored.
- If you no longer need the original, check the keychain, service and account
  in Keychain Access before removing it. An application that relies on the
  old item will no longer find it.
