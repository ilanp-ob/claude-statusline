# claude-statusline

A status line for [Claude Code](https://claude.com/claude-code). Under your
prompt: where you are, what you're running, and what it's costing.

```
📁 ~/code/platform  🌿 feature/session-expiry * ↑2  🤖 Opus 5 (high)  📟 v2.1.226  🔑 016ec79e
⏳ 5h: 29% (2h44m)  📅 7d: 15% (3d15h)  🧠 Ctx: 13% (129k)  🎟️ 479.0k
```

It fits itself to the terminal. When a row is too wide it shrinks the flexible
fields first — the path elides from the head, the branch from the tail, and a
short branch is never truncated to make room for a long path — and only drops
whole segments once shrinking isn't enough. Long worktree paths stay readable
instead of running off the edge.

## Credits

Originally written and shared by **Ilan Peretz**. The cross-platform helpers, the
git working-tree state (`*`, `↑N`/`↓N`) and the session-token throughput come
from **Nathaniel Goldman**
([gist](https://gist.github.com/ungoldman/da9b4dc679f78344b4087de52b2a06f2)).
The first commit here is Ilan's script, unmodified, so everything since reads as
a diff.

## Licence

MIT — see [LICENSE](LICENSE). Copyright Optibus; see Credits above for
authorship.

## Install

Needs `jq`; the `mempalace` segment also needs `sqlite3`. Works on macOS (BSD)
and Linux (GNU). Makes no network calls.

```sh
git clone https://github.com/swinston1000/claude-statusline.git ~/dev/claude-statusline
ln -sf ~/dev/claude-statusline/statusline-shared.sh ~/.claude/statusline-shared.sh
```

Then point Claude Code at it, in `~/.claude/settings.json`:

```json
{ "statusLine": { "type": "command", "command": "bash \"$HOME/.claude/statusline-shared.sh\"" } }
```

## Segments

| segment     | shows                                                              |
| ----------- | ------------------------------------------------------------------ |
| `dir`       | working directory, `$HOME` shortened to `~`                        |
| `branch`    | git branch, then `*` dirty (incl. untracked) and `↑N`/`↓N` vs upstream |
| `model`     | active model, with reasoning effort when set                       |
| `usage5h`   | rolling 5-hour rate-limit use, with countdown to reset             |
| `usage7d`   | rolling 7-day rate-limit use, with countdown to reset              |
| `ctx`       | context-window fill, plus tokens used                              |
| `tokens`    | tokens processed this session (in + out + cache-creation)          |
| `session`   | first 8 characters of the session id                               |
| `version`   | Claude Code version                                                |
| `oncall`    | on-call shift status — hides unless `ONCALL_STATE_FILE` exists      |
| `mempalace` | memory-palace stats — hides unless `MEMPALACE_DB` exists            |
| `model_usage` | per-model weekly windows (Fable, Opus…) — hides unless the payload carries them |
| `extra_usage` | extra-usage credit balance — hides unless the payload carries it   |

Rate-limit usage comes from the JSON Claude Code sends the status line on every
render. Nothing here reaches the network or reads a credential.

### Per-model usage

Claude Code's status-line payload currently carries only the two aggregate
windows, `five_hour` and `seven_day`. Its own schema for the wider rate-limit
object also describes `rate_limits.model_scoped[]` — `{display_name,
utilization, resets_at}`, where `display_name` is documented as *"Server-supplied
label for the model bucket (e.g. 'Fable')"* — and `rate_limits.extra_usage`,
the credit balance Fable is metered against.

Neither reaches the status line yet. `model_usage` and `extra_usage` read them
anyway and print nothing when they are absent, the same way `oncall` and
`mempalace` hide without their files. They are in no default row; name them in
one to opt in:

```sh
ROW2_SEGMENTS="usage5h usage7d model_usage extra_usage ctx tokens"
```

Today that row looks exactly as it does without them. If and when Claude Code
widens the projection, it becomes:

```
⏳ 5h: 29% (2h44m)  📅 7d: 15% (3d15h)  🎭 Fable: 12% (2d4h) · Opus: 40%  💳 Credits: 41%  🧠 Ctx: 13% (129k)
```

The alternative — fetching the numbers from `api.anthropic.com/api/oauth/usage`
with the user's OAuth token — is what this script deliberately stopped doing,
and a test forbids it coming back. Waiting for the payload is the only version
of this feature worth having.

## Configuration

Copy `statusline.conf.example` to `~/.claude/statusline.conf` and edit. Every
setting is optional; an absent file behaves exactly like the defaults.
Precedence is **env var > conf file > default**, so `SHOW_USAGE=0 claude` still
works for a one-off.

Want only the two things you actually read?

```sh
ROW1_SEGMENTS="model ctx"
ROW2_SEGMENTS=""
```

Live in git worktrees with long paths? Give row 1 to the identifiers alone:

```sh
ROW1_SEGMENTS="dir branch"
ROW2_SEGMENTS="oncall model usage5h usage7d ctx tokens mempalace session version"
```

**Please don't edit the script to change what you personally see** — that's what
the conf file is for, and it's the only thing keeping everyone's copy identical
and able to take upstream fixes.

### Your own segments

Define `seg_<name>` in your conf, print the rendered string, print nothing to
hide, then name it in a row. Custom segments aren't special-cased: they work in
any row, in `DROP_ORDER`, and in `FLEX_SEGMENTS`.

```sh
seg_pr() {
  local n
  n=$(cat ~/.cache/cc-pr 2>/dev/null) || return 0
  [[ -n "${n}" ]] && printf '%s🔀 #%s%s' "${GIT_CLR}" "${n}" "${RST}"
}
ROW1_SEGMENTS="dir branch pr model version session oncall"
```

This runs on every render, so cache anything expensive and bound anything that
touches the network — a hanging call stalls the whole line.

## Tests

```sh
./statusline-test.sh          # the suite prints its own tally
./statusline-test.sh -v       # also print each render under a column ruler
./statusline-test.sh elide    # only cases whose name contains "elide"
```

Run it under both bash generations — the script supports both, and only one of
them is on any given machine:

```sh
/bin/bash ./statusline-test.sh                # macOS system bash, 3.2
bash      ./statusline-test.sh                # whatever modern bash you have
```

Renders use the same interpreter as the harness, so this genuinely exercises the
other code path rather than shelling out to whatever `bash` resolves to.

Three layers:

- **unit** — the pure helpers (`_dwidth`, the elision functions, `_waterfill`),
  called directly. Sourcing the script with `STATUSLINE_LIB=1` returns before any
  I/O, so the measuring and packing logic is reachable on its own.
- **behaviour** — what a rendered row has to *say*, rather than merely how wide
  it is: the ticket key survives path elision, the git state survives branch
  elision, `version` drops before `session`, a short branch beside a long path is
  left alone, an environment variable beats the conf file, and a malformed
  payload never takes the line down.
- **fit** — every row stays inside the terminal, across a range of widths and
  configs including hostile ones: unknown segment names, a custom segment that
  exits non-zero, empty rows, elision switched off.

Renders run against throwaway git repos so `dir` and `branch` are real, in a
scrubbed environment via `env -i`. Each row is measured independently in Python —
a second implementation of the width rule, so a bug in `_dwidth` can't mark its
own homework. Never touches the network, never reads your real conf.

`shellcheck --enable=all` is clean across the repo and should stay that way.

The suite is the guard against reintroducing the bugs this has already had: break
the width detection, the bash 3.2 width measurement or the bash 5.2 tilde
handling and it fails, though the last two are each caught by only one of the two
bash runs. `docs/design.md` explains why those traps exist.

