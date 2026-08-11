# Design notes

Why the fitting logic is shaped the way it is. The README covers what the tool
does and how to configure it; this covers the decisions behind it that aren't
obvious from reading the code.

## The problem

Claude Code crops each status-line row at the terminal edge — it doesn't wrap. In
a git worktree the directory and the branch name are both long, so row 1 ran off
the end and everything after the branch was simply lost, with the branch itself
cut mid-word.

Rebalancing the rows doesn't fix that. Moving segments to row 2 makes row 1 fit
and pushes row 2 over instead; the crop moves rather than disappears. Fitting has
to be dynamic.

A third row was considered and rejected: it costs permanent vertical space, and
the block's height would change as optional segments appear and disappear.
`ROW3_SEGMENTS` exists for anyone who wants one, but it is empty by default.

## Width detection

`COLUMNS` is exported into the status-line subprocess, and `tput cols` reads it
as a fallback. `/dev/tty` is not available and is not needed. One column is held
back so a row never sits flush against the edge.

## Fitting

Two mechanisms, applied per row, **shrink before drop** — a shorter path costs
the reader less than a segment disappearing entirely.

**Shrink** uses water-filling rather than a proportional split: find the largest
cap `c` where `Σ min(len, c) ≤ budget` and clip every flexible field to it. This
maximises the shortest field, so a 12-column branch stays fully intact beside an
80-column path. A proportional split would chew on the branch for no reason.
Floored at `MIN_FIELD`.

**Drop** removes segments in `DROP_ORDER` until the row fits. `version` goes
before `session`: the version rarely changes and is usually already known,
whereas the session id is occasionally needed.

Shrinking always recomputes from the segments' *natural* widths, so a field
squeezed early can widen again once a later drop frees the room. `render_row`
deliberately does not re-measure after `_row_drop` — leaving the width stale
keeps the loop condition true so control returns to the shrink step. Measuring
there instead leaves the row visibly short, which is a bug this went through
twice before it was tested for.

## Elision

The two ends of the two identifiers carry different information, so they are cut
from opposite ends:

- **Path — cut from the head**, on a `/` where one fits. The leading
  `~/code/worktrees/` is boilerplate; the tail says which worktree.
- **Path, when even the last component won't fit — keep that component's head**,
  as `…/PROJ-4821-rework-sess…`. Cutting from the left gives `…4821-rework-…`
  and throws away the ticket key. At around 99 columns with a real worktree path
  this is the common case, not an edge case.
- **Branch — cut from the tail.** The head carries the ticket key.
- **State (`*`, `↑N`, `↓N`) is never cut.** It is measured together with the
  icon and subtracted from the budget before eliding, so the ellipsis can only
  ever eat the branch name — never the state, never the space before it.

## Measuring columns

`${#s}` counts characters; the layout needs columns, and every icon is two of
them. Hence `_dwidth`, which strips ANSI escapes, ignores zero-width marks, and
sets a global rather than printing — it is called per character during elision,
and a subshell per call would be far too slow.

Two bash-version traps live here, both silent, and both the reason the suite runs
under 3.2 and 5.x rather than one of them:

- `printf '%d' "'X"` returns the **codepoint** on bash 4.4+ but the **first
  UTF-8 byte as a signed char** on the 3.2.57 that macOS still ships (`📁` →
  `-16`, not `128193`). Read naively, every icon measures as one column instead
  of two. `_dwidth` branches on the sign; under 3.2 the byte only reveals the
  sequence length, which is enough for the 4-byte emoji, so the 2-column
  characters that encode in 3 bytes are matched against an explicit list.
- **bash 5.2+ tilde-expands the replacement string** in `${var/pat/repl}`, so a
  literal `~` becomes `$HOME` and shortening the home prefix silently becomes a
  no-op. It has to go through a variable to stay literal.

Colours are real escapes and rows print with `%s`, not `%b`. The old `%b` path
interpreted backslash escapes in the values themselves; only a directory can
carry one, since git forbids backslashes in ref names.

## Where the numbers come from

Everything except the git state arrives in the JSON Claude Code sends on stdin:
the model, the context window, and `rate_limits.five_hour` / `.seven_day` with a
percentage and an epoch reset time. An earlier version fetched the rate limits
over HTTP instead, reading the Claude Code OAuth token out of the keychain and
calling an endpoint outside Anthropic's documented API. That was unnecessary —
the same numbers were already on stdin — so the script now makes no network
calls and reads no credentials, and a test asserts it stays that way.

## Cost

The `branch` segment's three git calls dominate a render in a large repo, and the
line redraws constantly, so they are cached for `GIT_CACHE_TTL` seconds keyed per
directory. The timestamp is the first line of the cache file rather than its
mtime, so a hit costs one open and no `stat`.

Enabling `core.fsmonitor` and `core.untrackedCache` on the repo was measured and
made no useful difference once the OS page cache is warm — worth recording so
nobody re-runs that experiment.

## Configuration

Segments are a `seg_<name>` registry; rows are ordered lists of those names. That
is what lets someone add or remove segments without editing the script, which in
turn is what allows a single shared upstream — before it, customising meant
forking, and forks can't take fixes.

Precedence is **env var > conf file > built-in default**. A conf file assigns
unconditionally, so the environment is snapshotted before it is sourced and
reapplied afterwards; without that, `SHOW_USAGE=0 claude` would do nothing for
anyone who set that key in their conf.

Sourced shell rather than JSON: no parse step on a path that runs on every
render, and no new failure mode in a script that must never fail.

## Deliberately not done

- **Moving `oncall` and `mempalace` out of the script** into the conf as custom
  segments. They are the original author's own, they already self-hide when
  their data files are absent so they cost non-users nothing, and relocating
  them would silently drop a segment from his status line the moment he took
  this change. Their data paths were made overridable instead, which changes
  nothing for anyone and makes both testable.
- **Changing the default layout.** The rows are as originally published. The
  fitting logic only engages when a row would overflow, so taking this change
  alters nothing until it has to.
