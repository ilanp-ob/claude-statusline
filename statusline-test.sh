#!/usr/bin/env bash
# Test suite for statusline-shared.sh.
#
#   ./statusline-test.sh          # run everything
#   ./statusline-test.sh -v       # also print each render under a column ruler
#
# Three layers:
#   unit       the pure helpers, sourced directly via STATUSLINE_LIB=1
#   behaviour  what a rendered row must say — the promises the design makes
#   fit        every row stays inside the terminal, across widths and configs
#
# Renders run in a scrubbed environment (env -i) against throwaway git repos, so
# dir and branch are real. Never touches the network, never reads your real conf.
#
# shellcheck disable=SC2016  # the conf snippets are shell source passed to the
#                            # script under test, not expressions to expand here
# shellcheck disable=SC2154  # DW and EL are set by the sourced helpers
# shellcheck disable=SC2312  # a helper's exit status is not what's under test

set -uo pipefail

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/statusline-shared.sh}"
VERBOSE=0
[[ "${1:-}" = "-v" ]] && VERBOSE=1

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT

PASS=0
FAIL=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "${1}"; PASS=$(( PASS + 1 )); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n       %s\n' "${1}" "${2}"; FAIL=$(( FAIL + 1 )); }

# --- Fixtures ---------------------------------------------------------------
mk_repo() { # path branch [dirty]
  mkdir -p "${1}"
  git -C "${1}" init -q 2>/dev/null
  git -C "${1}" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null
  git -C "${1}" checkout -q -b "${2}" 2>/dev/null
  [[ -n "${3:-}" ]] && touch "${1}/uncommitted"
}

SHORT_DIR="${TMP}/app"
LONG_DIR="${TMP}/code/worktrees/platform/PROJ-4821-rework-session-expiry-banner"
LONG_DIR_SHORT_BR="${TMP}/code/worktrees/platform/PROJ-9137-collapse-duplicate-audit-rows"
PLAIN_DIR="${TMP}/not-a-repo"
LONG_BR="team-platform/feature/PROJ-4821-rework-session-expiry-banner"

mk_repo "${SHORT_DIR}" "main"
mk_repo "${LONG_DIR}" "${LONG_BR}" dirty
mk_repo "${LONG_DIR_SHORT_BR}" "main"
mkdir -p "${PLAIN_DIR}"

payload() { # cwd
  cat <<JSON
{"model":{"display_name":"Opus 5"},"version":"2.1.226",
 "context_window":{"used_percentage":13,"total_input_tokens":120000,"total_output_tokens":9000},
 "workspace":{"current_dir":"${1}"},"session_id":"016ec79e-ca97-4043-b1c0-3a79956b2b7f",
 "transcript_path":""}
JSON
}

render() { # width conf cwd [VAR=val ...]
  local width=$1 conf=$2 cwd=$3; shift 3
  printf '%s\n' "${conf}" > "${TMP}/conf"
  payload "${cwd}" | env -i \
    HOME="${HOME}" PATH="${PATH}" TERM=xterm-256color LANG="${LANG:-en_US.UTF-8}" \
    STATUSLINE_CONF="${TMP}/conf" WIDTH_OVERRIDE="${width}" SHOW_USAGE=0 \
    "$@" bash "${SCRIPT}" 2>&1
}

plain() { sed $'s/\033\\[[0-9;]*[A-Za-z]//g'; }
row()   { sed -n "${1}p"; }

measure() { python3 -c '
import sys, re, unicodedata
s = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", sys.stdin.read().rstrip("\n"))
n = 0
for ch in s:
    if ch in "️‍": continue
    n += 2 if unicodedata.east_asian_width(ch) in "WF" or 0x1F300 <= ord(ch) <= 0x1FAFF else 1
print(n)
'; }

ruler() { printf '\033[2m%*s\033[0m\n' "${1}" '' | tr ' ' '-'; }

# =============================================================================
echo
echo "== unit: the pure helpers =="

# shellcheck source=/dev/null
STATUSLINE_CONF=/dev/null STATUSLINE_LIB=1 . "${SCRIPT}" </dev/null

eq() { # label expected actual
  if [[ "${2}" = "${3}" ]]; then ok "${1}"; else bad "${1}" "expected '${2}', got '${3}'"; fi
}

_dwidth "abc";                 eq "_dwidth ascii"              3  "${DW}"
_dwidth "📁";                  eq "_dwidth emoji is 2 cols"    2  "${DW}"
_dwidth "⏳";                  eq "_dwidth 3-byte wide is 2"   2  "${DW}"
_dwidth "🎟️";                  eq "_dwidth ignores VS16"       2  "${DW}"
_dwidth "…";                   eq "_dwidth ellipsis is 1"      1  "${DW}"
_dwidth $'\e[38;5;117mabc\e[0m'; eq "_dwidth ignores ANSI"     3  "${DW}"
_dwidth "📁 Ctx: 13%";         eq "_dwidth mixed run"         11  "${DW}"

_elide_tail "abcdefghij" 6;    eq "_elide_tail keeps the head" "abcde…" "${EL}"
_elide_tail "abc" 10;          eq "_elide_tail no-op when it fits" "abc" "${EL}"
_elide_head "abcdefghij" 6;    eq "_elide_head keeps the tail" "…fghij" "${EL}"
_elide_head "abc" 10;          eq "_elide_head no-op when it fits" "abc" "${EL}"

_elide_head_path "/aaa/bbb/ccc/ddd" 9;  eq "_elide_head_path cuts on a /" "…/ccc/ddd" "${EL}"
_elide_head_path "/aaa/bbbbbbbbbbbbbb" 8; eq "_elide_head_path keeps the last component's head" "…/bbbbb…" "${EL}"

eq "_waterfill leaves a short field alone" 18 "$(_waterfill "40 12" 30)"
eq "_waterfill splits two long fields"     15 "$(_waterfill "40 40" 30)"
eq "_waterfill no-op when everything fits" 10 "$(_waterfill "10 10" 90)"
eq "_waterfill floors at MIN_FIELD"        12 "$(_waterfill "100 100" 4)"

# =============================================================================
echo
echo "== behaviour: what a row has to say =="

has() { # label output needle
  if [[ "${2}" == *"${3}"* ]]; then ok "${1}"; else bad "${1}" "expected to find '${3}' in: ${2}"; fi
}
hasnt() { # label output needle
  if [[ "${2}" != *"${3}"* ]]; then ok "${1}"; else bad "${1}" "expected NOT to find '${3}' in: ${2}"; fi
}

out=$(render 99 '' "${LONG_DIR}" | plain)
has   "ticket key survives path elision"        "$(row 1 <<< "${out}")" "PROJ-4821"
has   "dirty marker survives branch elision"    "$(row 1 <<< "${out}")" "…*"
has   "path is marked as elided"                "$(row 1 <<< "${out}")" "…/"

out=$(render 99 '' "${LONG_DIR_SHORT_BR}" | plain)
has   "short branch beside a long path is intact" "$(row 1 <<< "${out}")" "🌿 main"
hasnt "short branch beside a long path is not cut" "$(row 1 <<< "${out}")" "mai…"

out=$(render 60 '' "${LONG_DIR}" | plain)
hasnt "version drops before session"            "${out}" "v2.1.226"
has   "session outlives version"                "${out}" "016ec79e"

out=$(render 200 'DIR_ELIDE=none' "${LONG_DIR}" | plain)
has   "DIR_ELIDE=none leaves the path whole"    "${out}" "PROJ-4821-rework-session-expiry-banner"

out=$(render 99 'ROW1_SEGMENTS="dir"' "${LONG_DIR}" ROW1_SEGMENTS="model" | plain)
has   "env var beats the conf file"             "${out}" "🤖"
hasnt "env var beats the conf file (dir gone)"  "${out}" "📁"

out=$(render 99 '' "${PLAIN_DIR}" | plain)
hasnt "no branch segment outside a git repo"    "${out}" "🌿"

out=$(render 99 '' "${LONG_DIR}" | plain)
hasnt "tokens segment hides at zero"            "${out}" "🎟"
hasnt "on-call hides without its state file"    "${out}" "🔴"

out=$(render 99 'ROW1_SEGMENTS="dir"
ROW2_SEGMENTS=""' "${LONG_DIR}")
eq    "an empty row prints no line" 1 "$(printf '%s' "${out}" | grep -c '')"

# =============================================================================
echo
echo "== fit: every row inside the terminal =="

fits() { # label width conf cwd [expect-overflow]
  local label=$1 width=$2 conf=$3 cwd=$4 expect_over=${5:-0} out row w bad_row=0
  out=$(render "${width}" "${conf}" "${cwd}")

  if [[ -z "${out}" ]] && [[ "${conf}" != *'ROW1_SEGMENTS=""'* ]]; then
    bad "${label} (w=${width})" "no output at all"; return
  fi

  (( VERBOSE )) && ruler "${width}"
  while IFS= read -r row; do
    [[ -n "${row}" ]] || continue
    w=$(printf '%s' "${row}" | measure)
    (( w > width )) && bad_row=1
    (( VERBOSE )) && { printf '%s\n' "${row}"; printf '    \033[2m^ %s cols (limit %s)\033[0m\n' "${w}" "${width}"; }
  done <<< "${out}"

  if (( bad_row != expect_over )); then
    if (( expect_over )); then bad "${label} (w=${width})" "expected overflow, got a fitting row"
    else bad "${label} (w=${width})" "a row exceeds ${width} columns"; fi
  else
    ok "${label} (w=${width})$( (( expect_over )) && printf ' — overflow, as configured')"
  fi
}

for w in 60 80 99 120 200; do
  fits "short dir + short branch"           "${w}" '' "${SHORT_DIR}"
  fits "long worktree dir + long branch"    "${w}" '' "${LONG_DIR}"
done

fits "unknown segment name"      99 'ROW1_SEGMENTS="dir nosuchsegment branch"' "${LONG_DIR}"
fits "custom segment that fails" 99 'seg_boom() { return 3; }
ROW1_SEGMENTS="dir boom branch"'  "${LONG_DIR}"
fits "custom segment, non-empty" 99 'seg_hi() { printf "%s🔀 #4821%s" "${GIT_CLR}" "${RST}"; }
ROW2_SEGMENTS="model ctx hi"'     "${LONG_DIR}"
fits "empty row 1"               99 'ROW1_SEGMENTS=""'                         "${LONG_DIR}"
fits "minimal config"            99 'ROW1_SEGMENTS="model ctx"
ROW2_SEGMENTS=""'                 "${LONG_DIR}"
fits "everything on one row"     99 'ROW1_SEGMENTS="dir branch model ctx session version"
ROW2_SEGMENTS=""'                 "${LONG_DIR}"
# Elision off and nothing on row 1 is droppable, so overflowing is the correct
# answer here — the config asked for no truncation.
fits "no elision allowed"        60 'DIR_ELIDE=none
BRANCH_ELIDE=none'                "${LONG_DIR}" 1

echo
printf '%s passed, %s failed\n\n' "${PASS}" "${FAIL}"
(( FAIL == 0 ))
