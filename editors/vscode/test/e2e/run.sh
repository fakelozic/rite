#!/bin/sh
# End-to-end test of the client in a fully isolated VS Code: its own profile, extensions folder,
# HOME, XDG_RUNTIME_DIR and D-Bus session, a virtual display, and no core dumps. Nothing touches
# the user's VS Code or session. Needs `code`, xvfb-run and dbus-run-session. Run from
# editors/vscode after `npm run bundle`.
#   sh run.sh        against a fake rite (fake-rite.js): every client command
#   sh run.sh real   against the real server, ../../zig-out/bin/rite (build it first): diagnostics,
#                    hover, definition, outline, completion, unsaved edits, errors in a used file
#                    that isn't open, and a used file created on disk later (suite-real.js)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ext=$(cd "$here/../.." && pwd)
mode=${1:-fake}
case $mode in
fake) rite="$here/fake-rite.js"; suite="$here/suite.js"; fixture="$here/fixture" ;;
real)
    rite=$(cd "$ext/../.." && pwd)/zig-out/bin/rite
    [ -x "$rite" ] || { echo "FAIL: build rite first (zig build): $rite"; exit 1; }
    suite="$here/suite-real.js"; fixture="$here/fixture-real" ;;
*) echo "usage: sh run.sh [real]"; exit 64 ;;
esac
work="$ext/.zig-cache/e2e-$mode"
rm -rf "$work"
mkdir -p "$work/home/.local/bin" "$work/bin" "$work/run" "$work/data/User" "$work/extensions"
chmod 700 "$work/run"
# a copy of the fixture: the suites may create files in it
cp -R "$fixture" "$work/fixture"
fixture="$work/fixture"
# rite is reachable only through the ~/.local/bin fallback
ln -s "$rite" "$work/home/.local/bin/rite"
# openExternal ends in xdg-open: record the address instead of opening a browser
printf '#!/bin/sh\necho "$1" >> "%s"\n' "$work/opened.log" > "$work/bin/xdg-open"
chmod +x "$work/bin/xdg-open"
printf '{ "security.workspace.trust.enabled": false, "telemetry.telemetryLevel": "off", "update.mode": "none", "files.autoSave": "off", "extensions.autoUpdate": false, "workbench.startupEditor": "none" }\n' > "$work/data/User/settings.json"
node_dir=$(dirname "$(command -v node)")
electron=$(dirname "$(readlink -f "$(command -v code)")")/../code

status=0
env -i HOME="$work/home" XDG_RUNTIME_DIR="$work/run" PATH="$work/bin:$node_dir:/usr/bin:/bin" \
    FAKE_RITE_LOG="$work/fake-rite.log" OPENED_LOG="$work/opened.log" FAKE_RITE_PATH="$work/home/.local/bin/rite" \
    prlimit --core=1:1 dbus-run-session -- xvfb-run -a \
    "$electron" --no-sandbox --disable-gpu --disable-workspace-trust --password-store=basic \
    --user-data-dir="$work/data" --extensions-dir="$work/extensions" --disable-extensions \
    --extensionDevelopmentPath="$ext" --extensionTestsPath="$suite" "$fixture" \
    > "$work/vscode.log" 2>&1 || status=$?
grep -E '^ok |^AssertionError|^Error:|timed out waiting' "$work/vscode.log" || true
if [ "$mode" = real ]; then
    if [ "$status" -ne 0 ]; then echo "FAIL: VS Code exited with $status (log: $work/vscode.log)"; exit 1; fi
    exit 0
fi
echo "--- fake rite log"; cat "$work/fake-rite.log"
if [ "$status" -ne 0 ]; then echo "FAIL: VS Code exited with $status (log: $work/vscode.log)"; exit 1; fi
# deactivate stops the docs server
pid=$(sed -n 's/^docs //p' "$work/fake-rite.log" | head -n1)
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "FAIL: docs server $pid still running"; kill "$pid"; exit 1; fi
echo "ok docs server stopped on exit"
