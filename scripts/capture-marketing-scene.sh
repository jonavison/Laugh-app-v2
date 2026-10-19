#!/usr/bin/env bash
# Capture one staged Laugh window for the website (no Accessibility needed).
#   scripts/capture-marketing-scene.sh <out.png> <media-path> "<LAUGH_SCENE spec>"
# See Sources/LaughPlayer/MarketingSceneHarness.swift for spec keys.
set -euo pipefail

out="$1"
media="$2"
spec="$3"
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/.build/DevLaughPlayer.app"
ready="$(mktemp -t laugh-scene).ready"
rm -f "$ready"

osascript -e 'quit app "DevLaughPlayer"' >/dev/null 2>&1 || true
sleep 1
killall LaughPlayer >/dev/null 2>&1 || true
sleep 1

open -n -a "$app" --env "LAUGH_SCENE=$spec" --env "LAUGH_SCENE_READY_FILE=$ready" "$media"

for _ in $(seq 1 240); do
  [[ -f "$ready" ]] && break
  sleep 0.5
done
if [[ ! -f "$ready" ]]; then
  echo "[capture] scene never became ready: $out" >&2
  exit 1
fi

wid="$(swift -e 'import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
for w in list where (w["kCGWindowOwnerName"] as? String) == "LaughPlayer" && (w["kCGWindowLayer"] as? Int) == 0 {
  print(w["kCGWindowNumber"]!); break
}' 2>/dev/null)"
mkdir -p "$(dirname "$out")"
screencapture -x -o -l "$wid" "$out"
rm -f "$ready"
echo "[capture] $out"
