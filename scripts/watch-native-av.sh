#!/usr/bin/env bash
# Live PASS/FAIL for NativeDemuxEngine A/V while DevLaughPlayer is open.
#
# Reads BOTH:
#   1) Apple [DEBUG-native] frames=/dropped= (can stay flat while picture still judders)
#   2) CoreMedia IQ stats: dropped / >16ms late / evicted  + on-glass duration
#      (8.3ms on-glass on a 120Hz display = skipped refreshes = visible stutter)
#
# Usage:
#   ./scripts/watch-native-av.sh
#   ./scripts/watch-native-av.sh --seconds 300 --max-climb 5 --max-window 3
#   ./scripts/watch-native-av.sh --relaunch [path/to/file.mkv]
#   pnpm run dev:av
#
# Exit: 0 PASS, 1 FAIL, 2 setup.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ROOT_DIR}/.build/DevLaughPlayer.app"
BIN="${APP}/Contents/MacOS/LaughPlayer"

SECONDS_TOTAL=300
MAX_CLIMB=5
MAX_WINDOW=3
MAX_CM_DROPPED=6      # sum of CM "dropped: N" in the sample window
MAX_CM_LATE=6         # sum of ">16ms late: N"
MAX_CM_EVICTED=12     # sum of "evicted: N"
MAX_SHORT_GLASS=3     # count of on-glass < 15ms samples in window (bad cadence)
RELAUNCH=false
MEDIA=""
SAMPLE_SECS=5

while [[ $# -gt 0 ]]; do
  case "$1" in
    --seconds) SECONDS_TOTAL="${2:?}"; shift 2 ;;
    --max-climb) MAX_CLIMB="${2:?}"; shift 2 ;;
    --max-window) MAX_WINDOW="${2:?}"; shift 2 ;;
    --relaunch) RELAUNCH=true; shift ;;
    --help|-h)
      sed -n '2,22p' "$0"
      exit 0
      ;;
    *)
      MEDIA="$1"
      shift
      ;;
  esac
done

say() { printf '%s\n' "$*"; }
die() { say "FAIL: $*"; exit 1; }
setup() { say "SETUP: $*"; exit 2; }

if [[ "${RELAUNCH}" == "true" ]]; then
  if [[ ! -x "${BIN}" ]]; then
    say "Building DevLaughPlayer…"
    (cd "${ROOT_DIR}" && ./scripts/assemble-dev-app.sh debug) || setup "assemble-dev-app failed"
  fi
  killall LaughPlayer 2>/dev/null || true
  sleep 0.3
  export LAUGH_NATIVE_AV_TRACE=1
  export LAUGH_NATIVE_AV_TEST=1
  export LAUGH_NATIVE_AV_SECONDS="${SECONDS_TOTAL}"
  export LAUGH_NATIVE_AV_MAX_CLIMB="${MAX_CLIMB}"
  export LAUGH_NATIVE_AV_MAX_WINDOW="${MAX_WINDOW}"
  if [[ -n "${MEDIA}" ]]; then
    say "Relaunching with TRACE+TEST, opening: ${MEDIA}"
    open -n -a "${APP}" --env LAUGH_NATIVE_AV_TRACE=1 --env LAUGH_NATIVE_AV_TEST=1 \
      --env "LAUGH_NATIVE_AV_SECONDS=${SECONDS_TOTAL}" \
      --env "LAUGH_NATIVE_AV_MAX_CLIMB=${MAX_CLIMB}" \
      --env "LAUGH_NATIVE_AV_MAX_WINDOW=${MAX_WINDOW}" \
      "${MEDIA}"
  else
    say "Relaunching with TRACE+TEST (open a complete MKV in the app)"
    open -n -a "${APP}" --env LAUGH_NATIVE_AV_TRACE=1 --env LAUGH_NATIVE_AV_TEST=1 \
      --env "LAUGH_NATIVE_AV_SECONDS=${SECONDS_TOTAL}" \
      --env "LAUGH_NATIVE_AV_MAX_CLIMB=${MAX_CLIMB}" \
      --env "LAUGH_NATIVE_AV_MAX_WINDOW=${MAX_WINDOW}"
  fi
  sleep 2
fi

if ! pgrep -x LaughPlayer >/dev/null 2>&1; then
  setup "LaughPlayer not running. Start with: pnpm run dev   or   $0 --relaunch [file.mkv]"
fi

PID="$(pgrep -n -x LaughPlayer || true)"
say "Watching native A/V pid=${PID} for ${SECONDS_TOTAL}s"
say "Gates: Apple climb≤${MAX_CLIMB} / 30s≤${MAX_WINDOW}; CM drop≤${MAX_CM_DROPPED} late≤${MAX_CM_LATE} evict≤${MAX_CM_EVICTED}; short-glass≤${MAX_SHORT_GLASS}"
say "Play a native-routed file (complete MKV, AAC/HEVC). Ctrl+C to abort."
say ""
printf '%-8s %8s %6s %5s %5s %5s %5s %6s %8s %s\n' \
  "wall" "frames" "drop" "Δ" "cmD" "cmL" "cmE" "glass" "audio" "note"
printf '%-8s %8s %6s %5s %5s %5s %5s %6s %8s %s\n' \
  "--------" "--------" "------" "-----" "-----" "-----" "-----" "------" "--------" "----"

START="$(date +%s)"
# Decoder/display often sheds a few frames in the first ~40s after open/seek; arm later.
WARMUP_UNTIL=$((START + 45))
baseline=""
prev=""
fail=0
fail_reason=""
saw_sample=0
harness_pass=0
harness_fail=0
hist_t=()
hist_d=()

deadline=$((START + SECONDS_TOTAL))
while [[ "$(date +%s)" -lt "${deadline}" ]]; do
  now="$(date +%s)"
  block="$(/usr/bin/log show --last "$((SAMPLE_SECS + 3))s" \
    --predicate 'subsystem == "com.laughplayer.dev" AND (eventMessage CONTAINS "[DEBUG-native] frames=" OR eventMessage CONTAINS "[DEBUG-native-av]")' \
    --style compact 2>/dev/null || true)"

  # Only CM lines stamped after warmup — startup late/evict must not poison the first armed sample.
  cm_raw="$(/usr/bin/log show --last "$((SAMPLE_SECS + 3))s" \
    --predicate 'process == "LaughPlayer" AND (eventMessage CONTAINS "piqca_gmstats_dump" OR eventMessage CONTAINS "on glass for")' \
    --style compact 2>/dev/null || true)"
  cm_block=""
  if [[ "${now}" -ge "${WARMUP_UNTIL}" && -n "${cm_raw}" ]]; then
    while IFS= read -r cm_line; do
      [[ -z "${cm_line}" ]] && continue
      # compact: "2026-12-12 23:35:03.956 Df …"
      ts="$(echo "${cm_line}" | awk '{print $1" "$2}' | cut -d. -f1)"
      epoch="$(date -j -f '%Y-%m-%d %H:%M:%S' "${ts}" '+%s' 2>/dev/null || echo 0)"
      if [[ "${epoch}" -ge "${WARMUP_UNTIL}" ]]; then
        cm_block+="${cm_line}"$'\n'
      fi
    done <<< "${cm_raw}"
  fi

  if echo "${block}" | grep -q '\[DEBUG-native-av\] PASS'; then harness_pass=1; fi
  if echo "${block}" | grep -q '\[DEBUG-native-av\] FAIL'; then
    harness_fail=1
    fail=1
    fail_reason="$(echo "${block}" | grep '\[DEBUG-native-av\] FAIL' | tail -1 | sed 's/.*\[DEBUG-native-av\] //')"
  fi

  # CoreMedia window sums (post-warmup lines only).
  # IMPORTANT: do not re-scan digits after matching ">16ms late: N" — that would
  # pick up the literal "16" in the label and false-FAIL every clean sample.
  cmD=0; cmL=0; cmE=0; shortGlass=0
  while read -r n; do
    [[ -n "$n" ]] && cmD=$((cmD + n))
  done < <(echo "${cm_block}" | rg -o 'dropped: [0-9]+' | sed 's/.*: //' || true)
  while read -r n; do
    [[ -n "$n" ]] && cmL=$((cmL + n))
  done < <(echo "${cm_block}" | rg -o '>16ms late: [0-9]+' | sed 's/.*: //' || true)
  while read -r n; do
    [[ -n "$n" ]] && cmE=$((cmE + n))
  done < <(echo "${cm_block}" | rg -o 'evicted: [0-9]+' | sed 's/.*: //' || true)
  while read -r ms; do
    [[ -n "$ms" ]] || continue
    if awk "BEGIN { exit !($ms < 15) }"; then
      shortGlass=$((shortGlass + 1))
    fi
  done < <(echo "${cm_block}" | rg -o 'on glass for: [0-9.]+ ms' | sed 's/.*: //; s/ ms//' || true)

  line="$(echo "${block}" | grep '\[DEBUG-native\] frames=' | tail -1 || true)"
  if [[ -z "${line}" ]]; then
    sleep "${SAMPLE_SECS}"
    continue
  fi

  frames="$(echo "${line}" | sed -n 's/.*frames=\([0-9]*\).*/\1/p')"
  dropped="$(echo "${line}" | sed -n 's/.*dropped=\([0-9]*\).*/\1/p')"
  audio="$(echo "${line}" | sed -n 's/.* audio=\([a-z]*\).*/\1/p')"
  [[ -z "${audio}" ]] && audio="?"

  delta=""
  note=""
  win=""
  if [[ -n "${dropped}" && -n "${prev}" ]]; then
    delta=$((dropped - prev))
  fi

  if [[ -n "${dropped}" ]]; then
    hist_t+=("${now}")
    hist_d+=("${dropped}")
    while [[ ${#hist_t[@]} -gt 0 && $(( now - hist_t[0] )) -gt 40 ]]; do
      hist_t=("${hist_t[@]:1}")
      hist_d=("${hist_d[@]:1}")
    done
    if [[ ${#hist_t[@]} -ge 2 ]]; then
      for i in "${!hist_t[@]}"; do
        span=$(( now - hist_t[i] ))
        if [[ "${span}" -ge 25 && "${span}" -le 40 ]]; then
          w=$(( dropped - hist_d[i] ))
          if [[ -z "${win}" ]] || [[ "${w}" -gt "${win}" ]]; then win="${w}"; fi
        fi
      done
    fi
  fi

  glass_note="ok"
  if [[ "${shortGlass}" -gt 0 ]]; then glass_note="bad${shortGlass}"; fi

  if [[ "${now}" -lt "${WARMUP_UNTIL}" ]]; then
    note="warmup"
    baseline="${dropped}"
  else
    if [[ -z "${baseline}" && -n "${dropped}" ]]; then
      baseline="${dropped}"
      note="baseline=${baseline}"
    elif [[ -n "${baseline}" && -n "${dropped}" ]]; then
      climb=$((dropped - baseline))
      if [[ "${climb}" -gt "${MAX_CLIMB}" ]]; then
        note="APPLE Δ${climb}>${MAX_CLIMB}"
        fail=1
        fail_reason="Apple dropped ${baseline}→${dropped} (Δ${climb} > ${MAX_CLIMB})"
      elif [[ -n "${win}" && "${win}" -gt "${MAX_WINDOW}" ]]; then
        note="APPLE30 Δ${win}>${MAX_WINDOW}"
        fail=1
        fail_reason="Apple 30s window climb ${win} > ${MAX_WINDOW}"
      elif [[ "${cmD}" -gt "${MAX_CM_DROPPED}" ]]; then
        note="CM_DROP ${cmD}>${MAX_CM_DROPPED}"
        fail=1
        fail_reason="CoreMedia dropped sum ${cmD} > ${MAX_CM_DROPPED} (picture stutter)"
      elif [[ "${cmL}" -gt "${MAX_CM_LATE}" ]]; then
        note="CM_LATE ${cmL}>${MAX_CM_LATE}"
        fail=1
        fail_reason="CoreMedia >16ms late sum ${cmL} > ${MAX_CM_LATE}"
      elif [[ "${cmE}" -gt "${MAX_CM_EVICTED}" ]]; then
        note="CM_EVICT ${cmE}>${MAX_CM_EVICTED}"
        fail=1
        fail_reason="CoreMedia evicted sum ${cmE} > ${MAX_CM_EVICTED}"
      elif [[ "${shortGlass}" -gt "${MAX_SHORT_GLASS}" ]]; then
        note="GLASS ${shortGlass}>${MAX_SHORT_GLASS}"
        fail=1
        fail_reason="on-glass <15ms count ${shortGlass} > ${MAX_SHORT_GLASS} (cadence break / judder)"
      elif [[ "${delta}" == "0" && "${cmD}" -eq 0 && "${cmL}" -eq 0 ]]; then
        note="flat"
      else
        note="ok a=${climb} cm=${cmD}/${cmL}/${cmE}"
      fi
    fi
  fi

  if [[ "${audio}" == "failed" ]]; then
    note="${note}+AUDIO_FAIL"
    fail=1
    fail_reason="audio renderer failed"
  fi

  saw_sample=1
  printf '%-8s %8s %6s %5s %5s %5s %5s %6s %8s %s\n' \
    "$(date +%H:%M:%S)" "${frames}" "${dropped}" "${delta}" "${cmD}" "${cmL}" "${cmE}" "${glass_note}" "${audio}" "${note}"
  prev="${dropped}"

  if [[ "${fail}" -eq 1 ]]; then
    say ""
    die "${fail_reason}"
  fi
  sleep "${SAMPLE_SECS}"
done

say ""
if [[ "${harness_fail}" -eq 1 ]]; then
  die "${fail_reason:-in-app harness FAIL}"
fi
if [[ "${saw_sample}" -eq 0 ]]; then
  setup "no [DEBUG-native] frames= samples. Relaunch with: $0 --relaunch [file.mkv]"
fi
say "PASS apple drop baseline=${baseline:-?} last=${prev:-?}; CM gates held; audio ok over ${SECONDS_TOTAL}s"
exit 0
