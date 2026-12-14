# Reuse window

How a successful authentication can be remembered for a while.
Code: `AuthCache.swift` and `SessionScope.swift` in `Sources/keychain_touchid/`.

## In short

By default every `get` asks. With `cache_seconds` above zero in the
[settings file](settings.md), a successful authentication is remembered, and
further reads of **the same secret** from **the same terminal session** within
that many seconds do not ask again.

The cost is stated plainly: within the window, any process that belongs to that
terminal session gets the secret without a prompt. The authentication dialog
says so whenever approving will open a window
([authentication.md](authentication.md#wording)).

## Session scope

A remembered authentication is tied to the terminal session it was given in, as
`sudo` does. The scope is three values, all taken from the kernel and none from
anything the caller controls:

| Value | Source | Purpose |
| --- | --- | --- |
| Session id | `getsid(0)` | Identifies the session, normally one terminal tab |
| Start time of the session leader | `sysctl` for that process | Tells the session apart from a later one that got the same id |
| Controlling terminal | `sysctl` for the tool's own process | A process without one has no scope at all |

`sysctl(KERN_PROC_PID)` is used rather than `proc_pidinfo`, because the leader of
a terminal session is usually the `login` process owned by root, and
`proc_pidinfo` refuses to describe another user's process. The lookup is shared
with the code that finds the requesting process (`ProcessAncestry.swift`).

What is inside and outside a session:

| Inside: no prompt within the window | Outside: always prompts |
| --- | --- |
| Commands typed in the tab | Other terminal tabs and windows |
| Scripts and programs started from it | GUI programs |
| Jobs sent to the background from it | Jobs started by launchd or cron |
| | Any process without a controlling terminal |

A process cannot join an existing session; it can only start a new one. That is
what makes the session a usable boundary.

## The record

A remembered authentication is a Keychain item of its own
([keychain.md](keychain.md)):

| Attribute | Value |
| --- | --- |
| Marker | `keychain-touchid cache` |
| Service | `keychain-touchid-cache:` followed by the secret's service |
| Account | The secret's account |
| Password | A JSON document with the approval time, duration, policy, session scope, item generation and SHA-256 of the secret |

There is one record per secret. A delayed read keeps any newer valid
confirmation for the same version of the secret, even from a different
terminal. Only that terminal can reuse its approval. Because the prefix is
reserved, a secret's own service may not start with it.

## When a record is valid

All of the following must hold; otherwise the tool authenticates as usual.

1. The reuse window is on, the caller has a session scope, and `--no-cache` was
   not given.
2. The record can be read without the Keychain asking the user. A record left by
   another build of the tool cannot, and counts as no record.
3. The record decodes and both its duration and its policy match the current
   settings. Older records without these fields require a new confirmation.
4. Its session scope equals the caller's.
5. Its creation time lies between `now − cache_seconds` and `now`, including
   fractions of a second. This is checked again after the Keychain read
   and the final check of the original reference and its attributes.
   Only the age in the message to the user is rounded down.
6. Its generation matches the UUID in the item's metadata before the read
   and the UUID returned with the secret. An older item
   without a UUID only matches a record without one. A new `set` always
   gets a new UUID, so a delayed `get` finishing after `set` cannot approve
   the replacement, even when both values are identical.
7. Its hash equals the SHA-256 of the secret as it is now. The comparison takes
   the same time whatever the difference, because a record's hash is as good as
   an authentication to whoever could guess it.

Checking the hash requires reading the secret. The tool skips this read if
the metadata already rules out reuse. It prints the secret only after all
checks pass or the user authenticates again.

## Lifecycle

- **Written** after successful output using the time of confirmation.
  A replacement during the prompt stops the read before output or caching.
  Time spent reading or printing the secret counts towards the window. An
  approval that already expired is discarded. Only the previous marked
  record is removed by reference. A conflicting unmarked item stays in place.
  If another writer creates or replaces the record in between, the tool
  checks it again and compares confirmation times. After three conflicting
  attempts the command warns and leaves the other record in place.
  The original item must still have the same names, marker and generation
  before and after the cache write. If this check fails after the write,
  the tool uses the write's own UUID to
  remove that record while preserving any newer approval.
- **Not refreshed by a reuse.** The window counts from the authentication, not
  from the last read, so it cannot be kept open by reading repeatedly.
- **Invalidated** by time, a different generation or a different secret hash.
  `set` and `delete` also try to remove the record. Even if removal fails,
  setting an earlier value again creates a fresh generation.
- **`--no-cache`** always asks for authentication. Afterwards the same rules
  for saving an approval apply.
- **Failures are soft.** Anything wrong while reading a record means
  "authenticate". Failing to write or remove one is a warning on stderr; the
  exit code is unaffected.
- **Left in the Keychain** after its window ends, until the next authentication
  replaces it or `delete` removes it. If the reuse window is turned off again,
  the records written before stay where they are, unused. A record holds the
  hash of the secret, and reading it takes the same trust as reading the secret.

## Why it is built this way

Any process running as the user can change or remove a Keychain item without a
password ([keychain.md](keychain.md#what-another-program-can-do)). On the login
keychain an item changed by another program can no longer be read silently,
which would already expose a forged record; the design does not rely on that,
and rules out the simpler ones:

| Design | Why not |
| --- | --- |
| A file with a timestamp | Any process can write one |
| A timestamp in a Keychain item | Any process can overwrite the item with a fresh timestamp |
| A record signed with a key kept in another Keychain item | Any process can replace the key with one it knows, then sign its own record |
| A window chosen by an option or an environment variable | The caller, including a hostile one, would choose it |

The record used here cannot be forged, because a valid one contains the hash of
the secret, and whoever does not already know the secret cannot produce it. An
attacker who replaces both the secret and the record gets only its own secret
back. Reading the hash requires the same trust as reading the secret.

The record's session and time are not secret, but changing them means writing a
new record, which again needs the hash.

All of this is as strong as the secret is hard to guess. For one that can be
guessed, such as a short PIN or a common word, a record written with the hash
of a guess would turn the tool into a way to test it: a right guess prints the
secret, a wrong one only brings up the authentication dialog. On the login
keychain the tool cannot read a record another program wrote, and that alone
is in the way. Where such secrets are stored, leave the reuse window off.
