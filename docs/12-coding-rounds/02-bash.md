# L2 Bash for infrastructure rounds

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [L1](01-how-coding-rounds-work.md).

**Progress**

- [ ] I can explain what each part of `set -euo pipefail` does and where it does not help
- [ ] I quote every expansion and handle file names with spaces
- [ ] I wrote each of the four scripts from memory and ran `labs/22-coding/bash/test_bash.sh`

## Why this exists

Bash appears in almost every infrastructure loop, often as "write a quick script to...". The common failures are the
same every time: unquoted variables that split on spaces, pipelines that hide a failed command, temporary files left
behind, and scripts that carry on after an error. The four problems here exercise each of those; all are tested in
`labs/22-coding/bash/test_bash.sh` (9 tests, passing).

## Mental model

```text
 set -e           exit when a command fails (not inside if/while conditions or && chains, and not in every
                  subshell context: know its exceptions)
 set -u           an unset variable is an error, not an empty string
 set -o pipefail  a pipeline fails if any command in it fails, not only the last
 trap ... EXIT    cleanup that runs on normal exit, error exit and interrupt
 quoting          "$var", "$@"; NUL-separated lists (find -print0, xargs -0, sort -z) for arbitrary names
```

## How it actually works

### L2-1 A safe script skeleton

**Statement.** Write a script that lists the files under a directory into a destination file, using a temporary
directory that is always removed. **Clarify**: may names contain spaces or newlines? Must partial output be avoided?
**Edge cases**: a missing argument, a nonexistent directory (the temporary directory must still be removed), names with
spaces.

```bash
--8<-- "labs/22-coding/bash/safe.sh"
```

The temporary file is written first and moved into place, so a failure never leaves a half-written destination.

### L2-2 Top IPs in an access log

**Statement.** Print the N most frequent client addresses with their counts. **Complexity**: the sort dominates,
O(n log n); for very large logs, `awk` with an associative array counts in one pass and sorts only the distinct
addresses.

```bash
--8<-- "labs/22-coding/bash/topips.sh"
```

Ties are broken by address so the output is deterministic, which is easy to forget and makes tests flaky.

### L2-3 Retry with exponential backoff

**Statement.** Run a command up to N times, doubling the wait each time, and exit with the command's last status.
**Clarify**: which failures are worth retrying? A real script would only retry exit codes that mean "temporary" (see
[L8](08-scheduler-retries.md) for jitter).

```bash
--8<-- "labs/22-coding/bash/retry.sh"
```

`set -e` is left off on purpose here: the command's failures are expected and handled.

### L2-4 Old, large files, safely

**Statement.** List files older than D days and larger than K kilobytes, safely for any file name.

```bash
--8<-- "labs/22-coding/bash/oldfiles.sh"
```

NUL separators survive spaces and newlines in names; `xargs -r` does nothing when there are no files.

### The tests

```bash
--8<-- "labs/22-coding/bash/test_bash.sh"
```

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Script continues after a failed command in a pipeline | No `pipefail` | `set -o pipefail` |
| "file not found" for names with spaces | Unquoted `$var` | Quote every expansion |
| Temp files left after Ctrl-C | No trap | `trap cleanup EXIT` |
| Typo in a variable name deletes the wrong path | Unset variable expands to empty | `set -u`; `${var:?}` for required values |
| `set -e` did not stop the script | Failure inside a condition or `&&` chain | Check status explicitly where it matters |

## Interview section

**Q. What does `set -euo pipefail` not protect you from?** Failures inside `if` conditions, `while` conditions and
`&&`/`||` chains, some subshell contexts, and logic errors. It is a safety net, not error handling. **Follow-up**: why
quote `"$@"`? To pass arguments through unchanged, including ones with spaces.

## One-screen cheat sheet

| | |
|---|---|
| Header | `set -euo pipefail`; `trap cleanup EXIT`; `tmp="$(mktemp -d)"` |
| Args | `"${1:?usage}"`; `"$@"` |
| Names | `find -print0 \| sort -z \| xargs -0 -r` |
| Counting | `sort \| uniq -c \| sort -k1,1nr -k2,2` |

## Self-check

1. Why move a temporary file into place instead of writing the destination directly?
2. Why does `retry.sh` not use `set -e`?

<details markdown="1"><summary>Answers</summary>

1. So a failure never leaves a partial destination; `mv` within a filesystem replaces it in one step.
2. The command's failures are expected; `set -e` would exit on the first one.

</details>

## Sources

- GNU Bash manual: The Set Builtin (`-e`, `-u`, `-o pipefail`). <https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html>
- Lab: `labs/22-coding/bash/`; `run-l.sh`.
