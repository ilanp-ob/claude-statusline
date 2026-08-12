#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Test suite for statusline-shared.sh.
#
#   ./statusline-test.sh          # run everything
#   ./statusline-test.sh -v       # also print each render under a column ruler
#   ./statusline-test.sh elide    # only cases whose name contains "elide"
#
# Three layers:
#   unit       the pure helpers, sourced directly via STATUSLINE_LIB=1
#   behaviour  what a rendered row must say — the promises the design makes
#   fit        every row stays inside the terminal, across widths and configs
#
# Renders run against throwaway git repos in a scrubbed environment (env -i)
# with HOME pointed at a fixture directory, so nothing reads or writes your real
# ~/.cache, ~/.claude or ~/.mempalace. Never touches the network.
#
# shellcheck disable=SC2016  # the conf snippets are shell source passed to the
#                            # script under test, not expressions to expand here
# shellcheck disable=SC2154  # DW and EL are set by the sourced helpers
# shellcheck disable=SC2312  # a helper's exit status is not what's under test
# shellcheck disable=SC2013  # variable names never contain spaces

set -uo pipefail

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/statusline-shared.sh}"

# Renders run under the same interpreter as this harness, so
# `/opt/homebrew/bin/bash statusline-test.sh` really does test bash 5 rather
# than shelling out to whatever `bash` PATH happens to resolve to. macOS ships
# 3.2.57 and everything else ships 5.x; the script supports both, so both are
# worth running before believing it.
BASH_BIN="${BASH_BIN:-${BASH:-bash}}"

VERBOSE=0
FILTER=""
for _arg in "$@"; do
  case "${_arg}" in
    -v) VERBOSE=1 ;;
    -*) printf 'unknown option: %s\n' "${_arg}" >&2; exit 2 ;;
    *)  FILTER="${_arg}" ;;
  esac
done

# Is this case selected? With no filter, everything is. Cases that aren't
# selected are neither run nor counted, so a filtered tally says nothing about
# the cases it skipped.
_selected() { [[ -z "${FILTER}" ]] || [[ "${1}" == *"${FILTER}"* ]]; }

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT

FAKE_HOME="${TMP}/home"
mkdir -p "${FAKE_HOME}/.cache"

PASS=0
FAIL=0
ok()  { _selected "${1}" || return 0; printf '  \033[32mok\033[0m   %s\n' "${1}"; PASS=$(( PASS + 1 )); }
bad() { _selected "${1}" || return 0; printf '  \033[31mFAIL\033[0m %s\n       %s\n' "${1}" "${2}"; FAIL=$(( FAIL + 1 )); }

# --- Fixtures ---------------------------------------------------------------
git_q() { git -C "${1}" -c user.email=t@t -c user.name=t "${@:2}"; }

mk_repo() { # path branch [dirty]
  mkdir -p "${1}"
  git -C "${1}" init -q 2>/dev/null
  git_q "${1}" commit -q --allow-empty -m init 2>/dev/null
  git -C "${1}" checkout -q -b "${2}" 2>/dev/null
  [[ -n "${3:-}" ]] && touch "${1}/uncommitted"
}

SHORT_DIR="${TMP}/app"
LONG_DIR="${TMP}/code/worktrees/platform/PROJ-4821-rework-session-expiry-banner"
LONG_DIR_SHORT_BR="${TMP}/code/worktrees/platform/PROJ-9137-collapse-duplicate-audit-rows"
PLAIN_DIR="${TMP}/not-a-repo"
TRACKED_DIR="${TMP}/tracked"
DETACHED_DIR="${TMP}/detached"
LONG_BR="team-platform/feature/PROJ-4821-rework-session-expiry-banner"

mk_repo "${SHORT_DIR}" "main"
mk_repo "${LONG_DIR}" "${LONG_BR}" dirty
mk_repo "${LONG_DIR_SHORT_BR}" "main"
mkdir -p "${PLAIN_DIR}"

# A branch with an upstream, two commits ahead and one behind, so git_state
# renders its widest form (" ↑2 ↓1") — that string feeds the branch width maths.
BARE="${TMP}/remote.git"
git init -q --bare "${BARE}"
git clone -q "${BARE}" "${TRACKED_DIR}" 2>/dev/null
git_q "${TRACKED_DIR}" commit -q --allow-empty -m base
git -C "${TRACKED_DIR}" branch -q -M main
git -C "${TRACKED_DIR}" push -q -u origin main 2>/dev/null
git clone -q "${BARE}" "${TMP}/other" 2>/dev/null
# The bare repo's HEAD was fixed at init, before main existed, so this clone
# checks out whatever init.defaultBranch says instead — usually master. Without
# this the push below fails with "src refspec main does not match any", no
# behind-commit is ever created, and the ↓1 assertions fail.
git -C "${TMP}/other" checkout -q main 2>/dev/null
git_q "${TMP}/other" commit -q --allow-empty -m theirs
git -C "${TMP}/other" push -q origin main 2>/dev/null
git_q "${TRACKED_DIR}" commit -q --allow-empty -m mine1
git_q "${TRACKED_DIR}" commit -q --allow-empty -m mine2
git -C "${TRACKED_DIR}" fetch -q origin 2>/dev/null

HOME_DIR="${FAKE_HOME}/projects/dashboard"
mk_repo "${HOME_DIR}" "main"

mk_repo "${DETACHED_DIR}" "main"
git -C "${DETACHED_DIR}" checkout -q --detach 2>/dev/null

# A transcript whose assistant turns sum to 479,000 tokens.
TRANSCRIPT="${TMP}/session.jsonl"
cat > "${TRANSCRIPT}" <<'JSONL'
{"type":"assistant","message":{"usage":{"input_tokens":300000,"output_tokens":9000,"cache_creation_input_tokens":70000}}}
{"type":"user","message":{"usage":{"input_tokens":999999}}}
{"type":"assistant","message":{"usage":{"input_tokens":100000,"output_tokens":0,"cache_creation_input_tokens":0}}}
JSONL

# On-call and MemPalace both render times relative to now ("scan 1m ago",
# "now"), so their fixtures are built immediately before the assertions that
# read them. Created once at start-up they roll over mid-run and the tests
# flake, which took a slow run to notice.
ONCALL_FIXTURE="${TMP}/oncall.json"
ONCALL_STALE="${TMP}/oncall-stale.json"
MEMPALACE_FIXTURE="${TMP}/palace/chroma.sqlite3"

make_personal_fixtures() {
  # On-call state: a shift started two hours ago, scanned a minute ago. sessionPid
  # is omitted so the segment doesn't restrict itself to one Claude instance.
  cat > "${ONCALL_FIXTURE}" <<JSON
  {"shiftStart":"$(date -u -r $(( $(date +%s) - 7200 )) +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -d @$(( $(date +%s) - 7200 )) +%Y-%m-%dT%H:%M:%S)",
   "interval":"30m","channels":{"alerts":{"lastScan":$(( $(date +%s) - 60 ))}}}
JSON
  # The same shift, but last scanned well past its interval — should warn.
  sed "s/$(( $(date +%s) - 60 ))/$(( $(date +%s) - 7000 ))/" "${ONCALL_FIXTURE}" > "${ONCALL_STALE}"

  # A memory palace: 36,379 drawers across 4 wings and 11 rooms.
  mkdir -p "${TMP}/palace"
  sqlite3 "${MEMPALACE_FIXTURE}" "
    CREATE TABLE embeddings (id INTEGER PRIMARY KEY);
    CREATE TABLE embedding_metadata (id INTEGER, key TEXT, string_value TEXT);
    WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x < 36379)
      INSERT INTO embeddings SELECT x FROM n;
    INSERT INTO embedding_metadata (id,key,string_value)
      SELECT x,'wing','wing-'||(x%4) FROM (WITH RECURSIVE m(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM m WHERE x<40) SELECT x FROM m);
    INSERT INTO embedding_metadata (id,key,string_value)
      SELECT x,'room','room-'||(x%11) FROM (WITH RECURSIVE m(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM m WHERE x<40) SELECT x FROM m);
    INSERT INTO embedding_metadata (id,key,string_value) VALUES (1,'filed_at','$(date -u +%Y-%m-%dT%H:%M:%S)');
  " 2>/dev/null
}

payload() { # cwd [transcript]
  cat <<JSON
{"model":{"display_name":"Opus 5"},"version":"2.1.226",
 "context_window":{"used_percentage":13,"total_input_tokens":120000,"total_output_tokens":9000},
 "workspace":{"current_dir":"${1}"},"session_id":"016ec79e-ca97-4043-b1c0-3a79956b2b7f",
 "rate_limits":{"five_hour":{"used_percentage":29,"resets_at":1893456000},
                "seven_day":{"used_percentage":85,"resets_at":1893456000}},
 "transcript_path":"${2:-}"}
JSON
}

run() { # width [VAR=val ...]  — payload on stdin
  local width=$1; shift
  env -i HOME="${FAKE_HOME}" PATH="${PATH}" TERM=xterm-256color LANG="${LANG:-en_US.UTF-8}" \
    STATUSLINE_CONF="${TMP}/conf" WIDTH_OVERRIDE="${width}" SHOW_USAGE=0 \
    "$@" "${BASH_BIN}" "${SCRIPT}" 2>&1
}
render() { # width conf cwd [VAR=val ...]
  local width=$1 conf=$2 cwd=$3; shift 3
  printf '%s\n' "${conf}" > "${TMP}/conf"
  payload "${cwd}" | run "${width}" "$@"
}
render_json() { # width conf raw-json [VAR=val ...]
  local width=$1 conf=$2 json=$3; shift 3
  printf '%s\n' "${conf}" > "${TMP}/conf"
  printf '%s' "${json}" | run "${width}" "$@"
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
_dwidth "↑2 ↓1";               eq "_dwidth arrows are 1 col"   5  "${DW}"
_dwidth $'\e[38;5;117mabc\e[0m'; eq "_dwidth ignores ANSI"     3  "${DW}"
_dwidth "📁 Ctx: 13%";         eq "_dwidth mixed run"         11  "${DW}"

_elide_tail "abcdefghij" 6;    eq "_elide_tail keeps the head" "abcde…" "${EL}"
_elide_tail "abc" 10;          eq "_elide_tail no-op when it fits" "abc" "${EL}"
_elide_head "abcdefghij" 6;    eq "_elide_head keeps the tail" "…fghij" "${EL}"
_elide_head "abc" 10;          eq "_elide_head no-op when it fits" "abc" "${EL}"

_elide_head_path "/aaa/bbb/ccc/ddd" 9;    eq "_elide_head_path cuts on a /" "…/ccc/ddd" "${EL}"
_elide_head_path "/aaa/bbbbbbbbbbbbbb" 8; eq "_elide_head_path keeps the last component's head" "…/bbbbb…" "${EL}"

eq "_waterfill leaves a short field alone" 18 "$(_waterfill "40 12" 30)"
eq "_waterfill splits two long fields"     15 "$(_waterfill "40 40" 30)"
eq "_waterfill no-op when everything fits" 10 "$(_waterfill "10 10" 90)"
eq "_waterfill floors at MIN_FIELD"        12 "$(_waterfill "100 100" 4)"

eq "fmt_tokens under 1k"    "940"    "$(fmt_tokens 940)"
eq "fmt_tokens thousands"   "479.0k" "$(fmt_tokens 479000)"
eq "fmt_tokens millions"    "1.2M"   "$(fmt_tokens 1250000)"

eq "pct_color low tier"  "lo" "$(pct_color 12 lo mid hi)"
eq "pct_color mid tier"  "mid" "$(pct_color 50 lo mid hi)"
eq "pct_color high tier" "hi" "$(pct_color 80 lo mid hi)"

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
has   "dirty marker survives branch elision"    "$(row 1 <<< "${out}")" "… *"
has   "path is marked as elided"                "$(row 1 <<< "${out}")" "…/"

out=$(render 99 '' "${LONG_DIR_SHORT_BR}" | plain)
has   "short branch beside a long path is intact"  "$(row 1 <<< "${out}")" "🌿 main"
hasnt "short branch beside a long path is not cut" "$(row 1 <<< "${out}")" "mai…"

out=$(render 60 '' "${LONG_DIR}" | plain)
hasnt "version drops before session"            "${out}" "v2.1.226"
has   "session outlives version"                "${out}" "016ec79e"

# Once a drop frees columns they belong to the flexible segments, which have to
# widen back into them. Getting this wrong leaves the row visibly short while
# every other assertion still passes, so measure it: at 60 the correct row uses
# 58 of 59 columns, and the failure mode used 50.
for _w in 60 70 80; do
  _used=$(printf '%s' "$(render "${_w}" '' "${LONG_DIR}" | row 1)" | measure)
  if (( _used >= _w - 6 )); then
    ok "width ${_w}: freed columns are reclaimed (used ${_used}/$(( _w - 1 )))"
  else
    bad "width ${_w}: freed columns are reclaimed" "used only ${_used} of $(( _w - 1 ))"
  fi
done

out=$(render 200 'DIR_ELIDE=none' "${LONG_DIR}" | plain)
has   "DIR_ELIDE=none leaves the path whole"    "${out}" "PROJ-4821-rework-session-expiry-banner"

out=$(render 99 'ROW1_SEGMENTS="dir"' "${LONG_DIR}" ROW1_SEGMENTS="model" | plain)
has   "env var beats the conf file"             "${out}" "🤖"
hasnt "env var beats the conf file (dir gone)"  "${out}" "📁"

out=$(render 99 '' "${PLAIN_DIR}" | plain)
hasnt "no branch segment outside a git repo"    "${out}" "🌿"

# Every other fixture lives outside HOME, so nothing exercised the ~ shortening
# until bash 5.2 quietly broke it by tilde-expanding the replacement string.
out=$(render 200 '' "${HOME_DIR}" | plain)
has   "home is shortened to ~"                  "${out}" "📁 ~/projects/dashboard"
hasnt "home is not spelled out in full"         "${out}" "${FAKE_HOME}"

out=$(render 99 '' "${LONG_DIR}" | plain)
hasnt "tokens segment hides at zero"            "${out}" "🎟"
hasnt "on-call hides without its state file"    "${out}" "🔴"
hasnt "mempalace hides without its database"    "${out}" "🏛"

# --- the two personal segments, pointed at fixtures ---
make_personal_fixtures
out=$(render 200 '' "${LONG_DIR}" ONCALL_STATE_FILE="${ONCALL_FIXTURE}" | plain)
has   "on-call renders from its state file"     "${out}" "🔴 on-call"
has   "on-call shows the shift duration"        "${out}" "2h0m"
has   "on-call shows the last scan age"         "${out}" "scan 1m ago"
has   "on-call shows the interval"              "${out}" "30m"
has   "a scan within its interval is healthy"   "${out}" "✓"

out=$(render 200 '' "${LONG_DIR}" ONCALL_STATE_FILE="${ONCALL_STALE}" | plain)
has   "an overdue scan warns"                   "${out}" "⚠"
hasnt "an overdue scan is not marked healthy"   "${out}" "✓"

out=$(render 200 '' "${LONG_DIR}" MEMPALACE_DB="${MEMPALACE_FIXTURE}" | plain)
has   "mempalace renders from its database"     "${out}" "🏛"
has   "mempalace abbreviates the drawer count"  "${out}" "36.4K"
has   "mempalace counts wings and rooms"        "${out}" "4W/11R"
has   "mempalace shows how recently it changed" "${out}" "now"

# --- git state ---
out=$(render 200 '' "${TRACKED_DIR}" | plain)
has   "ahead count renders"                     "${out}" "↑2"
has   "behind count renders"                    "${out}" "↓1"
has   "state is separated from the branch"      "${out}" "main ↑2 ↓1"
out=$(render 62 '' "${TRACKED_DIR}" | plain)
has   "ahead/behind survive branch elision"     "${out}" "↑2 ↓1"

out=$(render 200 '' "${LONG_DIR}" | plain)
has   "dirty marker is separated too"           "${out}" "banner *"

out=$(render 99 '' "${DETACHED_DIR}" | plain)
has   "detached HEAD is labelled"               "${out}" "detached:"

# --- documentation consistency ---
# The README and the example conf both restate facts about the script. Left to
# manual syncing they drift silently, so they are checked rather than promised.
_docdir=$(cd "$(dirname "${SCRIPT}")" && pwd)
_readme="${_docdir}/README.md"
_example="${_docdir}/statusline.conf.example"

if [[ -f "${_readme}" ]] && [[ -f "${_example}" ]]; then
  _code_segs=$(grep -oE '^seg_[a-z0-9_]+\(\)' "${SCRIPT}" | sed 's/^seg_//;s/()//' | grep -v '^enabled$' | sort | tr '\n' ' ')
  _doc_segs=$(grep -oE '^\| `[a-z0-9_]+`' "${_readme}" | tr -d '|` ' | sort | tr '\n' ' ')
  eq "README documents exactly the segments that exist" "${_code_segs}" "${_doc_segs}"

  # The rate limits arrive in Claude Code's own payload. Nothing here should
  # ever reach for the network or a credential again.
  _leak=$(grep -cE 'curl|wget|\.credentials|find-generic-password|Bearer ' "${SCRIPT}" || true)
  eq "the script makes no network or credential calls" 0 "${_leak}"

  _missing=""
  for _v in $(grep -oE '^[A-Z_0-9]+=' "${_example}" | tr -d '='); do
    grep -q "\${${_v}" "${SCRIPT}" || _missing+="${_v} "
  done
  if [[ -z "${_missing}" ]]; then ok "every documented setting is read by the script"
  else bad "every documented setting is read by the script" "the script ignores: ${_missing}"; fi

  # STATUSLINE_CONF is env-only by nature: it says where the conf file lives, so
  # it cannot be set inside one.
  _undoc=""
  for _v in $(grep -oE '^[A-Z_0-9]+="\$\{[A-Z_0-9]+[:-]' "${SCRIPT}" | cut -d= -f1 | sort -u); do
    [[ "${_v}" = "STATUSLINE_CONF" ]] && continue
    grep -q "^${_v}=" "${_example}" || _undoc+="${_v} "
  done
  if [[ -z "${_undoc}" ]]; then ok "every setting is documented in the example conf"
  else bad "every setting is documented in the example conf" "undocumented: ${_undoc}"; fi
fi

# --- width detection ---
# Everything else passes WIDTH_OVERRIDE, so without these the COLUMNS lookup the
# whole design rests on could be deleted and the suite would stay green.
width_via_env() { # COLUMNS value (empty to omit it) -> width of row 1
  local cols=$1 out
  printf '\n' > "${TMP}/conf"
  out=$(payload "${LONG_DIR}" | env -i \
        HOME="${FAKE_HOME}" PATH="${PATH}" TERM=xterm-256color LANG="${LANG:-en_US.UTF-8}" \
        STATUSLINE_CONF="${TMP}/conf" SHOW_USAGE=0 GIT_CACHE_TTL=0 \
        ${cols:+COLUMNS="${cols}"} "${BASH_BIN}" "${SCRIPT}" 2>&1)
  printf '%s' "$(row 1 <<< "${out}")" | measure
}

_w=$(width_via_env 70)
if (( _w > 0 && _w <= 70 )); then ok "COLUMNS sets the width (${_w} <= 70)"
else bad "COLUMNS sets the width" "row measured ${_w} against COLUMNS=70"; fi

_wide=$(width_via_env 200)
if (( _wide > 80 )); then ok "a wider COLUMNS is actually used (${_wide})"
else bad "a wider COLUMNS is actually used" "COLUMNS=200 gave only ${_wide} — reading a default, not COLUMNS"; fi

_none=$(width_via_env "")
if (( _none > 0 && _none <= 80 )); then ok "falls back to 80 with no COLUMNS (${_none})"
else bad "falls back to 80 with no COLUMNS" "row measured ${_none}"; fi

# --- git result cache ---
gitcache() { printf '%s/.cache/cc-git/%s' "${FAKE_HOME}" "${1//[^a-zA-Z0-9]/-}"; }
mkdir -p "${FAKE_HOME}/.cache/cc-git"

printf '%s\n%s\n%s\n' "$(date +%s)" "cached-branch" "*" > "$(gitcache "${SHORT_DIR}")"
out=$(render 200 '' "${SHORT_DIR}" | plain)
has   "a fresh git cache is used"               "${out}" "🌿 cached-branch *"

printf '%s\n%s\n%s\n' "1000000000" "stale-branch" "" > "$(gitcache "${SHORT_DIR}")"
out=$(render 200 '' "${SHORT_DIR}" | plain)
hasnt "a stale git cache is ignored"            "${out}" "stale-branch"
has   "a stale cache falls back to git"         "${out}" "🌿 main"

printf '%s\n%s\n%s\n' "not-a-number" "junk-branch" "" > "$(gitcache "${SHORT_DIR}")"
out=$(render 200 '' "${SHORT_DIR}" | plain)
has   "a corrupt cache falls back to git"       "${out}" "🌿 main"

rm -rf "${FAKE_HOME:?}/.cache/cc-git"
out=$(render 200 '' "${SHORT_DIR}" GIT_CACHE_TTL=0 | plain)
has   "GIT_CACHE_TTL=0 still reads git"         "${out}" "🌿 main"
eq    "GIT_CACHE_TTL=0 writes no cache" 0 "$(find "${FAKE_HOME}/.cache/cc-git" -type f 2>/dev/null | wc -l | tr -d ' ')"

# --- token throughput ---
out=$(render 200 '' "${LONG_DIR}" | plain)
hasnt "no tokens segment without a transcript"  "${out}" "🎟"
out=$(payload "${LONG_DIR}" "${TRANSCRIPT}" | run 200 | plain)
has   "transcript scan sums assistant turns"    "${out}" "🎟️ 479.0k"

# --- usage segments, straight from the payload (no network, no credentials) ---
out=$(render 200 '' "${LONG_DIR}" SHOW_USAGE=1 | plain)
has   "5h usage comes from the payload"         "${out}" "⏳ 5h: 29%"
has   "7d usage comes from the payload"         "${out}" "📅 7d: 85%"
has   "usage shows a reset countdown"           "${out}" "5h: 29% ("
raw=$(render 200 '' "${LONG_DIR}" SHOW_USAGE=1)
has   "usage colours by tier (low)"             "${raw}" $'\e[38;5;194m⏳'
has   "usage colours by tier (high)"            "${raw}" $'\e[38;5;210m📅'

# --- per-model and credit usage (additive; absent from the payload today) -----
# Claude Code's status-line payload currently projects only five_hour and
# seven_day. Its own schema for the wider rate-limit object already describes
# rate_limits.model_scoped[] — display_name "e.g. 'Fable'" — and
# rate_limits.extra_usage. These segments read those keys and hide when they
# are missing, so they cost nothing until Claude Code widens the projection.
#
# Two shapes are accepted for each field because the projection does not exist
# yet: a percentage (used_percentage, matching the five_hour/seven_day keys the
# status line already receives) or a 0..1 fraction (utilization, the name the
# schema uses), and a reset as epoch seconds or as an ISO string.
usage_payload() { # rate_limits object body
  printf '{"model":{"display_name":"Opus 5"},"version":"2.1.226",
   "workspace":{"current_dir":"%s"},"rate_limits":{%s}}' "${SHORT_DIR}" "${1}"
}
ROWX='ROW3_SEGMENTS="model_usage extra_usage"'

out=$(render 200 "${ROWX}" "${SHORT_DIR}" SHOW_USAGE=1 | plain)
hasnt "model usage hides without model_scoped"  "${out}" "🎭"
hasnt "credit usage hides without extra_usage"  "${out}" "💳"

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "model_scoped":[{"display_name":"Fable","utilization":0.12,"resets_at":"2030-01-01T00:00:00Z"}]')" | plain)
has   "model usage names the bucket"            "${out}" "🎭 Fable:"
has   "utilization renders as a percentage"     "${out}" "Fable: 12%"
has   "model usage shows a reset countdown"     "${out}" "Fable: 12% ("

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "model_scoped":[{"display_name":"Fable","used_percentage":37,"resets_at":1893456000}]')" | plain)
has   "used_percentage is taken as given"       "${out}" "Fable: 37%"
has   "an epoch reset also counts down"         "${out}" "Fable: 37% ("

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "model_scoped":[{"display_name":"Fable","utilization":0.12,"resets_at":null},
                  {"display_name":"Opus","utilization":0.4,"resets_at":null}]')" | plain)
has   "every bucket the server sends renders"   "${out}" "Fable: 12%"
has   "a second bucket renders beside it"       "${out}" "Opus: 40%"
has   "buckets share one icon"                  "${out}" "Fable: 12% · Opus: 40%"

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "model_scoped":[{"display_name":"Fable","utilization":null,"resets_at":null}]')" | plain)
hasnt "a bucket with no number is skipped"      "${out}" "🎭"

raw=$(render_json 200 "${ROWX}" "$(usage_payload '
  "model_scoped":[{"display_name":"Fable","used_percentage":91,"resets_at":null}]')")
has   "model usage colours by its worst bucket" "${raw}" $'\e[38;5;210m🎭'

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "extra_usage":{"is_enabled":true,"utilization":0.41,"monthly_limit":200,"used_credits":82}')" | plain)
has   "credit usage renders when enabled"       "${out}" "💳 Credits: 41%"

out=$(render_json 200 "${ROWX}" "$(usage_payload '
  "extra_usage":{"is_enabled":false,"utilization":0.41}')" | plain)
hasnt "credit usage hides when disabled"        "${out}" "💳"

# --- rows ---
out=$(render 99 'ROW3_SEGMENTS="version"' "${LONG_DIR}" | plain)
eq    "ROW3_SEGMENTS renders a third row" 3 "$(printf '%s\n' "${out}" | grep -c '')"
has   "third row holds what it was given" "$(row 3 <<< "${out}")" "v2.1.226"

out=$(render 99 'ROW1_SEGMENTS="dir"
ROW2_SEGMENTS=""' "${LONG_DIR}")
eq    "an empty row prints no line" 1 "$(printf '%s' "${out}" | grep -c '')"

# --- malformed input must not take the line down ---
for label in empty garbage empty-object no-workspace; do
  case "${label}" in
    empty)         json='' ;;
    garbage)       json='not json at all' ;;
    empty-object)  json='{}' ;;
    no-workspace)  json='{"model":{"display_name":"Opus 5"}}' ;;
    *)             json='' ;;
  esac
  out=$(render_json 99 '' "${json}"); rc=$?
  if (( rc == 0 )) && [[ -n "${out}" ]]; then ok "survives a ${label} payload"
  else bad "survives a ${label} payload" "exit ${rc}, output: ${out}"; fi
done

# =============================================================================
echo
echo "== fit: every row inside the terminal =="

fits() { # label width conf cwd [expect-overflow]
  local label=$1 width=$2 conf=$3 cwd=$4 expect_over=${5:-0} out line w bad_row=0
  _selected "${label} (w=${width})" || return 0   # skip the render, not just the report
  out=$(render "${width}" "${conf}" "${cwd}")

  if [[ -z "${out}" ]] && [[ "${conf}" != *'ROW1_SEGMENTS=""'* ]]; then
    bad "${label} (w=${width})" "no output at all"; return
  fi

  (( VERBOSE )) && ruler "${width}"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    w=$(printf '%s' "${line}" | measure)
    (( w > width )) && bad_row=1
    (( VERBOSE )) && { printf '%s\n' "${line}"; printf '    \033[2m^ %s cols (limit %s)\033[0m\n' "${w}" "${width}"; }
  done <<< "${out}"

  if (( bad_row != expect_over )); then
    if (( expect_over )); then bad "${label} (w=${width})" "expected overflow, got a fitting row"
    else bad "${label} (w=${width})" "a row exceeds ${width} columns"; fi
  else
    ok "${label} (w=${width})$( (( expect_over )) && printf ' — overflow, as configured')"
  fi
}

for w in 60 80 99 120 200; do
  fits "short dir + short branch"        "${w}" '' "${SHORT_DIR}"
  fits "long worktree dir + long branch" "${w}" '' "${LONG_DIR}"
  fits "ahead/behind branch state"       "${w}" '' "${TRACKED_DIR}"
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
fits "three rows"                80 'ROW3_SEGMENTS="version session"'          "${LONG_DIR}"
# Both hide on today's payload, so this asserts the row survives them being
# named and rendering nothing — the same contract oncall and mempalace have.
fits "per-model and credit usage" 99 'ROW2_SEGMENTS="model_usage extra_usage ctx"' "${LONG_DIR}"
# Elision off and nothing on row 1 is droppable, so overflowing is the correct
# answer here — the config asked for no truncation.
fits "no elision allowed"        60 'DIR_ELIDE=none
BRANCH_ELIDE=none'                "${LONG_DIR}" 1

echo
printf '%s passed, %s failed%s\n\n' "${PASS}" "${FAIL}" "${FILTER:+ (filtered on \"${FILTER}\")}"
(( FAIL == 0 ))
