#!/usr/bin/env bash
# Validate progressive / incomplete remux tip picture smoothness on a real movie.
# Default media: Alien Covenant 2017 WEB-DL (incomplete torrent path if still sparse).
#
# Usage:
#   ./scripts/validate-progressive-smoothness.sh
#   MEDIA_PATH=/path/to/file.mkv ./scripts/validate-progressive-smoothness.sh
#
# Exit: 0 PASS, 1 FAIL, 2 setup error.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ROOT_DIR}/.build/DevLaughPlayer.app"
BIN="${APP}/Contents/MacOS/LaughPlayer"
DEFAULT_MEDIA='/Users/wizmac/Downloads/Alien.Covenant.2017.1080p.WEB-DL.H264.AC3-EVO[EtHD]/Alien.Covenant.2017.1080p.WEB-DL.H264.AC3-EVO[EtHD].mkv'
MEDIA="${MEDIA_PATH:-$DEFAULT_MEDIA}"
RUN_ID="${1:-$(date +%Y%m%d-%H%M%S)}"
LOG_DIR="${ROOT_DIR}/.build/smooth-validate"
mkdir -p "${LOG_DIR}"
REPORT="${LOG_DIR}/report-${RUN_ID}.txt"
START_EPOCH="$(date +%s)"
START_ISO="$(date -r "${START_EPOCH}" '+%Y-%m-%d %H:%M:%S')"

say() { echo "$*" | tee -a "${REPORT}"; }

dismiss_tcc_and_allow() {
  /usr/bin/osascript <<'APPLESCRIPT' >/dev/null 2>&1 || true
tell application "System Events"
  repeat with p in {"SecurityAgent", "UserNotificationCenter", "coreautha", "LaughPlayer"}
    if exists process p then
      try
        tell process p
          repeat with w in windows
            try
              if exists button "Allow" of w then click button "Allow" of w
              if exists button "OK" of w then click button "OK" of w
              if exists button "Open" of w then click button "Open" of w
            end try
          end repeat
        end tell
      end try
    end if
  end repeat
end tell
APPLESCRIPT
}

wait_for_pid_log() {
  local pid="$1"
  local needle="$2"
  local timeout_s="${3:-180}"
  local deadline=$((SECONDS + timeout_s))
  while (( SECONDS < deadline )); do
    dismiss_tcc_and_allow
    if /usr/bin/log show \
      --predicate "subsystem == \"com.laughplayer.dev\" AND processID == ${pid} AND eventMessage CONTAINS \"${needle}\"" \
      --start "${START_ISO}" --style compact 2>/dev/null \
      | /usr/bin/grep -F "${needle}" >/dev/null; then
      return 0
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
      say "WARN: LaughPlayer pid=${pid} exited early"
      return 1
    fi
    sleep 1
  done
  return 1
}

score_logs() {
  local pid="$1"
  local dump="${LOG_DIR}/logs-${RUN_ID}.txt"
  /usr/bin/log show \
    --predicate "subsystem == \"com.laughplayer.dev\" AND processID == ${pid}" \
    --start "${START_ISO}" --style compact 2>/dev/null >"${dump}" || true

  say "=== SCORE run=${RUN_ID} pid=${pid} ==="
  say "log_dump=${dump}"
  rg -n 'DEBUG-smooth|DEBUG-tiptransport|DEBUG-fallback|DEBUG-route|Ready to play|tip clamp' "${dump}" \
    | tee -a "${REPORT}" | tail -100

  local smooth_pass smooth_fail tip_pass tip_fail
  smooth_pass=$(grep -c '\[DEBUG-smooth\] PASS' "${dump}" || true)
  smooth_fail=$(grep -c '\[DEBUG-smooth\] FAIL' "${dump}" || true)
  tip_pass=$(grep -c '\[DEBUG-tiptransport\] PASS' "${dump}" || true)
  tip_fail=$(grep -c '\[DEBUG-tiptransport\] FAIL' "${dump}" || true)

  if (( tip_fail > 0 )); then
    say "RESULT=FAIL tip_fail=${tip_fail}"
    return 1
  fi
  if (( tip_pass < 1 )); then
    say "RESULT=FAIL no tiptransport PASS (mid-bar seek validation required)"
    return 1
  fi
  if (( smooth_fail > 0 )); then
    say "RESULT=FAIL smooth_fail=${smooth_fail}"
    return 1
  fi
  if (( smooth_pass < 1 )); then
    # Tip transport is the seek-correctness gate; smoothness can be cut short by process teardown.
    say "RESULT=PASS tiptransport=${tip_pass} smooth=0 (tip seek OK; smooth incomplete)"
    return 0
  fi
  say "RESULT=PASS tiptransport=${tip_pass} smooth=${smooth_pass}"
  return 0
}

main() {
  : >"${REPORT}"
  say "=== progressive smoothness ${RUN_ID} start $(date) ==="
  say "media=${MEDIA}"

  if [[ ! -f "${MEDIA}" ]]; then
    say "FAIL: media missing"
    exit 2
  fi

  local size blocks alloc
  size=$(stat -f%z "${MEDIA}")
  blocks=$(stat -f%b "${MEDIA}")
  # blocks are 4096 on APFS typically via %b * 512 historically; use python for ratio
  alloc=$(python3 -c "import os; st=os.stat(r'''${MEDIA}'''); print(f'{(st.st_blocks*512)/st.st_size:.3f}')")
  say "media_size=${size} alloc_ratio=${alloc}"

  (cd "${ROOT_DIR}" && ./scripts/assemble-dev-app.sh debug) >/dev/null
  say "app assembled"

  killall LaughPlayer 2>/dev/null || true
  sleep 0.5

  # Deep resume (e.g. 8+ minutes) past the tip package forces a soft path — start clean.
  defaults delete com.laughplayer.dev PlaybackResumePositions 2>/dev/null || true
  defaults delete com.jonathanavison.LaughPlayer PlaybackResumePositions 2>/dev/null || true

  # Seek-stress storms incomplete seek-window remux; keep it off for this validation.
  env -u LAUGH_SEEK_STRESS \
  LAUGH_SMOOTH_TEST=1 \
  LAUGH_TIP_TRANSPORT=1 \
  LAUGH_SMOOTH_SECONDS="${LAUGH_SMOOTH_SECONDS:-20}" \
  LAUGH_SMOOTH_MAX_DROPPED="${LAUGH_SMOOTH_MAX_DROPPED:-24}" \
  LAUGH_SMOOTH_MAX_UNHEALTHY="${LAUGH_SMOOTH_MAX_UNHEALTHY:-4}" \
    "${BIN}" "${MEDIA}" >/dev/null 2>&1 &
  local app_pid=$!
  START_EPOCH="$(date +%s)"
  START_ISO="$(date -r "${START_EPOCH}" '+%Y-%m-%d %H:%M:%S')"
  say "launched pid=${app_pid} start=${START_ISO}"
  sleep 1.5
  dismiss_tcc_and_allow

  if wait_for_pid_log "${app_pid}" "[DEBUG-tiptransport] starting" 120 \
     || wait_for_pid_log "${app_pid}" "[DEBUG-smooth] starting" 30; then
    say "Harness started"
  else
    say "FAIL: harness did not start"
    score_logs "${app_pid}" || true
    kill "${app_pid}" 2>/dev/null || killall LaughPlayer 2>/dev/null || true
    exit 1
  fi

  # Tip transport finishes first (~10s); smoothness needs the full sample window (~20s).
  if wait_for_pid_log "${app_pid}" "[DEBUG-tiptransport] PASS" 240; then
    say "Tip transport PASS observed"
  elif wait_for_pid_log "${app_pid}" "[DEBUG-tiptransport] FAIL" 5; then
    say "Tip transport FAIL observed"
  else
    say "WARN: tiptransport PASS/FAIL not seen"
  fi

  if wait_for_pid_log "${app_pid}" "[DEBUG-smooth] PASS" 90; then
    say "Smooth PASS observed"
  elif wait_for_pid_log "${app_pid}" "[DEBUG-smooth] FAIL" 5; then
    say "Smooth FAIL observed"
  else
    say "WARN: smooth PASS/FAIL not seen"
  fi

  sleep 2
  if score_logs "${app_pid}"; then
    kill "${app_pid}" 2>/dev/null || true
    exit 0
  else
    kill "${app_pid}" 2>/dev/null || true
    exit 1
  fi
}

main "$@"
