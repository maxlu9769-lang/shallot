# Source this in test scripts. The first tap after a start or a transition can get lost.
S="$(dirname "${BASH_SOURCE[0]}")/sim.sh"
t() { $S tap "$1" >/dev/null 2>&1; }
seen() { $S snapshot 2>/dev/null | grep -q -F -- "$1"; }
# tap_until TARGET TEXT: taps until TEXT is on the screen
tap_until() { for _ in 1 2 3 4 5 6; do t "$1"; sleep 1; seen "$2" && return 0; done; echo "never appeared: $2"; return 1; }
