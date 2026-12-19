#!/bin/bash
# Run the spike against the app's bundled FFmpeg dylibs.
HERE="$(cd "$(dirname "$0")" && pwd)"
export DYLD_LIBRARY_PATH="$HERE/../../Sources/LaughPlayer/codec-tools/lib"
exec "$HERE/.build/release/spike" "$@"
