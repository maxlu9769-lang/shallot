#!/usr/bin/env bash
# Installs the simulator build and starts it.  simulator/deploy.sh [--clean: also wipe its data]
source "$(dirname "$0")/../scripts/env.sh"; SIM="$ROOT/simulator/sim.sh"; ID=io.github.maxlu9769-lang.shallot
$SIM terminate $ID >/dev/null 2>&1; [ "${1:-}" = --clean ] && $SIM uninstall $ID >/dev/null 2>&1
timeout 100 $SIM install "$SHALLOT_BUILD/app/simulator/Shallot.app" 2>&1 | tail -1 | cut -c1-160
# After a reboot the home screen is portrait; file pickers are laid out wrongly unless it is turned first.
$SIM home >/dev/null 2>&1; $SIM orientation portrait >/dev/null 2>&1; $SIM orientation landscapeRight >/dev/null 2>&1; sleep 1
timeout 60 $SIM launch $ID 2>&1 | tail -1
