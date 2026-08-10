# claude-statusline

A status line for [Claude Code](https://claude.com/claude-code). Two rows under
your prompt: where you are, what you're running, and what it's costing.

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

## Install

Needs `jq` and `curl`. Works on macOS (BSD) and Linux (GNU).

```sh
git clone <this repo> ~/dev/claude-statusline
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

Rate-limit usage reads your own local OAuth token via an undocumented endpoint,
and goes blank if that's unavailable.

The `branch` segment needs three git calls — `symbolic-ref`, `status` and
`rev-list` — and in a repo of any size they dominate the cost of a render: about
200ms of 280ms in a 12,000-file monorepo, paid every time the line redraws. They
are cached for `GIT_CACHE_TTL` seconds (default 2, per directory), which brings
that render to about 130ms. The trade is that a checkout can take up to that long
to appear. Set `GIT_CACHE_TTL=0` to always ask git.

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
./statusline-test.sh      # 100 cases
./statusline-test.sh -v   # also print each render under a column ruler
```

Run it under both bash generations — the script supports both, and only one of
them is on any given machine:

```sh
/bin/bash              ./statusline-test.sh   # macOS system bash, 3.2
/opt/homebrew/bin/bash ./statusline-test.sh   # anything modern, 5.x
```

Renders use the same interpreter as the harness, so this really does exercise
the other code path rather than shelling out to whatever `bash` resolves to.

Three layers:

- **unit** — the pure helpers (`_dwidth`, the elision functions, `_waterfill`),
  called directly. Sourcing the script with `STATUSLINE_LIB=1` returns before any
  I/O, so the measuring and packing logic is reachable on its own.
- **behaviour** — what a rendered row has to *say*: the ticket key survives path
  elision, `*` and `↑2 ↓1` survive branch elision, separated from the name by a space, `version` drops before
  `session`, a short branch beside a long path is left alone, an environment
  variable beats the conf file, a detached HEAD is labelled, the transcript scan
  sums correctly, the usage segments render from a seeded cache and colour by
  tier, and a malformed payload never takes the line down.
- **fit** — every row stays inside the terminal, across five widths and eight
  configs including hostile ones (unknown segment names, a custom segment that
  exits non-zero, empty rows).

Renders run against throwaway git repos so `dir` and `branch` are real, in a
scrubbed environment via `env -i`. Each row is measured independently in Python —
a second implementation of the width rule, so a bug in `_dwidth` can't mark its
own homework. Never touches the network, never reads your real conf.

`shellcheck --enable=all` is clean on all three files and should stay that way.

## Notes for anyone changing the fitting logic

- `COLUMNS` is exported into the statusline subprocess, and `tput cols` reads
  it. `/dev/tty` is not available and is not needed.
- **Mind the bash version when measuring.** macOS still ships 3.2.57 as
  `/bin/bash`, and there `printf '%d' "'📁"` returns `-16` — the first UTF-8
  byte as a signed char — not the codepoint `128193` you get from bash 4.4+.
  Measure naively and every icon counts as one column instead of two, roughly
  nine columns of error per row, silently. `_dwidth` branches on the sign and
  both paths are covered by the suite:

  ```
  bash 3.2.57   printf=-16       byte-lead branch    📁=2  ⏳=2  …=1
  bash 5.3.15   printf=128193    codepoint branch    📁=2  ⏳=2  …=1
  ```

- **bash 5.2+ tilde-expands the replacement string** in `${var/pat/repl}`, so a
  literal `~` there becomes `$HOME` and the substitution quietly does nothing.
  Shortening `$HOME` to `~` has to go through a variable to stay literal. This
  is the kind of divergence that only surfaces if you run the suite under both
  bash generations, which is why it's worth doing.
