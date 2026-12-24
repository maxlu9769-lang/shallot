# Paths shared by all scripts; source it. Every one can be set from outside.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Everything that is built or downloaded goes here, about 5 GB after a full build.
# The repository itself stays small.
export SHALLOT_BUILD="${SHALLOT_BUILD:-$ROOT/build}"
# Optional private copies of xtool, a Swift toolchain and the simulator.
export SHALLOT_TOOLS="${SHALLOT_TOOLS:-$ROOT/.tools}"
export JOBS="${JOBS:-$(nproc)}"
UPSTREAM="$SHALLOT_BUILD/upstream" # sources of Bambu Studio, see core/fetch-upstream.sh

# The Apple SDK that `xtool setup` extracts from Xcode.
if [ -z "${IOS_SDK_ROOT:-}" ]; then
  for folder in "$SHALLOT_TOOLS/xdg" "${XDG_CONFIG_HOME:-$HOME/.config}" "$HOME/.swiftpm"; do
    for candidate in "$folder/swiftpm/swift-sdks" "$folder/swift-sdks"; do
      [ -d "$candidate/darwin.artifactbundle/Developer/Platforms" ] && { IOS_SDK_ROOT="$candidate/darwin.artifactbundle/Developer/Platforms"; break 2; }
    done
  done
fi
export IOS_SDK_ROOT="${IOS_SDK_ROOT:-}"
need_sdk() { [ -d "$IOS_SDK_ROOT/iPhoneSimulator.platform" ] || { echo "No Apple SDK found. Run 'xtool setup' first, or set IOS_SDK_ROOT to its Developer/Platforms folder." >&2; exit 1; }; }
