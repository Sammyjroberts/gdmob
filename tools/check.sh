#!/usr/bin/env bash
# Runs every check. Usage: GODOT=/path/to/godot tools/check.sh
# The GPU check needs a display; without one it runs under xvfb-run if present.
set -euo pipefail
GODOT="${GODOT:-godot}"
cd "$(dirname "$0")/.."
"$GODOT" --headless --path . --import >/dev/null 2>&1 || true
"$GODOT" --headless --path . -s tests/run_tests.gd
RUN=""
if [ -z "${DISPLAY:-}" ]; then
	command -v xvfb-run >/dev/null || { echo "no display: skipping GPU check"; exit 0; }
	RUN="xvfb-run -a"
fi
$RUN "$GODOT" --path . --rendering-driver "${GDMOB_DRIVER:-opengl3}" -s tests/render_check.gd
# Motion vectors need the Forward+ renderer: GDMOB_MOTION_VECTORS=1 runs that check too.
if [ -n "${GDMOB_MOTION_VECTORS:-}" ]; then
	$RUN "$GODOT" --path . --rendering-driver vulkan --fixed-fps 30 -s tests/motion_vector_check.gd
fi
