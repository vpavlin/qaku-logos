#!/usr/bin/env bash
# Render module/Main.qml offscreen against a mock `logos` bridge and save a PNG.
#   render.sh [out.png]              - mock WITH callModuleAsync (new Basecamp bridge)
#   render.sh --sync-only [out.png]  - mock WITHOUT it (Basecamp 0.2.0: sync fallback path)
#   render.sh --guest [out.png]      - viewer is not owner/admin (hidden afterVote results)
#   render.sh --scenes OUTDIR        - screenshot tour (scenes.qml): phases, share, settings,
#                                      team, guest scheduled/ended, Plan a day, Join several
# Logs visible-question count, mutate de-dupe, error toast and the call sequence.
# Override store paths via QTDECL / QTBASE / LOGOS_DS env vars.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
QTDECL=${QTDECL:-/nix/store/agvpq5n8vcqwnkmn8bp8rlczy3fdxm6n-qtdeclarative-6.9.2}
QTBASE=${QTBASE:-/nix/store/dkfr32yi7p8cdxsnll05q1kax19fl7ay-qtbase-6.9.2}
LOGOS_DS=${LOGOS_DS:-/nix/store/7iigyw9jzka7qz4p9rvv553agg4s8nzz-source/src/qml}
if [ "${1:-}" = "--scenes" ]; then SCENES=1; shift; else SCENES=0; fi
ARGS=()
while [ "${1:-}" = "--sync-only" ] || [ "${1:-}" = "--guest" ]; do ARGS+=("$1"); shift; done
OUT="${1:-$HERE/render.png}"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_QUICK_CONTROLS_STYLE=Basic
export QT_LOGGING_RULES="qml.debug=true;js.debug=true" QT_FORCE_STDERR_LOGGING=1
export QML_IMPORT_PATH="$QTDECL/lib/qt-6/qml:$LOGOS_DS"
export QT_PLUGIN_PATH="$QTBASE/lib/qt-6/plugins:$QTDECL/lib/qt-6/plugins"
export LD_LIBRARY_PATH="$QTBASE/lib:$QTDECL/lib"
if [ "$SCENES" = 1 ]; then
  mkdir -p "$OUT"
  timeout 60 "$QTDECL/bin/qml" "$HERE/scenes.qml" -- "$OUT"
else
  timeout 30 "$QTDECL/bin/qml" "$HERE/harness.qml" -- "${ARGS[@]}" "$OUT"
fi
echo "rendered -> $OUT"
