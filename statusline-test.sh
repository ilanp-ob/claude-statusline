#!/usr/bin/env bash
# Test harness for statusline-shared.sh.
#
#   ./statusline-test.sh          # run the matrix, assert every row fits
#   ./statusline-test.sh -v       # also print each render under a column ruler
#
# Builds throwaway git repos so dir and branch are real, then renders at a range
# of widths and checks the display width of every emitted row against the width
# under test. Never touches the network (SHOW_USAGE=0) or your real conf.
#
# shellcheck disable=SC2016  # the conf snippets are shell source passed to the
#                            # script under test, not expressions to expand here

set -uo pipefail

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/statusline-shared.sh}"
VERBOSE=0
[[ "${1:-}" = "-v" ]] && VERBOSE=1

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT

# --- Fixtures ---------------------------------------------------------------
mk_repo() { # path branch
  mkdir -p "${1}"
  git -C "${1}" init -q 2>/dev/null
  git -C "${1}" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null
  git -C "${1}" checkout -q -b "${2}" 2>/dev/null
}

SHORT_DIR="${TMP}/app"
LONG_DIR="${TMP}/code/worktrees/platform/PROJ-4821-rework-session-expiry-banner"
SHORT_BR="main"
LONG_BR="team-platform/feature/PROJ-4821-rework-session-expiry-banner"

mk_repo "${SHORT_DIR}" "${SHORT_BR}"
mk_repo "${LONG_DIR}" "${LONG_BR}"

payload() { # cwd
  cat <<JSON
{"model":{"display_name":"Opus 5"},"version":"2.1.226",
 "context_window":{"used_percentage":13,"total_input_tokens":120000,"total_output_tokens":9000},
 "workspace":{"current_dir":"${1}"},"session_id":"016ec79e-ca97-4043-b1c0-3a79956b2b7f",
 "transcript_path":""}
JSON
}

# --- Column-accurate width check (test-only; the script has its own) ---------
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

PASS=0; FAIL=0
check() { # label width conf-extra cwd [expect-overflow]
  local label=$1 width=$2 conf=$3 cwd=$4 expect_over=${5:-0} out row w
  local conf_file="${TMP}/conf"
  printf '%s\n' "${conf}" > "${conf_file}"

  out=$(payload "${cwd}" | env -i \
        HOME="${HOME}" PATH="${PATH}" TERM=xterm-256color LANG="${LANG:-en_US.UTF-8}" \
        STATUSLINE_CONF="${conf_file}" WIDTH_OVERRIDE="${width}" SHOW_USAGE=0 \
        bash "${SCRIPT}" 2>&1)

  if [[ -z "${out}" ]] && [[ "${conf}" != *'ROW1_SEGMENTS=""'* ]]; then
    printf '  \033[31mFAIL\033[0m %-38s w=%-4s (no output)\n' "${label}" "${width}"
    FAIL=$(( FAIL + 1 )); return
  fi

  local bad=0
  while IFS= read -r row; do
    [[ -n "${row}" ]] || continue
    w=$(printf '%s' "${row}" | measure)
    (( w > width )) && bad=1
    if (( VERBOSE )); then
      printf '%s\n' "${row}"
      printf '    \033[2m^ %s cols (limit %s)\033[0m\n' "${w}" "${width}"
    fi
  done <<< "${out}"

  if (( bad != expect_over )); then
    if (( expect_over )); then
      printf '  \033[31mFAIL\033[0m %-38s w=%-4s (expected overflow, got a fitting row)\n' "${label}" "${width}"
    else
      printf '  \033[31mFAIL\033[0m %-38s w=%-4s (row exceeds width)\n' "${label}" "${width}"
    fi
    FAIL=$(( FAIL + 1 ))
  else
    printf '  \033[32mok\033[0m   %-38s w=%s%s\n' "${label}" "${width}" \
      "$( (( expect_over )) && printf ' (overflow, as configured)')"
    PASS=$(( PASS + 1 ))
  fi
}

DEFAULT_CONF=''

echo
echo "== width matrix, default config =="
for w in 60 80 99 120 200; do
  (( VERBOSE )) && ruler "${w}"
  check "short dir + short branch" "${w}" "${DEFAULT_CONF}" "${SHORT_DIR}"
  check "long worktree dir + long branch" "${w}" "${DEFAULT_CONF}" "${LONG_DIR}"
done

echo
echo "== config: degenerate and hostile =="
check "unknown segment name"      99 'ROW1_SEGMENTS="dir nosuchsegment branch"' "${LONG_DIR}"
check "custom segment that fails" 99 'seg_boom() { return 3; }
ROW1_SEGMENTS="dir boom branch"'  "${LONG_DIR}"
check "custom segment, non-empty" 99 'seg_hi() { printf "%s🔀 #4821%s" "${GIT_CLR}" "${RST}"; }
ROW2_SEGMENTS="model ctx hi"'     "${LONG_DIR}"
check "empty row 1"               99 'ROW1_SEGMENTS=""'                         "${LONG_DIR}"
check "minimal config (model + ctx)" 99 'ROW1_SEGMENTS="model ctx"
ROW2_SEGMENTS=""'                 "${LONG_DIR}"
# Elision off and nothing on row 1 is droppable, so overflowing is the correct
# answer here — the config asked for no truncation.
check "no elision allowed"        60 'DIR_ELIDE=none
BRANCH_ELIDE=none'                "${LONG_DIR}" 1
check "everything on one row"     99 'ROW1_SEGMENTS="dir branch model ctx session version"
ROW2_SEGMENTS=""'                 "${LONG_DIR}"

echo
printf '%s passed, %s failed\n\n' "${PASS}" "${FAIL}"
(( FAIL == 0 ))
