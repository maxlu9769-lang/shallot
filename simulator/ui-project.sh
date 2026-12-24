#!/usr/bin/env bash
# Puts a 3MF into the app's own project folder; it then shows on the home page.  simulator/ui-project.sh FILE.3mf
cd "$(dirname "$0")/.."
D=$(simulator/sim.sh get_app_container io.github.maxlu9769-lang.shallot data 2>/dev/null | tail -1)
[ -d "$D/Documents" ] || { echo "app data not found: $D"; exit 1; }
mkdir -p "$D/Documents/项目" && cp "$1" "$D/Documents/项目/" && ls -la "$D/Documents/项目"
