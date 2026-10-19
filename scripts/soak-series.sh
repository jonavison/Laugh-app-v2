#!/usr/bin/env bash
# Series soak (LAUGH_SOAK=1): every episode in a folder gets subtitle / seek / pause / speed
# checks, then continuous playback. Relaunches after a crash and records it.
#   ./scripts/soak-series.sh "/path/to/Season folder"
# Env: PLAY_MINUTES (default 40), MAX_EPISODES (default all), START_INDEX (default 0).
# No Accessibility / osascript required.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ROOT_DIR}/.build/DevLaughPlayer.app"
BIN="${APP}/Contents/MacOS/LaughPlayer"
FOLDER="${1:?usage: soak-series.sh <folder>}"
PLAY_MINUTES="${PLAY_MINUTES:-40}"
MAX_EPISODES="${MAX_EPISODES:-0}"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="${ROOT_DIR}/.build/soak/${RUN_ID}"
mkdir -p "${LOG_DIR}"
PLAYLIST="${LOG_DIR}/playlist.txt"
REPORT="${LOG_DIR}/report.txt"
CRASH_DIR="${HOME}/Library/Logs/DiagnosticReports"

say() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "${REPORT}"; }

find "${FOLDER}" -maxdepth 1 -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.m4v' \) | sort >"${PLAYLIST}"
if (( MAX_EPISODES > 0 )); then
  head -n "${MAX_EPISODES}" "${PLAYLIST}" >"${PLAYLIST}.tmp" && mv "${PLAYLIST}.tmp" "${PLAYLIST}"
fi
TOTAL=$(wc -l <"${PLAYLIST}" | tr -d ' ')
(( TOTAL > 0 )) || { echo "no media in ${FOLDER}" >&2; exit 2; }

say "=== soak ${RUN_ID}: ${TOTAL} episodes, ${PLAY_MINUTES} min continuous each ==="
say "logs: ${LOG_DIR}"
(cd "${ROOT_DIR}" && ./scripts/assemble-dev-app.sh debug) >"${LOG_DIR}/build.log" 2>&1 || { say "build failed"; exit 1; }

caffeinate -dimsu -w $$ &

index="${START_INDEX:-0}"
launch=0
crashes=0
retried_index=-1
while (( index < TOTAL )); do
  launch=$((launch + 1))
  media="$(sed -n "$((index + 1))p" "${PLAYLIST}")"
  log="${LOG_DIR}/launch-${launch}.log"
  marker="${LOG_DIR}/.launch-${launch}"
  touch "${marker}"
  killall LaughPlayer 2>/dev/null || true
  sleep 1
  say "launch ${launch} at episode ${index}: $(basename "${media}")"
  LAUGH_SOAK=1 \
    LAUGH_SOAK_PLAYLIST="${PLAYLIST}" \
    LAUGH_SOAK_START_INDEX="${index}" \
    LAUGH_SOAK_PLAY_MINUTES="${PLAY_MINUTES}" \
    "${BIN}" "${media}" >"${log}" 2>&1 &
  pid=$!

  while kill -0 "${pid}" 2>/dev/null; do
    if grep -q '\[SOAK\] ALL DONE' "${log}"; then
      sleep 2
      kill "${pid}" 2>/dev/null
      break
    fi
    sleep 10
  done
  wait "${pid}" 2>/dev/null
  status=$?

  grep -h '\[SOAK\] EPISODE .* END' "${log}" | sed 's/^+[0-9]*ms //' | while read -r line; do say "${line}"; done

  if grep -q '\[SOAK\] ALL DONE' "${log}"; then
    say "harness finished cleanly (exit ${status})"
    break
  fi

  crashes=$((crashes + 1))
  report_file="$(find "${CRASH_DIR}" -maxdepth 1 -name 'LaughPlayer*' -newer "${marker}" 2>/dev/null | head -1)"
  last_begin="$(grep -o '\[SOAK\] EPISODE [0-9]* BEGIN' "${log}" | tail -1 | awk '{print $3}')"
  crashed_at="${last_begin:-${index}}"
  say "CRASH: LaughPlayer exited (status ${status}) during episode ${crashed_at}"
  [[ -n "${report_file}" ]] && { cp "${report_file}" "${LOG_DIR}/"; say "crash report: ${LOG_DIR}/$(basename "${report_file}")"; }
  tail -n 25 "${log}" >"${LOG_DIR}/crash-${launch}-tail.txt"

  if (( crashed_at == retried_index )); then
    index=$((crashed_at + 1))
  else
    retried_index="${crashed_at}"
    index="${crashed_at}"
  fi
done

cat "${LOG_DIR}"/launch-*.log >"${LOG_DIR}/all.log"
fails=$(grep -c '\[SOAK\] FAIL' "${LOG_DIR}/all.log" || true)
warns=$(grep -c 'SUB WARN' "${LOG_DIR}/all.log" || true)
passes=$(grep -c 'END result=PASS' "${LOG_DIR}/all.log" || true)
say "=== SUMMARY episodes_passed=${passes}/${TOTAL} checks_failed=${fails} subtitle_warnings=${warns} crashes=${crashes} ==="
grep -h '\[SOAK\] FAIL' "${LOG_DIR}/all.log" | sed 's/^+[0-9]*ms //' | while read -r line; do say "${line}"; done
(( fails == 0 && crashes == 0 )) && say "RESULT=PASS" || say "RESULT=FAIL"
