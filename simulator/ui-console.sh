#!/usr/bin/env bash
# Restarts the app and writes its console output to a file.  simulator/ui-console.sh FILE [seconds]
cd "$(dirname "$0")/.."
timeout "${2:-60}" simulator/sim.sh launch --console --terminate-running-process io.github.maxlu9769-lang.shallot > "$1" 2>&1
