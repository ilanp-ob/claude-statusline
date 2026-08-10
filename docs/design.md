# Statusline: width-aware layout — design

**Date:** 2026-08-10
**Target:** `~/.claude/statusline-shared.sh`

## Problem

In a git worktree the working directory and the branch name are both long. Today
row 1 carries `dir · branch+state · model · version · session`, so Claude Code
crops it at the terminal edge and the model, version and session segments are
lost entirely — the branch is cut mid-word.

Observed at 99 columns:

```
📁 ~/code/worktrees/platform/PROJ-4821-rework-session-expiry-banne 🌿 team-platform…
```

Rebalancing alone does not fix this. Measured with the same session's content,
moving `model`, `version` and `session` to row 2 brings row 1 to 91 columns but
takes row 2 to **106** — the crop moves rather than disappears.

Claude Code crops each statusline row at the terminal edge; it does not wrap.
Emitting a third row is possible but costs permanent vertical space and makes the
block's height change as optional segments come and go. Rejected.

## Key finding

The statusline subprocess knows the terminal width. Probed live:

```
COLUMNS=[99]  tput=[99]  tty=[not a tty]  stty=[]  TERM=xterm-256color LINES=61
```

`COLUMNS` is exported into the subprocess and `tput cols` reads it. `/dev/tty` is
not available and is not needed. This makes real width-aware layout possible
instead of fixed character caps.

## Layout

**Row 1** — `📁 dir` · `🌿 branch+state`

**Row 2** — `🔴 on-call` · `🤖 model (effort)` · `⏳ 5h` · `📅 7d` · `🧠 Ctx` ·
`🎟️ tokens` · `🏛️ MemPalace` · `🔑 session` · `📟 version`

Row 1 holds only the two identifiers, so they get the full width. On-call moves
off row 1 — row 1 is the row that runs out of space, and parking an alert there
reintroduces the crop. Leftmost on row 2, still red, still never dropped.

Icons are kept on every segment including version and session. Stripping them
saves 6 columns but only changes how often the two least-read fields appear; the
drop mechanism below already handles overflow correctly.

Row-2 display order mirrors drop order reversed, so segments always vanish from
the right edge rather than leaving a hole in the middle.

Measured at 99 columns with the problem session's content:

| row                                  | cols |            |
| ------------------------------------ | ---- | ---------- |
| row 1, both fields elided            | 93   | fits       |
| row 2, through `🎟️ tokens`            | 80   | fits       |
| row 2, `+ 🔑 session`                 | 93   | fits       |
| row 2, `+ 🔑 session + 📟 version`     | 106  | overflows  |

So this session renders row 1 at 93 and row 2 at 93 with `version` dropped —
the drop order doing exactly its job at the width you actually work at.

## Mechanisms

Two mechanisms, applied per row, in this order.

### 1. Shrink flex fields (water-filling)

`FLEX_SEGMENTS="dir branch"`. Let `avail = width − (icons + separators)`. If the
flex fields already fit, print them in full. Otherwise find the largest cap `c`
such that `Σ min(len_i, c) ≤ avail`, and clip each flex field to `c`.

Water-filling rather than a proportional split: it maximizes the shortest field,
so a 12-column branch stays fully intact beside an 80-column path. A proportional
split would chew on the branch for no reason. Closed form — no iteration needed.

Floor of `MIN_FIELD` (default 10) columns per flex field.

### 2. Then drop segments

`DROP_ORDER="version session mempalace tokens"`. Remove segments in that order
until the row fits. Version goes before session: the version rarely changes and
is usually already known, the session id is the one occasionally needed.

`model`, `usage5h`, `usage7d`, `ctx` and `oncall` are never dropped and never
truncated.

**Shrinking runs before dropping** — a shorter path costs the reader less than a
segment disappearing.

If a row still overflows after both mechanisms, it is left to Claude Code's own
crop.

### Truncation rules

- **dir → head-elided:** `…/platform/PROJ-4821-rework-session-…`. The leading
  `~/code/worktrees/` is boilerplate; the tail identifies the worktree. The cut
  lands on a `/` — the longest path-aligned suffix that fits.
- **dir, when not even the last component fits:** keep that component's *head*,
  as `…/PROJ-4821-rework-session-exp…`. A blind cut from the left renders
  `…4821-rework-session-…`, which throws away the ticket key — the one part of a
  worktree name worth reading. This case starts at about 99 columns with a real
  worktree path, so it is the common case, not an edge one.
- **branch → tail-elided,** with its state hanging off the end after a single
  separating space: `team-platform/feat…`. The head carries the
  ticket key.
- `git_state` (`*`, `↑2`, `↓1`) is re-appended **after** the ellipsis, so
  dirty/ahead state can never be the thing that gets cut.
- Ellipsis is `…` (U+2026, 1 column), matching Claude Code's own crop glyph.
- Truncation engages only on overflow.

## Display-width helper

Budgeting needs true column width, not `${#str}`. Every icon is 2 columns, `🎟️`
carries a variation selector, and segments are full of ANSI escapes. Without this
the row-2 budget is off by roughly 9 columns.

`_dwidth()` — strips ANSI CSI sequences, drops U+FE0F and U+200D, counts emoji
and East-Asian Wide/Fullwidth characters as 2. Sets a global rather than printing,
because elision calls it per character and a subshell per call is far too slow.

**The statusline runs under bash 3.2.** macOS still ships 3.2.57 as `/bin/bash`,
and the statusline is invoked as `bash <script>`. That matters here because
`printf '%d' "'X"` is version-dependent:

| bash   | `printf '%d' "'📁"` | what it is                    |
| ------ | ------------------- | ----------------------------- |
| 3.2    | `-16`               | first UTF-8 byte, signed char |
| 4.4+   | `128193`            | the codepoint                 |

Read naively, 3.2 measures every icon as 1 column instead of 2, which is a
9-column error per row and silently un-does the whole design. Both forms are
handled: a negative value yields the UTF-8 sequence length, which is enough —
every 4-byte sequence is an emoji and therefore 2 columns, and the 2-column
characters that encode in 3 bytes (`⏳`, `⭐`, `⚡`, …) are matched against an
explicit list.

Known limitations, both acceptable here: CJK text measures as 1 column under
bash 3.2, and ZWJ sequences (👨‍💻) over-count everywhere.

Two related fixes fall out of this section. Colours become real escapes
(`$'\e[…m'`) and rows print with `%s` instead of `%b` — the old `%b` path
interpreted backslash escapes in the values themselves. Only a directory can
reach it — git forbids backslashes in ref names — so it takes a path containing
a literal `\` to see it, and then the path renders wrong. And the
`(( ))` arithmetic never sees a bare `0x…` that bash 3.2 can't parse.

## Width detection

`WIDTH_OVERRIDE` → `COLUMNS` → `tput cols` → `80`. One column reserved so the row
never sits flush against the edge.

## Segment registry

Each segment becomes a `seg_<name>()` function returning its rendered string, or
empty when it should hide (the existing self-hiding behaviour for on-call and
MemPalace is unchanged). Rows are assembled by iterating the configured name
lists, replacing the hardcoded `join_segs` calls.

Registry names: `dir`, `branch`, `model`, `usage5h`, `usage7d`, `ctx`, `tokens`,
`oncall`, `mempalace`, `version`, `session`.

This refactor is the bulk of the diff and is what makes row composition a
one-word config edit.

## Configuration

Optional `~/.claude/statusline.conf`, sourced if present. Precedence:
**env var > conf file > built-in default**, so per-run overrides such as
`SHOW_USAGE=0` keep working.

The three toggles that today sit inline at the top of the script
(`SHOW_USAGE`, `SHOW_SESSION_ID`, `SHOW_SESSION_TOKENS`) move here — the conf
file becomes the single place a user edits, and the script stops carrying
settings in its header. Mechanically: source the conf first, then apply every
default in one `${VAR:-default}` block, so an absent conf file changes nothing
and env vars still win. A commented example conf ships alongside, listing every
tunable at its default.

```sh
ROW1_SEGMENTS="dir branch"
ROW2_SEGMENTS="oncall model usage5h usage7d ctx tokens mempalace session version"
ROW3_SEGMENTS=""    # an escape hatch, not a default

FLEX_SEGMENTS="dir branch"
DROP_ORDER="version session mempalace tokens"

DIR_ELIDE=head      # head | tail | none
BRANCH_ELIDE=tail   # head | tail | none
MIN_FIELD=12        # minimum rendered width of a flex segment, icon included

WIDTH_OVERRIDE=     # blank = use COLUMNS

SHOW_USAGE=1
SHOW_SESSION_ID=1
SHOW_SESSION_TOKENS=1
```

Sourced shell rather than JSON: no parse step on a path that runs on every
render, and no new failure mode in a script that must never fail. `jq` is already
a dependency, but a config parse per render is cost without benefit here.

A name in `ROW*_SEGMENTS` with no matching `seg_` function is skipped silently —
a typo must degrade the statusline, never break it.

A row whose segment list is empty, or whose segments all render empty, prints no
line at all rather than a blank one.

### Removing segments

Listing only the wanted names is the whole mechanism. The current way to do this
is to re-prompt Claude to regenerate the script with a subset of segments, which
is why installs drift apart and can't pick up upstream fixes. Instead:

```sh
ROW1_SEGMENTS="model ctx"
ROW2_SEGMENTS=""
```

One line, reversible, and the script itself stays byte-identical to upstream.

### Adding segments

Because the conf is sourced shell and rows are a name→function registry, a user
adds a segment by defining one function in their own conf file and naming it in a
row:

```sh
seg_pr() {
  local n
  n=$(gh pr view --json number -q .number 2>/dev/null) || return 0
  [[ -n "${n}" ]] && printf '%s🔀 #%s%s' "${GIT_CLR}" "${n}" "${RST}"
}

ROW2_SEGMENTS="model usage5h usage7d ctx pr session version"
DROP_ORDER="version session pr"
```

The contract:

- Define `seg_<name>()`; print the rendered string, print nothing to hide.
- Any name can appear in any row list, in `DROP_ORDER`, and in `FLEX_SEGMENTS`
  to make it elidable. Custom segments are not special-cased anywhere.
- The palette vars (`GIT_CLR`, `DIR_CLR`, `MODEL_CLR`, `RST`, …) and the helpers
  `dwidth`, `fmt_tokens`, `pct_color`, `file_mtime` are in scope, so a custom
  segment can match the built-ins without copying code.
- Every segment call is wrapped so a non-zero exit or an error can't take the
  statusline down.

Two things stay the author's responsibility, and the shipped example conf says so
next to the `seg_pr` sample: **cache anything expensive** — this runs on every
render, and the built-ins model the pattern with their 2-minute and 60-second
file caches — and **bound anything that touches the network**, since a hanging
call stalls the whole line. The `gh` call above is the wrong thing to copy
verbatim for that reason; it is shown with the caching note attached.

## Testing

The script had no tests and this change is entirely arithmetic. `statusline-test.sh`
builds throwaway git repos so dir and branch are real, renders through the script
at a range of widths, and measures each emitted row independently in Python — a
second implementation of the width rule, so a bug in `_dwidth` cannot mark its own
homework. `-v` prints every render under a column ruler. It never touches the
network and never reads the real conf file.

It earned its keep immediately: it is what caught the bash 3.2 `printf` behaviour
above, as a consistent 3-column overflow on exactly the rows containing a
flexible segment.

The suite has three layers.

**Unit.** The pure helpers are reachable on their own: sourcing the script with
`STATUSLINE_LIB=1` returns before any I/O, after the measuring, elision, packing
and formatting functions are defined. This is a small restructure that pays for itself —
the bash 3.2 defect was found through a downstream symptom, and a direct
assertion on `_dwidth "📁" == 2` would have named it immediately.

**Behaviour.** Fitting is necessary but not sufficient: a row can fit and still
be useless. These assert the promises this design actually makes — the ticket key
survives path elision, `*`/`↑N` survives branch elision, `version` drops before
`session`, a short branch beside a long path is left untouched, an environment
variable beats the conf file, and segments hide when their data is absent.

**Fit.** Widths 60 / 80 / 99 / 120 / 200 × {short dir + short branch, long
worktree dir + long branch}, plus the configs that break a statusline in a way
the user can't diagnose: an unknown segment name, a custom segment that exits
non-zero, a custom segment that renders, an empty row, the minimal `model ctx`
config, every segment forced onto one row, and elision disabled entirely. The
last is asserted to *overflow* — nothing on row 1 is droppable and the config
asked for no truncation, so overflowing is correct and the harness says so rather
than quietly passing.

103 cases, all passing, under both bash 3.2.57 and bash 5.3.15. The harness
renders with the same interpreter that runs it, so the two generations really
do take their different paths through `_dwidth` — verified: 3.2 reports `-16`
and takes the byte-lead branch, 5.3 reports `128193` and takes the codepoint
branch, and both measure 📁 as 2 columns and … as 1.

The behaviour layer earned its keep on the first run by failing: the conf file
was beating environment variables, the exact opposite of the precedence this
document, the README and the example conf all promise. A conf assigns
unconditionally, so `${VAR-default}` only ever guarded the default — meaning the
documented `SHOW_USAGE=0 claude` one-off silently did nothing for anyone who had
that setting in their conf. The environment is now snapshotted before the conf is
sourced and restored after.

`shellcheck --enable=all` is clean on the script, the harness and the example
conf. The script keeps its existing directives for intentionally masked exit
codes; the harness and conf carry a few for deliberately-unexpanded snippets, a
sourced file's "unused" variables, and helpers whose exit status isn't what's
under test.

## Artifact

The upstream copy is published elsewhere and cannot be updated from here, so
these changes land locally and are offered back as a patch. Its documentation —
the example render, the segment table and the embedded script — would need the
same updates, plus a section for `statusline.conf`. That is the upstream
author's call.

## Out of scope

- Collapsing the redundancy when a worktree's last path component equals the
  branch name. Tempting, but it is magic that misfires whenever they differ.
- A third row, or any dynamic row count.
- Restyling colours or the existing usage/context thresholds.
