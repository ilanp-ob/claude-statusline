#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Claude Code status line. Width-aware, configurable rows.
#
#   Row 1: 📁 dir  🌿 branch+state  🤖 model (effort)  📟 version  🔑 session  [🔴 on-call]
#   Row 2: ⏳ 5h: X% (2h30m)  📅 7d: X% (3d4h)  🧠 Ctx: X% (Nk)  🎟️ session tokens  [🏛️ MemPalace]
#
#   📁 dir             working directory, home shortened to ~
#   🌿 branch+state    git branch, then its state: * = dirty (incl. untracked),
#                      ↑N/↓N = commits ahead of / behind its upstream as of your last fetch
#   🤖 model (effort)  active model, with reasoning-effort level when set
#   ⏳ 5h / 📅 7d      rolling 5-hour and 7-day rate-limit usage %, with countdown to reset
#   🧠 Ctx             context-window fill %, plus (Nk) tokens used so far
#   🎟️ tokens          tokens processed this session (input + output + cache-creation)
#      └ new work only: Σ(input + output + cache_creation) per turn; omits cache_read (re-read context)
#   🔑 session         first 8 chars of the session id
#   📟 version         Claude Code version
#
#   Optional/personal segments (self-hide when their backing files are absent):
#   🔴 on-call         on-call shift status: duration, last-scan age, interval, loop health ✓/⚠
#                      (reads /tmp/oncall-shift-state.json; only in the CC instance that started it)
#   🏛️ MemPalace       memory-palace stats: drawers, size, wings/rooms, last update
#                      (reads ~/.mempalace/palace/chroma.sqlite3; cached 60s)
#   🎭 model_usage     per-model weekly windows: "Fable: 12% (2d4h) · Opus: 40%"
#   💳 extra_usage     extra-usage credit balance
#      └ both read rate_limits.model_scoped[] / rate_limits.extra_usage, which
#        Claude Code's payload does not carry yet — so both render nothing today
#
# The line fits itself to the terminal. When a row is too wide it first shrinks
# the flexible fields (dir, branch) by water-filling — so a short branch is never
# truncated to make room for a long path — and only then drops whole segments in
# DROP_ORDER. The path elides from the head (…/platform/PROJ-4821-…), the branch
# from the tail so the ticket key survives, and the git state is re-appended
# after the ellipsis so it can never be what gets cut.
#
# On a narrow window, giving row 1 to dir and branch alone leaves them far more
# room. That is a conf change, not a code change:
#   ROW1_SEGMENTS="dir branch"
#   ROW2_SEGMENTS="oncall model usage5h usage7d ctx tokens mempalace session version"
#
# Configure by creating ~/.claude/statusline.conf — see statusline.conf.example.
# Precedence: env var > conf file > built-in default. Rows, order, drop priority
# and your own segments all live there; this script needs no editing.
#
# Everything comes from the JSON Claude Code sends on stdin, or from git. No
# network calls, no credentials read. Needs jq. Works on macOS and Linux.
# Assumes a UTF-8 locale for column measurement.
#
# Credit: git working-tree state (* dirty, ↑N/↓N) and session-token throughput
# adapted from Nathaniel Goldman (github.com/ungoldman, gist da9b4dc679f78344b4087de52b2a06f2).
#
# shellcheck disable=SC2154  # vars are set by the eval'd jq @sh blocks below
# shellcheck disable=SC2312  # every external call is best-effort; a statusline
#                            # must never fail, so masked exit codes are intended
# shellcheck disable=SC2310,SC2311  # helper functions in $() / conditions are
#                            # intentional; we don't rely on set -e

# --- Config: optional conf file, then defaults (env still wins) ---
STATUSLINE_CONF="${STATUSLINE_CONF:-${HOME}/.claude/statusline.conf}"

# A conf file assigns unconditionally, so sourcing it would clobber anything
# already in the environment and quietly invert the documented precedence —
# `SHOW_USAGE=0 claude` would do nothing for anyone whose conf sets it. Remember
# what the environment provided, source the conf, then put the environment back.
_SL_SETTINGS="ROW1_SEGMENTS ROW2_SEGMENTS ROW3_SEGMENTS FLEX_SEGMENTS DROP_ORDER
DIR_ELIDE BRANCH_ELIDE MIN_FIELD WIDTH_OVERRIDE
SHOW_USAGE SHOW_SESSION_ID SHOW_SESSION_TOKENS"
_sl_from_env=""
for _v in ${_SL_SETTINGS}; do
  if eval "[[ -n \"\${${_v}+x}\" ]]"; then
    eval "printf -v _sl_q '%q' \"\${${_v}}\""
    _sl_from_env+="${_v}=${_sl_q} "
  fi
done

if [[ -r "${STATUSLINE_CONF}" ]]; then
  # shellcheck source=/dev/null
  . "${STATUSLINE_CONF}" 2>/dev/null
fi
[[ -n "${_sl_from_env}" ]] && eval "${_sl_from_env}"

# Note: ${VAR-default} (not :-) so a conf can set a row to "" and mean it.
ROW1_SEGMENTS="${ROW1_SEGMENTS-dir branch model version session oncall}"
ROW2_SEGMENTS="${ROW2_SEGMENTS-usage5h usage7d ctx tokens mempalace}"
ROW3_SEGMENTS="${ROW3_SEGMENTS-}"
FLEX_SEGMENTS="${FLEX_SEGMENTS-dir branch}"
DROP_ORDER="${DROP_ORDER-version session mempalace tokens}"
DIR_ELIDE="${DIR_ELIDE:-head}"       # head | tail | none
BRANCH_ELIDE="${BRANCH_ELIDE:-tail}" # head | tail | none
MIN_FIELD="${MIN_FIELD:-12}"         # floor a flex segment shrinks to
GIT_CACHE_TTL="${GIT_CACHE_TTL:-2}"  # seconds to reuse the git lookup; 0 disables

# Where the two personal segments look for their data. Overridable so they can
# be pointed at a fixture and tested; the defaults are what they always were.
ONCALL_STATE_FILE="${ONCALL_STATE_FILE:-/tmp/oncall-shift-state.json}"
MEMPALACE_DB="${MEMPALACE_DB:-${HOME}/.mempalace/palace/chroma.sqlite3}"
WIDTH_OVERRIDE="${WIDTH_OVERRIDE-}"

SHOW_USAGE="${SHOW_USAGE:-1}"                   # ⏳ 📅 rate-limit %
SHOW_SESSION_ID="${SHOW_SESSION_ID:-1}"         # 🔑 session id
SHOW_SESSION_TOKENS="${SHOW_SESSION_TOKENS:-1}" # 🎟️ session token throughput

ALL_SEGMENTS=" ${ROW1_SEGMENTS} ${ROW2_SEGMENTS} ${ROW3_SEGMENTS} "

# name -> is it named in any row?
seg_enabled() { [[ "${ALL_SEGMENTS}" == *" ${1} "* ]]; }

# --- Terminal width ---
term_width="${WIDTH_OVERRIDE:-${COLUMNS:-}}"
[[ -n "${term_width}" ]] || term_width=$(tput cols 2>/dev/null)
[[ "${term_width}" =~ ^[0-9]+$ ]] || term_width=80
(( term_width > 20 )) && term_width=$(( term_width - 1 ))  # never sit flush to the edge

# --- Display width: columns, not characters ---
# Strips ANSI CSI sequences, drops zero-width marks, counts emoji and East-Asian
# wide characters as 2. Sets DW rather than printing: this is called per
# character during elision, and a subshell per call would be far too slow.
#
# `printf '%d' "'X"` is version-dependent, and this must survive macOS's stock
# bash 3.2 as well as a modern one:
#   bash 3.2  returns X's first UTF-8 byte as a *signed char* (📁 -> -16)
#   bash 4.4+ returns X's codepoint                          (📁 -> 128193)
# Both are handled. Under 3.2 a negative value gives only the sequence length,
# which is enough: every 4-byte sequence is an emoji and therefore 2 columns,
# and the 2-column characters that encode in 3 bytes are listed in _WIDE3.
# Known limitations: CJK text measures as 1 column under bash 3.2, and ZWJ
# sequences (👨‍💻) over-count everywhere.
_ZERO_WIDTH="️‍"  # U+FE0F variation selector, U+200D zero-width joiner
_WIDE3="⌚⌛⏩⏪⏫⏬⏰⏳◽◾☔☕♈♉♊♋♌♍♎♏♐♑♒♓♿⚓⚡⚪⚫⚽⚾⛄⛅⛎⛔⛪⛲⛳⛵⛺⛽✅✊✋✨❌❎❓❔❕❗➕➖➗➰➿⭐⭕"
DW=0
_dwidth() {
  local s=${1} pre post ch cp i len n=0
  while [[ "${s}" == *$'\e['* ]]; do
    pre=${s%%$'\e['*}
    post=${s#*$'\e['}
    post=${post#*[a-zA-Z]}
    s="${pre}${post}"
  done
  len=${#s}
  for (( i = 0; i < len; i++ )); do
    ch=${s:i:1}
    [[ "${_ZERO_WIDTH}" == *"${ch}"* ]] && continue
    if [[ "${_WIDE3}" == *"${ch}"* ]]; then
      n=$(( n + 2 )); continue
    fi
    printf -v cp '%d' "'${ch}" 2>/dev/null || cp=63
    if (( cp < 0 )); then
      # bash 3.2: signed first byte. 0xF0-0xF7 (-16..-9) starts a 4-byte
      # sequence, i.e. U+10000 and above — all of it emoji, all 2 columns.
      if (( cp >= -16 && cp <= -9 )); then n=$(( n + 2 )); else n=$(( n + 1 )); fi
    elif (( (cp >= 0x1100 && cp <= 0x115F) \
       || (cp >= 0x2E80 && cp <= 0xA4CF) \
       || (cp >= 0xAC00 && cp <= 0xD7A3) \
       || (cp >= 0xF900 && cp <= 0xFAFF) \
       || (cp >= 0xFE30 && cp <= 0xFE6F) \
       || (cp >= 0xFF00 && cp <= 0xFF60) \
       || (cp >= 0xFFE0 && cp <= 0xFFE6) \
       || cp >= 0x10000 )); then
      n=$(( n + 2 ))
    elif (( cp >= 0x0300 && cp <= 0x036F )); then
      : # combining marks add no width
    else
      n=$(( n + 1 ))
    fi
  done
  DW=${n}
}

# --- Elision helpers (set EL) ---
EL=""
_elide_tail() { # text cap -> keep the head, trailing …
  local s=${1} cap=${2} out="" w=0 i len ch
  if (( cap <= 0 )); then EL=""; return 0; fi
  _dwidth "${s}"; if (( DW <= cap )); then EL="${s}"; return 0; fi
  cap=$(( cap - 1 ))
  len=${#s}
  for (( i = 0; i < len; i++ )); do
    ch=${s:i:1}; _dwidth "${ch}"
    (( w + DW > cap )) && break
    out+="${ch}"; w=$(( w + DW ))
  done
  EL="${out}…"
}

_elide_head() { # text cap -> leading …, keep the tail
  local s=${1} cap=${2} out="" w=0 i len ch
  if (( cap <= 0 )); then EL=""; return 0; fi
  _dwidth "${s}"; if (( DW <= cap )); then EL="${s}"; return 0; fi
  cap=$(( cap - 1 ))
  len=${#s}
  for (( i = len - 1; i >= 0; i-- )); do
    ch=${s:i:1}; _dwidth "${ch}"
    (( w + DW > cap )) && break
    out="${ch}${out}"; w=$(( w + DW ))
  done
  EL="…${out}"
}

_elide_head_path() { # like _elide_head but cuts at a / when one fits
  local s=${1} cap=${2} rest cand
  _dwidth "${s}"; if (( DW <= cap )); then EL="${s}"; return 0; fi
  if [[ "${s}" != */* ]]; then _elide_head "${s}" "${cap}"; return 0; fi
  rest=${s}
  while [[ "${rest}" == */* ]]; do
    rest=${rest#*/}
    cand="/${rest}"
    _dwidth "…${cand}"
    if (( DW <= cap )); then EL="…${cand}"; return 0; fi
  done
  # Not even the last component fits. Keep its head, not its tail: a worktree
  # directory leads with the thing that identifies it (…/PROJ-4821-rework-sess…),
  # and a blind cut from the left would eat exactly that.
  _elide_tail "${s##*/}" $(( cap - 2 ))
  EL="…/${EL}"
}

_is_flex() { [[ " ${FLEX_SEGMENTS} " == *" ${1} "* ]]; }

# lengths (space-separated) in $1, budget in $2.
# Prints the largest cap c where Σ min(len,c) ≤ budget, floored at MIN_FIELD.
_waterfill() {
  local lens=${1} budget=${2} c hi=0 l sum
  for l in ${lens}; do (( l > hi )) && hi=${l}; done
  for (( c = hi; c > MIN_FIELD; c-- )); do
    sum=0
    for l in ${lens}; do (( sum += (l < c ? l : c) )); done
    (( sum <= budget )) && break
  done
  printf '%d' "${c}"
}

# Compact token count: 1234 -> 1.2k, 1234567 -> 1.2M
fmt_tokens() {
  local n=${1}
  if   (( n >= 1000000 )); then printf '%d.%dM' $(( n / 1000000 )) $(( (n % 1000000) / 100000 ))
  elif (( n >= 1000 ));    then printf '%d.%dk' $(( n / 1000 ))    $(( (n % 1000) / 100 ))
  else                          printf '%d' "${n}"
  fi
}

# pct + low/mid/high colors -> the color for that tier (mid at 50%, high at 80%)
pct_color() {
  local pct=${1%.*}; pct=${pct:-0}
  if   (( pct >= 80 )); then printf '%s' "${4}"
  elif (( pct >= 50 )); then printf '%s' "${3}"
  else                       printf '%s' "${2}"
  fi
}

# --- Library mode -----------------------------------------------------------
# Everything above is pure: width measurement, elision and packing, with no I/O
# and no dependency on the Claude Code payload. Sourcing with STATUSLINE_LIB=1
# stops here, so the test suite can exercise those helpers directly instead of
# inferring their behaviour from a rendered row.
# shellcheck disable=SC2317  # the exit is reached when run, not sourced
if [[ "${STATUSLINE_LIB:-0}" = 1 ]]; then return 0 2>/dev/null || exit 0; fi

input=$(cat)

# --- Cross-platform helpers (macOS BSD vs Linux GNU coreutils) ---
if stat --version >/dev/null 2>&1; then STAT_FLAVOR=gnu; else STAT_FLAVOR=bsd; fi
if date --version >/dev/null 2>&1; then DATE_FLAVOR=gnu; else DATE_FLAVOR=bsd; fi

file_mtime() { # path -> mtime epoch (0 if missing)
  if [[ "${STAT_FLAVOR}" = gnu ]]; then stat -c '%Y' "${1}" 2>/dev/null || echo 0
  else stat -f '%m' "${1}" 2>/dev/null || echo 0; fi
}
iso_to_epoch() { # ISO8601 (no fraction/zone) -> epoch
  if [[ "${DATE_FLAVOR}" = gnu ]]; then date -u -d "${1}" +%s 2>/dev/null
  else date -u -j -f "%Y-%m-%dT%H:%M:%S" "${1}" +%s 2>/dev/null; fi
}

# --- Extract fields from Claude Code JSON ---
eval "$(jq -r '
  @sh "model=\(.model.display_name // "Unknown" | sub(" \\(.*\\)$"; ""))",
  @sh "effort=\(.effort.level // "")",
  @sh "version=\(.version // "")",
  @sh "used_pct=\(.context_window.used_percentage // 0)",
  @sh "used_tokens=\(((.context_window.total_input_tokens // 0) + (.context_window.total_output_tokens // 0)))",
  @sh "cwd=\(.workspace.current_dir // .cwd // "")",
  @sh "session_id=\(.sessionId // .session_id // "")",
  @sh "transcript_path=\(.transcript_path // "")",
  @sh "usage_5h=\(.rate_limits.five_hour.used_percentage // "")",
  @sh "usage_7d=\(.rate_limits.seven_day.used_percentage // "")",
  @sh "resets_5h=\(.rate_limits.five_hour.resets_at // "")",
  @sh "resets_7d=\(.rate_limits.seven_day.resets_at // "")",

  # Per-model weekly windows and the credit balance. Claude Code does not send
  # either today — its status-line payload projects five_hour and seven_day and
  # nothing else — but its own schema for the wider rate-limit object already
  # names them, so reading them here costs nothing and needs no later change.
  #
  # Both accept two shapes, because the projection that would produce them does
  # not exist yet to be matched: a percentage under used_percentage (what
  # five_hour and seven_day already arrive as) or a 0..1 fraction under
  # utilization (the name the schema uses). No value is guessed at: the key
  # present decides, never the magnitude.
  @sh "model_scoped_raw=\([
      (.rate_limits.model_scoped // [])[]
      | (.used_percentage
         // (if (.utilization | type) == "number" then .utilization * 100 else null end)) as $p
      | select($p != null)
      | "\(.display_name // "?")\t\($p)\t\(.resets_at // "")"
    ] | join("\n"))",
  @sh "extra_usage_raw=\((.rate_limits.extra_usage // null) as $e
    | if $e != null and $e.is_enabled == true
      then (($e.used_percentage
             // (if ($e.utilization | type) == "number" then $e.utilization * 100 else null end))
            // "" | tostring)
      else "" end)"
' <<< "${input}" 2>/dev/null)"

# --- Derived values ---
dir="${cwd:-$(pwd)}"
# bash 5.2+ tilde-expands the replacement string, so a literal ~ here becomes
# $HOME and the substitution silently does nothing. Via a variable it stays
# literal on every version.
_tilde='~'
short_dir="${dir/#${HOME}/${_tilde}}"
# shellcheck disable=SC2088  # literal ~/ is for display, not expansion
[[ "${short_dir}" = "~" ]] && short_dir="~/"

now_sec=$(date +%s)

branch=""
git_state=""
if seg_enabled branch; then
  # symbolic-ref, status and rev-list together cost ~200ms of a ~280ms render in
  # a 12k-file repo, and the line redraws constantly. Cache the three results
  # briefly, keyed per directory so parallel worktrees never share an answer.
  # The trade is that a checkout takes up to GIT_CACHE_TTL seconds to show;
  # set it to 0 to ask git every time.
  _git_cache=""
  (( GIT_CACHE_TTL > 0 )) && _git_cache="${HOME}/.cache/cc-git/${dir//[^a-zA-Z0-9]/-}"

  # The timestamp is the first line rather than the file's mtime, so reading it
  # costs one open and no stat(1) — a fork here would eat much of the saving.
  _git_cached=0
  if [[ -n "${_git_cache}" ]] && [[ -f "${_git_cache}" ]]; then
    { IFS= read -r _git_at; IFS= read -r _git_b; IFS= read -r _git_s; } < "${_git_cache}"
    if [[ "${_git_at}" =~ ^[0-9]+$ ]] && (( now_sec - _git_at < GIT_CACHE_TTL )); then
      branch="${_git_b}"; git_state="${_git_s}"; _git_cached=1
    fi
  fi

  if (( _git_cached == 0 )); then
    if gb=$(git -C "${dir}" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null); then
      branch="${gb}"
    elif gb=$(git -C "${dir}" --no-optional-locks rev-parse --short HEAD 2>/dev/null); then
      branch="detached:${gb}"
    fi

    # Working-tree state: "*" if dirty (incl. untracked), "↑N"/"↓N" vs upstream.
    if [[ -n "${branch}" ]]; then
      [[ -n "$(git -C "${dir}" --no-optional-locks status --porcelain 2>/dev/null)" ]] && git_state+="*"
      if ab=$(git -C "${dir}" --no-optional-locks rev-list --count --left-right '@{upstream}...HEAD' 2>/dev/null); then
        read -r behind ahead <<< "${ab}"
        [[ "${ahead:-0}" -gt 0 ]] && git_state+="${git_state:+ }↑${ahead}"
        [[ "${behind:-0}" -gt 0 ]] && git_state+="${git_state:+ }↓${behind}"
      fi
    fi

    if [[ -n "${_git_cache}" ]]; then
      mkdir -p "${_git_cache%/*}" 2>/dev/null
      printf '%s\n%s\n%s\n' "${now_sec}" "${branch}" "${git_state}" > "${_git_cache}" 2>/dev/null
    fi
  fi
fi

# Reset time (epoch seconds) -> remaining-time countdown: "2h30m", or "3d4h".
format_countdown() {
  local rem
  [[ "${1}" =~ ^[0-9]+$ ]] || return 0
  rem=$(( ${1} - now_sec ))
  (( rem < 0 )) && rem=0
  if (( rem >= 86400 )); then
    printf '%dd%dh' $(( rem / 86400 )) $(( (rem % 86400) / 3600 ))
  else
    printf '%dh%dm' $(( rem / 3600 )) $(( (rem % 3600) / 60 ))
  fi
}

# --- Session token throughput (in + out + cache_creation; excludes cache_read) ---
# The scan is O(transcript size) and the line re-renders many times between
# turns, so cache the sum and only rescan when the transcript's mtime moves.
session_tokens=0
if [[ "${SHOW_SESSION_TOKENS}" = 1 ]] && seg_enabled tokens; then
  transcript="${transcript_path}"
  if [[ -z "${transcript}" ]] && [[ -n "${session_id}" ]] && [[ -n "${dir}" ]]; then
    enc=$(printf '%s' "${dir}" | sed 's/[^a-zA-Z0-9]/-/g')
    transcript="${HOME}/.claude/projects/${enc}/${session_id}.jsonl"
  fi
  if [[ -n "${transcript}" ]] && [[ -f "${transcript}" ]]; then
    TOK_CACHE="${HOME}/.cache/cc-tokens.json"
    t_mtime=$(file_mtime "${transcript}")
    [[ -f "${TOK_CACHE}" ]] && eval "$(jq -r '
      @sh "c_file=\(.transcript // "")", @sh "c_mtime=\(.mtime // 0)", @sh "c_tokens=\(.tokens // 0)"
    ' "${TOK_CACHE}" 2>/dev/null)"
    if [[ "${c_file:-}" = "${transcript}" ]] && [[ "${c_mtime:-}" = "${t_mtime}" ]]; then
      session_tokens=${c_tokens}
    else
      session_tokens=$(jq -n 'reduce inputs as $r (0;
        if $r.type == "assistant" and ($r.message.usage)
        then . + (($r.message.usage.input_tokens // 0)
                + ($r.message.usage.output_tokens // 0)
                + ($r.message.usage.cache_creation_input_tokens // 0))
        else . end)' "${transcript}" 2>/dev/null)
      session_tokens=${session_tokens:-0}
      mkdir -p "${HOME}/.cache"
      printf '{"transcript":"%s","mtime":%s,"tokens":%s}\n' \
        "${transcript}" "${t_mtime:-0}" "${session_tokens}" > "${TOK_CACHE}" 2>/dev/null
    fi
  fi
fi

# --- Colors (ANSI-256; real escapes, so rows print with %s and never re-interpret user text) ---
RST=$'\e[0m'
DIR_CLR=$'\e[38;5;117m'
GIT_CLR=$'\e[38;5;150m'
MODEL_CLR=$'\e[38;5;147m'
VER_CLR=$'\e[38;5;249m'
MP_CLR=$'\e[38;5;183m'
OC_CLR=$'\e[38;5;203m'
CTX_CLR=$(pct_color "${used_pct}" $'\e[38;5;158m' $'\e[38;5;215m' $'\e[38;5;203m')

# --- 🔴 On-call status (personal; hides if state file absent) ---
oncall_txt=""
ONCALL_STATE="${ONCALL_STATE_FILE}"
if seg_enabled oncall && [[ -f "${ONCALL_STATE}" ]]; then
  # Only show in the CC instance that started the shift
  oc_pid=$(jq -r '.sessionPid // ""' "${ONCALL_STATE}" 2>/dev/null)
  if [[ -z "${oc_pid}" ]] || [[ "${oc_pid}" = "${PPID}" ]]; then
    eval "$(jq -r '
      @sh "oc_start=\(.shiftStart // "")",
      @sh "oc_interval=\(.interval // "30m")"
    ' "${ONCALL_STATE}" 2>/dev/null)"

    oc_dur=""
    if [[ -n "${oc_start}" ]]; then
      oc_start_sec=$(iso_to_epoch "${oc_start%%[.+Z]*}")
      if [[ -n "${oc_start_sec}" ]]; then
        oc_elapsed=$(( now_sec - oc_start_sec ))
        (( oc_elapsed < 0 )) && oc_elapsed=0
        oc_h=$(( oc_elapsed / 3600 ))
        oc_m=$(( (oc_elapsed % 3600) / 60 ))
        if (( oc_h > 0 )); then oc_dur="${oc_h}h${oc_m}m"; else oc_dur="${oc_m}m"; fi
      fi
    fi

    oc_last_scan=$(jq -r '[.channels[].lastScan | tonumber] | max | floor' "${ONCALL_STATE}" 2>/dev/null)
    if [[ -n "${oc_last_scan}" ]] && [[ "${oc_last_scan}" -gt 100000000 ]] 2>/dev/null; then
      oc_scan_age=$(( now_sec - oc_last_scan ))
      (( oc_scan_age < 0 )) && oc_scan_age=0
      oc_int_sec=1800
      case "${oc_interval:-30m}" in
        *h) oc_int_sec=$(( ${oc_interval%h} * 3600 )) ;;
        *m) oc_int_sec=$(( ${oc_interval%m} * 60 )) ;;
        *) ;;
      esac
      if (( oc_scan_age < 60 )); then
        oc_scan_txt="now"
      elif (( oc_scan_age < 3600 )); then
        oc_scan_txt="$(( oc_scan_age / 60 ))m"
      else
        oc_scan_txt="$(( oc_scan_age / 3600 ))h"
      fi
      if (( oc_scan_age > oc_int_sec + 300 )); then
        OC_CLR=$'\e[38;5;214m'  # orange = loop may have stopped
        oc_loop_indicator=" ⚠"
      else
        OC_CLR=$'\e[38;5;203m'  # red = active
        oc_loop_indicator=" ✓"
      fi
      oncall_txt="on-call${oc_dur:+ ${oc_dur}} · scan ${oc_scan_txt} ago · ${oc_interval}${oc_loop_indicator}"
    else
      OC_CLR=$'\e[38;5;203m'
      oncall_txt="on-call${oc_dur:+ ${oc_dur}} · ${oc_interval:-30m}"
    fi
  fi
fi

# --- 🏛️ MemPalace stats (personal; hides if DB absent; cached 60s) ---
mempalace_txt=""
MP_DB="${MEMPALACE_DB}"
MP_CACHE="${HOME}/.cache/cc-mempalace.json"
MP_TTL=60
if seg_enabled mempalace && [[ -f "${MP_DB}" ]]; then
  mp_drawers="" mp_wings="" mp_rooms="" mp_last="" mp_size=""
  fetch_mp=1
  if [[ -f "${MP_CACHE}" ]]; then
    mp_age=$(( now_sec - $(file_mtime "${MP_CACHE}") ))
    [[ "${mp_age}" -lt "${MP_TTL}" ]] && fetch_mp=0
  fi

  if [[ "${fetch_mp}" -eq 1 ]]; then
    mp_drawers=$(sqlite3 "${MP_DB}" "SELECT COUNT(*) FROM embeddings;" 2>/dev/null)
    mp_wings=$(sqlite3 "${MP_DB}" "SELECT COUNT(DISTINCT string_value) FROM embedding_metadata WHERE key='wing';" 2>/dev/null)
    mp_rooms=$(sqlite3 "${MP_DB}" "SELECT COUNT(DISTINCT string_value) FROM embedding_metadata WHERE key='room';" 2>/dev/null)
    mp_last=$(sqlite3 "${MP_DB}" "SELECT string_value FROM embedding_metadata WHERE key='filed_at' ORDER BY string_value DESC LIMIT 1;" 2>/dev/null)
    mp_size=$(du -sh "${MP_DB%/*}" 2>/dev/null | cut -f1 | tr -d '[:space:]')
    if [[ -n "${mp_drawers}" ]]; then
      mkdir -p "${HOME}/.cache"
      printf '{"drawers":%s,"wings":%s,"rooms":%s,"last":"%s","size":"%s"}\n' \
        "${mp_drawers:-0}" "${mp_wings:-0}" "${mp_rooms:-0}" "${mp_last}" "${mp_size}" > "${MP_CACHE}"
    fi
  else
    eval "$(jq -r '
      @sh "mp_drawers=\(.drawers // 0)",
      @sh "mp_wings=\(.wings // 0)",
      @sh "mp_rooms=\(.rooms // 0)",
      @sh "mp_last=\(.last // "")",
      @sh "mp_size=\(.size // "")"
    ' "${MP_CACHE}" 2>/dev/null)"
  fi

  mp_fmt="${mp_drawers}"
  if [[ "${mp_drawers:-0}" -ge 1000 ]]; then
    mp_fmt=$(awk "BEGIN{printf \"%.1fK\", ${mp_drawers}/1000}")
  fi

  mp_ago=""
  if [[ -n "${mp_last}" ]]; then
    mp_ts=$(iso_to_epoch "${mp_last%%.*}")
    if [[ -n "${mp_ts}" ]]; then
      mp_diff=$(( now_sec - mp_ts ))
      (( mp_diff < 0 )) && mp_diff=0
      if (( mp_diff < 60 )); then mp_ago="now"
      elif (( mp_diff < 3600 )); then mp_ago="$(( mp_diff / 60 ))m ago"
      elif (( mp_diff < 86400 )); then mp_ago="$(( mp_diff / 3600 ))h ago"
      else mp_ago="$(( mp_diff / 86400 ))d ago"; fi
    fi
  fi

  mempalace_txt="${mp_fmt}"
  [[ -n "${mp_size}" ]] && mempalace_txt+=" (${mp_size})"
  mempalace_txt+=" · ${mp_wings}W/${mp_rooms}R"
  [[ -n "${mp_ago}" ]] && mempalace_txt+=" · ${mp_ago}"
fi

# --- 🎭 Per-model usage (hides until the payload carries model_scoped) ---
# Every bucket the server sends, under one icon: "Fable: 12% (2d4h) · Opus: 40%".
# Coloured by the worst of them, so the segment reads at a glance the way the
# 5h and 7d ones do.
model_usage_txt=""
model_usage_max=0
if seg_enabled model_usage && [[ -n "${model_scoped_raw:-}" ]]; then
  while IFS=$'\t' read -r mu_name mu_pct mu_reset; do
    [[ -n "${mu_pct}" ]] || continue
    # resets_at is epoch seconds where the status line already receives it, and
    # an ISO string in the schema that describes it. Take either.
    mu_epoch=""
    if [[ "${mu_reset}" =~ ^[0-9]+$ ]]; then mu_epoch="${mu_reset}"
    elif [[ -n "${mu_reset}" ]]; then mu_epoch=$(iso_to_epoch "${mu_reset%%[.+Z]*}")
    fi
    mu_rem=""
    [[ -n "${mu_epoch}" ]] && mu_rem=$(format_countdown "${mu_epoch}")
    model_usage_txt+="${model_usage_txt:+ · }$(printf '%s: %.0f%%' "${mu_name}" "${mu_pct}")${mu_rem:+ (${mu_rem})}"
    (( ${mu_pct%.*} > model_usage_max )) && model_usage_max=${mu_pct%.*}
  done <<< "${model_scoped_raw}"
fi

# --- 💳 Extra-usage credits (hides until the payload carries extra_usage) ---
extra_usage_txt=""
if seg_enabled extra_usage && [[ -n "${extra_usage_raw:-}" ]]; then
  extra_usage_txt=$(printf 'Credits: %.0f%%' "${extra_usage_raw}")
fi

# =====================================================================
# Segment registry
#
#   seg_<name> [maxwidth]
#     Print the rendered segment, or print nothing to hide.
#     maxwidth, when non-empty, is the column budget for the whole segment
#     including its icon — only segments listed in FLEX_SEGMENTS are ever
#     asked to honour it. Define your own in ~/.claude/statusline.conf.
# =====================================================================

seg_dir() {
  local cap=${1:-0} prefix="📁 " txt=${short_dir}
  if (( cap > 0 )); then
    _dwidth "${prefix}"                    # never assume how wide the icon is
    case "${DIR_ELIDE}" in
      head) _elide_head_path "${txt}" $(( cap - DW )); txt=${EL} ;;
      tail) _elide_tail      "${txt}" $(( cap - DW )); txt=${EL} ;;
      *) ;;
    esac
  fi
  printf '%s%s%s%s' "${DIR_CLR}" "${prefix}" "${txt}" "${RST}"
}

seg_branch() {
  [[ -n "${branch}" ]] || return 0
  # The state hangs off the branch after one separating space. Icon and state
  # are measured together and subtracted from the budget, so elision only ever
  # eats the branch name — never the space, never the state.
  local cap=${1:-0} prefix="🌿 " txt=${branch} st="${git_state:+ ${git_state}}"
  if (( cap > 0 )); then
    _dwidth "${prefix}${st}"
    case "${BRANCH_ELIDE}" in
      head) _elide_head "${txt}" $(( cap - DW )); txt=${EL} ;;
      tail) _elide_tail "${txt}" $(( cap - DW )); txt=${EL} ;;
      *) ;;
    esac
  fi
  printf '%s%s%s%s%s' "${GIT_CLR}" "${prefix}" "${txt}" "${st}" "${RST}"
}

seg_model() { printf '%s🤖 %s%s%s' "${MODEL_CLR}" "${model}" "${effort:+ (${effort})}" "${RST}"; }

_usage_seg() { # icon label pct resets
  [[ -n "${3}" ]] || return 0
  local clr rem_txt=""
  clr=$(pct_color "${3}" $'\e[38;5;194m' $'\e[38;5;228m' $'\e[38;5;210m')
  [[ -n "${4}" ]] && rem_txt=$(format_countdown "${4}")
  printf '%s%s %s: %.0f%%%s%s' "${clr}" "${1}" "${2}" "${3}" "${rem_txt:+ (${rem_txt})}" "${RST}"
}
seg_usage5h() { [[ "${SHOW_USAGE}" = 1 ]] || return 0; _usage_seg "⏳" "5h" "${usage_5h}" "${resets_5h}"; }
seg_usage7d() { [[ "${SHOW_USAGE}" = 1 ]] || return 0; _usage_seg "📅" "7d" "${usage_7d}" "${resets_7d}"; }

seg_model_usage() {
  [[ -n "${model_usage_txt}" ]] || return 0
  local clr
  clr=$(pct_color "${model_usage_max}" $'\e[38;5;194m' $'\e[38;5;228m' $'\e[38;5;210m')
  printf '%s🎭 %s%s' "${clr}" "${model_usage_txt}" "${RST}"
}

seg_extra_usage() {
  [[ -n "${extra_usage_txt}" ]] || return 0
  local clr
  clr=$(pct_color "${extra_usage_raw%.*}" $'\e[38;5;194m' $'\e[38;5;228m' $'\e[38;5;210m')
  printf '%s💳 %s%s' "${clr}" "${extra_usage_txt}" "${RST}"
}

seg_ctx() {
  local s="${CTX_CLR}🧠 Ctx: ${used_pct:-0}%"
  (( ${used_tokens:-0} > 0 )) && s+=" ($(( (used_tokens + 500) / 1000 ))k)"
  printf '%s%s' "${s}" "${RST}"
}

seg_tokens() {
  (( ${session_tokens:-0} > 0 )) || return 0
  printf '%s🎟️ %s%s' "${CTX_CLR}" "$(fmt_tokens "${session_tokens}")" "${RST}"
}

seg_oncall() {
  [[ -n "${oncall_txt}" ]] || return 0
  printf '%s🔴 %s%s' "${OC_CLR}" "${oncall_txt}" "${RST}"
}

seg_mempalace() {
  [[ -n "${mempalace_txt}" ]] || return 0
  printf '%s🏛️ %s%s' "${MP_CLR}" "${mempalace_txt}" "${RST}"
}

seg_session() {
  { [[ "${SHOW_SESSION_ID}" = 1 ]] && [[ -n "${session_id}" ]]; } || return 0
  printf '%s🔑 %s%s' "${VER_CLR}" "${session_id:0:8}" "${RST}"
}

seg_version() {
  [[ -n "${version}" ]] || return 0
  printf '%s📟 v%s%s' "${VER_CLR}" "${version}" "${RST}"
}

# =====================================================================
# Row assembly
#
# A row is rendered once into four parallel arrays and then narrowed in place:
#   _ROW_NAME[i]  the segment's name
#   _ROW_PART[i]  its rendered string
#   _ROW_W[i]     that string's current width
#   _ROW_NAT[i]   the width it renders at when nothing constrains it
# bash 3.2 cannot return an array, so these are globals out of necessity.
#
# Narrowing has two moves, tried in that order: shrink the flexible segments
# into whatever the fixed ones leave, then drop whole segments by DROP_ORDER.
# Shrinking always recomputes from the natural widths, so a segment squeezed
# earlier widens again once a later drop frees the room.
# =====================================================================

_ROW_NAME=(); _ROW_PART=(); _ROW_W=(); _ROW_NAT=()
RW=0  # width of the row as currently assembled

_row_build() { # names... -> render each segment once, discarding any that hide
  local n s
  _ROW_NAME=(); _ROW_PART=(); _ROW_W=(); _ROW_NAT=()
  for n in "$@"; do
    declare -f "seg_${n}" >/dev/null 2>&1 || continue
    s=$("seg_${n}" 2>/dev/null) || s=""
    [[ -n "${s}" ]] || continue
    _dwidth "${s}"
    _ROW_NAME+=("${n}"); _ROW_PART+=("${s}"); _ROW_W+=("${DW}"); _ROW_NAT+=("${DW}")
  done
}

_row_measure() { # -> RW, segments plus the two-space separators between them
  local i total=0
  for i in "${!_ROW_W[@]}"; do total=$(( total + _ROW_W[i] )); done
  (( ${#_ROW_W[@]} > 1 )) && total=$(( total + 2 * (${#_ROW_W[@]} - 1) ))
  RW=${total}
}

_row_shrink() { # re-render the flexible segments to fit the leftover budget
  local i fixed=0 lens="" cap s
  for i in "${!_ROW_NAME[@]}"; do
    if _is_flex "${_ROW_NAME[i]}"; then lens+="${_ROW_NAT[i]} "
    else fixed=$(( fixed + _ROW_W[i] )); fi
  done
  [[ -n "${lens}" ]] || return 1   # nothing on this row can shrink
  (( ${#_ROW_W[@]} > 1 )) && fixed=$(( fixed + 2 * (${#_ROW_W[@]} - 1) ))
  cap=$(_waterfill "${lens}" $(( term_width - fixed )))
  for i in "${!_ROW_NAME[@]}"; do
    _is_flex "${_ROW_NAME[i]}" || continue
    s=$("seg_${_ROW_NAME[i]}" "${cap}" 2>/dev/null) || s=""
    _ROW_PART[i]="${s}"
    _dwidth "${s}"; _ROW_W[i]=${DW}
  done
  return 0
}

_row_drop() { # remove the lowest-priority segment present; 1 if none may go
  local n i
  for n in ${DROP_ORDER}; do
    for i in "${!_ROW_NAME[@]}"; do
      [[ "${_ROW_NAME[i]}" = "${n}" ]] || continue
      _ROW_NAME=("${_ROW_NAME[@]:0:i}" "${_ROW_NAME[@]:i+1}")
      _ROW_PART=("${_ROW_PART[@]:0:i}" "${_ROW_PART[@]:i+1}")
      _ROW_W=("${_ROW_W[@]:0:i}"       "${_ROW_W[@]:i+1}")
      _ROW_NAT=("${_ROW_NAT[@]:0:i}"   "${_ROW_NAT[@]:i+1}")
      return 0
    done
  done
  return 1
}

render_row() { # segment-name list -> one printed row, or nothing
  # shellcheck disable=SC2086  # the configured list is deliberately word-split
  _row_build ${1}
  (( ${#_ROW_NAME[@]} )) || return 0

  # Shrink, then drop, then shrink again with the columns the drop freed. Note
  # there is deliberately no measure after _row_drop: leaving RW stale keeps the
  # loop condition true, so control returns to _row_shrink and the flexible
  # segments get the freed space — otherwise they'd stay at the tighter cap they
  # were given while the dropped segment was still there.
  _row_measure
  while (( RW > term_width )); do
    _row_shrink
    _row_measure
    (( RW <= term_width )) && break
    _row_drop || break   # nothing left to give; Claude Code crops the rest
  done

  local out="" i
  for i in "${!_ROW_PART[@]}"; do out+="${out:+  }${_ROW_PART[i]}"; done
  printf '%s\n' "${out}"
}


render_row "${ROW1_SEGMENTS}"
render_row "${ROW2_SEGMENTS}"
render_row "${ROW3_SEGMENTS}"
