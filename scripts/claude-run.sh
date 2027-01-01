# Sourceable helper: run_claude <prompt_file> <log_file>
#
# Wraps the `claude` CLI in stream-json mode with a bash-native watchdog so a
# hung invocation self-recovers instead of blocking the launchd agent.
#
# Output is written as JSONL to <log_file>. The prompt is copied to
# <log_file%.jsonl>.prompt.txt for full reproducibility.
#
# Intermittent connection-level failures ("Connection closed mid-response"
# api_error, or a truncated stream with no result line) are retried: up to
# CLAUDE_RETRIES extra attempts (default 2) with CLAUDE_RETRY_DELAY seconds
# between them (default 60). Each failed attempt's log is preserved as
# <log_file%.jsonl>.attempt<N>.jsonl; the final attempt lands in <log_file>.
# Watchdog timeouts (rc 124) and genuine non-api_error results do not retry.
# Retryability is judged on the result line's "result" VALUE, never the whole
# line: every result line carries the field names "api_error_status" and
# "terminal_reason", so a whole-line `api_error` grep retried ANY is_error.
#
# Offline wait: before each attempt, if api.anthropic.com is unreachable,
# poll every 60s (CLAUDE_OFFLINE_POLL_SEC) up to CLAUDE_OFFLINE_WAIT_MIN
# minutes (default 45) WITHOUT consuming an attempt. If the host never comes
# back, return 75 (EX_TEMPFAIL) without calling claude. The 2026-10-11 outage
# lasted 40+ min and burned all 3 attempts in ~10 min. CLAUDE_FORCE_OFFLINE=1
# is a test hook that makes every probe read offline.
#
# Asleep wait: before each attempt (and before the offline wait), if the Mac is
# on battery and its newest power event is not a full `Wake`, poll every 60s
# (CLAUDE_ASLEEP_POLL_SEC) up to CLAUDE_ASLEEP_WAIT_MIN minutes (default 240).
# If it never wakes, return 76 without calling claude. `caffeinate -i` does not
# hold a battery DarkWake: the 2026-12-23 09:10 worker sat frozen for 7878s.
# CLAUDE_FORCE_ASLEEP=1 (or a path to a file that exists) is a test hook.
#
# Configure via CLAUDE_TIMEOUT (seconds, default 7200 = 2 hours).
# Returns claude's exit code, 124 if the watchdog killed it, 75 if the host
# stayed offline for the whole wait, or 76 if it stayed asleep on battery.

# Single claude invocation with watchdog. Truncates and writes <log_file>.
_run_claude_once() {
  local prompt_file="$1"
  local log_file="$2"
  local timeout_sec="${CLAUDE_TIMEOUT:-7200}"
  local poll_sec=5

  : > "$log_file"

  local timeout_flag
  timeout_flag=$(mktemp)
  rm -f "$timeout_flag"

  # CLAUDE_ADD_DIRS: space-separated extra dirs the session may work in (paths without spaces).
  local add_dirs=()
  for d in ${CLAUDE_ADD_DIRS:-}; do add_dirs+=(--add-dir "$d"); done

  claude --dangerously-skip-permissions ${add_dirs[@]+"${add_dirs[@]}"} \
    --output-format stream-json --verbose --include-partial-messages \
    -p "$(cat "$prompt_file")" \
    > "$log_file" 2>&1 &
  local claude_pid=$!

  # Hold an idle-sleep assertion for the life of the call: a run started in a
  # battery DarkWake was frozen by maintenance sleep (2026-12-21 auditor, 42 min).
  # -s holds an AC DarkWake (with -i alone the 2026-12-28 07:14 worker slept 901s
  # mid-run on AC). Nothing holds a battery one; _wait_for_host_awake covers that start.
  if command -v caffeinate >/dev/null 2>&1; then
    caffeinate -is -w "$claude_pid" >/dev/null 2>&1 &
  fi

  # Watchdog polls claude's liveness. When claude exits naturally, the
  # watchdog exits naturally too. If the timeout is reached while claude is
  # still alive, escalate TERM then KILL and signal the caller via timeout_flag.
  # Deadline is wall-clock: a sleep-loop counter freezes during system sleep
  # (2026-10-24 planner lived ~38h against a 7200s budget).
  (
    local start deadline
    start=$(date +%s)
    deadline=$((start + timeout_sec))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      kill -0 "$claude_pid" 2>/dev/null || exit 0
      sleep "$poll_sec"
    done
    kill -0 "$claude_pid" 2>/dev/null || exit 0
    touch "$timeout_flag"
    echo "claude-run: exceeded ${timeout_sec}s wall-clock timeout ($(( $(date +%s) - start ))s elapsed), killing pid $claude_pid" >&2
    pkill -TERM -P "$claude_pid" 2>/dev/null
    kill -TERM "$claude_pid" 2>/dev/null
    for _ in 1 2 3 4 5; do
      kill -0 "$claude_pid" 2>/dev/null || exit 0
      sleep 2
    done
    pkill -KILL -P "$claude_pid" 2>/dev/null
    kill -KILL "$claude_pid" 2>/dev/null
  ) &
  local watchdog_pid=$!

  local rc=0
  wait "$claude_pid" 2>/dev/null || rc=$?
  wait "$watchdog_pid" 2>/dev/null || true

  if [ -f "$timeout_flag" ]; then
    rm -f "$timeout_flag"
    return 124
  fi
  return $rc
}

# Online = an HTTPS request to the API host gets ANY HTTP status. A DNS hit
# alone does not count: the macOS resolver cache can answer while offline.
_host_online() {
  [ "${CLAUDE_FORCE_OFFLINE:-0}" = "1" ] && return 1
  local code
  code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' https://api.anthropic.com 2>/dev/null) || return 1
  [ -n "$code" ] && [ "$code" != "000" ]
}

# Block until online or CLAUDE_OFFLINE_WAIT_MIN expires. 0 = online, 75 = gave up.
_wait_for_host_online() {
  local wait_min="${CLAUDE_OFFLINE_WAIT_MIN:-45}"
  local poll_sec="${CLAUDE_OFFLINE_POLL_SEC:-60}"
  _host_online && return 0
  local deadline=$(( $(date +%s) + wait_min * 60 ))
  echo "run_claude: api.anthropic.com unreachable, waiting up to ${wait_min}m (polling every ${poll_sec}s)" >&2
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "$poll_sec"
    if _host_online; then
      echo "run_claude: host back online" >&2
      return 0
    fi
    echo "run_claude: still offline ($(( (deadline - $(date +%s) + 59) / 60 ))m left)" >&2
  done
  echo "run_claude: still offline after ${wait_min}m, giving up without calling claude (rc 75)" >&2
  return 75
}

# Awake = on AC (an AC DarkWake runs a whole call), or the newest
# Wake/DarkWake/Sleep event in `pmset -g log` since boot is `Wake`. The event
# column is matched whole: `DarkWake` and `Wake Requests` are not `Wake`.
# A missing or failing pmset reads as awake so a broken probe cannot stop the runners.
_host_awake() {
  local force="${CLAUDE_FORCE_ASLEEP:-0}"
  if [ "$force" = "1" ] || { [ "$force" != "0" ] && [ -e "$force" ]; }; then return 1; fi
  command -v pmset >/dev/null 2>&1 || return 0
  local batt last boot ev
  batt=$(pmset -g batt 2>/dev/null) || return 0
  case "$batt" in *"Battery Power"*) ;; *) return 0 ;; esac
  last=$(pmset -g log 2>/dev/null | tail -n 3000 | awk -F'\t' \
    '$1 ~ /^[0-9-]+ [0-9:]+ [+-][0-9]+ (DarkWake|Wake|Sleep) *$/ { l = $1 } END { print l }') || return 0
  [ -n "$last" ] || return 0
  boot=$(/usr/sbin/sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ sec = \([0-9]*\).*/\1/p') || boot=""
  ev=$(date -j -f '%Y-%m-%d %H:%M:%S %z' "$(printf '%s' "$last" | cut -c1-25)" +%s 2>/dev/null) || ev=""
  if [ -n "$boot" ] && [ -n "$ev" ] && [ "$ev" -lt "$boot" ]; then return 0; fi
  [ "$(printf '%s' "$last" | awk '{ print $4 }')" = "Wake" ]
}

# Block until awake or CLAUDE_ASLEEP_WAIT_MIN expires. 0 = awake, 76 = gave up.
# The loop is frozen with the Mac and resumes in each DarkWake, so the deadline is wall-clock.
_wait_for_host_awake() {
  local wait_min="${CLAUDE_ASLEEP_WAIT_MIN:-240}"
  local poll_sec="${CLAUDE_ASLEEP_POLL_SEC:-60}"
  _host_awake && return 0
  local deadline=$(( $(date +%s) + wait_min * 60 ))
  echo "run_claude: host asleep on battery, waiting up to ${wait_min}m for a wake (polling every ${poll_sec}s)" >&2
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "$poll_sec"
    if _host_awake; then
      echo "run_claude: host awake" >&2
      return 0
    fi
  done
  echo "run_claude: still asleep after ${wait_min}m, giving up without calling claude (rc 76)" >&2
  return 76
}

# Retryable = the final result line is an is_error whose "result" value names a
# connection-level failure, or the stream was truncated before any result line
# was written. A clean success or any other error result is terminal.
_run_claude_retryable() {
  local log_file="$1"
  local result_line
  result_line=$(grep '"type":"result"' "$log_file" | tail -n 1)
  if [ -z "$result_line" ]; then
    return 0
  fi
  printf '%s' "$result_line" | python3 -c '
import json, re, sys
try:
    e = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)  # unparseable result line = truncated stream
if not e.get("is_error"):
    sys.exit(1)
msg = str(e.get("result") or "")
pat = r"Connection closed|Can.t reach the API server|ENOTFOUND|ECONNRESET|ETIMEDOUT|overloaded"
sys.exit(0 if re.search(pat, msg, re.I) else 1)
'
}

run_claude() {
  local prompt_file="$1"
  local log_file="$2"
  local retries="${CLAUDE_RETRIES:-2}"
  local retry_delay="${CLAUDE_RETRY_DELAY:-60}"

  if [ -z "$log_file" ]; then
    echo "run_claude: log_file argument is required" >&2
    return 2
  fi
  mkdir -p "$(dirname "$log_file")"
  cp "$prompt_file" "${log_file%.jsonl}.prompt.txt"

  local max_attempts=$((retries + 1))
  local attempt=1
  local rc=0
  while :; do
    rc=0
    _wait_for_host_awake || return 76
    _wait_for_host_online || return 75
    _run_claude_once "$prompt_file" "$log_file" || rc=$?

    # Watchdog timeout already consumed up to CLAUDE_TIMEOUT - never retry it.
    if [ "$rc" = "124" ]; then
      return 124
    fi

    if _run_claude_retryable "$log_file" && [ "$attempt" -lt "$max_attempts" ]; then
      mv -f "$log_file" "${log_file%.jsonl}.attempt${attempt}.jsonl"
      echo "run_claude: connection error on attempt ${attempt}, retrying in ${retry_delay}s" >&2
      sleep "$retry_delay"
      attempt=$((attempt + 1))
      continue
    fi

    return $rc
  done
}

# One-line reason for a failed run_claude, for rawr-events.log:
# claude_failure_detail <log_file> <rc> -> "run_claude rc=N: <reason>"
claude_failure_detail() {
  local log_file="$1" rc="$2" reason
  if [ "$rc" = "76" ]; then
    reason="deferred: host asleep on battery (waited ${CLAUDE_ASLEEP_WAIT_MIN:-240}m)"
  elif [ "$rc" = "75" ]; then
    reason="host offline (waited ${CLAUDE_OFFLINE_WAIT_MIN:-45}m)"
  elif [ "$rc" = "124" ]; then
    reason="timed out after ${CLAUDE_TIMEOUT:-7200}s wall-clock"
  else
    reason=$(grep '"type":"result"' "$log_file" 2>/dev/null | tail -n 1 | python3 -c '
import json, sys
try:
    e = json.loads(sys.stdin.read())
    print(str(e.get("result") or "")[:160])
except Exception:
    pass
' 2>/dev/null)
    [ -n "$reason" ] || reason="no result line"
  fi
  printf 'run_claude rc=%s: %s' "$rc" "$reason"
}

# Event name for a failed run_claude: 76 is a deferral by design, the rest are errors.
claude_failure_event() {
  if [ "$1" = "76" ]; then echo skip; else echo error; fi
}
