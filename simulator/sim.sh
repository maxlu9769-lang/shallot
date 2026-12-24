#!/usr/bin/env bash
# Runs x86sim, an iPad simulator for Linux, on the device called "ipad".
#
#   simulator/sim.sh start              boots it
#   simulator/sim.sh <arguments>        anything else x86sim understands
#
# Expects the unpacked AppImage in .simulator/x86sim-app; X86SIM_DATA is its data folder.
source "$(dirname "$0")/../scripts/env.sh"
export X86SIM_DATA="${X86SIM_DATA:-/var/tmp/x86sim-data}" X86SIM_CACHE="${X86SIM_CACHE:-/var/tmp/x86sim-cache}"
export X86SIM_APPLESIM="${X86SIM_APPLESIM:-$X86SIM_DATA/applesim}" APPDIR="$SHALLOT_TOOLS/x86sim-app/squashfs-root"
case "${1:-}" in
  start) exec "$APPDIR/AppRun" x86sim start ipad --wait 240 ;;
  stop) exec "$APPDIR/AppRun" x86sim stop ipad ;;
  *) exec "$APPDIR/AppRun" x86sim --phone ipad "$@" ;;
esac
