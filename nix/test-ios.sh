# The body of `nix run .#test-ios` (nix/ios.nix sets sources, deps, suites, variants, mobile and
# list). Needs Xcode with an iOS simulator runtime. Builds every suite it is given under
# every variant for the arm64 iOS simulator and, under orc, for arm64 iOS devices
# (built and checked, not run); creates a simulator, runs each simulator suite
# the list says runs from the repository root, and deletes the simulator. Exits 0 only when each of
# them ran and passed (tools/mobile.py).
#
# Usage: test-ios [PATTERN]   the suites whose name, `<suite>-<variant>`, contains PATTERN.

pattern="${1:-}"
suffixes=()
while read -r suffix _; do
  suffixes+=("$suffix")
done <<<"$variants"
selection=(--list "$list" --platform ios --variants "${suffixes[@]}" --pattern="$pattern")
planned=$("${mobile[@]}" plan "${selection[@]}")
if [ -z "$planned" ]; then
  echo "test-ios: no suite to run" >&2
  exit 1
fi
minIos=15.0 # [IMPL] the oldest iOS the binaries target

if ! simSdk=$(xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null) ||
  ! devSdk=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null); then
  echo "test-ios: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
toolchain=$(dirname "$(xcrun --sdk iphonesimulator -f clang)")
# Xcode's compilers only: Nim compiles C++ with whatever `clang++` is on PATH,
# and a Nix shell's clang wrapper would add the macOS SDK.
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"
unset SDKROOT MACOSX_DEPLOYMENT_TARGET

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-ios-XXXXXX")
udid=""
cleanup() {
  if [ -n "$udid" ]; then
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# The repository as the suites see it, with nimble.paths naming the locked
# dependencies the way `nimble setup -l` would.
cp -R "$sources" "$work/repo"
chmod -R u+w "$work/repo"
echo '--noNimblePath' >"$work/repo/nimble.paths"
while read -r dirName src; do
  srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
    "$src"/*.nimble | head -1)
  echo "--path:\"$src${srcDir:+/$srcDir}\"" >>"$work/repo/nimble.paths"
  echo "test-ios: dependency $dirName" >&2
done <<<"$deps"

build() { # build TARGET SDK SUFFIX FLAGS TEST OUT
  local target=$1 sdk=$2 suffix=$3 flags=$4 test=$5 out=$6
  local name
  name=$(basename "$test" .nim)
  # shellcheck disable=SC2086
  (cd "$work/repo" && nim c $flags --os:ios --cpu:arm64 --cc:clang --hints:off \
    --nimcache:"$work/nimcache/$target/$name-$suffix" \
    --passC:"-target $target -isysroot $sdk" --passL:"-target $target -isysroot $sdk" \
    -o:"$out/$name-$suffix" "$test" </dev/null)
}

mkdir -p "$work/sim" "$work/device"
while read -r suite; do
  test="$work/repo/$suite"
  name=$(basename "$test" .nim)
  matched=""
  while read -r suffix flags; do
    case "$name-$suffix" in *"$pattern"*) ;; *) continue ;; esac
    matched=1
    echo "test-ios: building $name-$suffix" >&2
    build "arm64-apple-ios$minIos-simulator" "$simSdk" "$suffix" "$flags" "$test" "$work/sim"
  done <<<"$variants"
  if [ -n "$matched" ]; then
    build "arm64-apple-ios$minIos" "$devSdk" orc "--mm:orc" "$test" "$work/device"
  fi
done <<<"$suites"

# The static check: each binary is arm64 for its platform (LC_BUILD_VERSION
# platform 7 is the simulator, 2 a device).
check() { # check DIR PLATFORM
  for b in "$1"/*; do
    if ! otool -l "$b" | grep -A3 LC_BUILD_VERSION | grep -qE "platform $2$"; then
      echo "test-ios: $b is not for platform $2" >&2
      exit 1
    fi
  done
}
check "$work/sim" 7
check "$work/device" 2

# `simctl spawn` starts a program with no working directory of its own; this
# launcher enters the repository first.
cat >"$work/cdrun.c" <<'EOF'
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: cdrun DIR PROGRAM [ARG...]\n"); return 2; }
  if (chdir(argv[1]) != 0) { perror(argv[1]); return 2; }
  execv(argv[2], argv + 2);
  perror(argv[2]);
  return 2;
}
EOF
"$CC" -target "arm64-apple-ios$minIos-simulator" -isysroot "$simSdk" -O2 \
  -o "$work/cdrun" "$work/cdrun.c"

# The newest iOS runtime installed, and the first iPhone it supports.
runtimes=$(xcrun simctl list runtimes -j)
runtime=$(jq -r '[.runtimes[] | select(.isAvailable and (.identifier | test("SimRuntime\\.iOS-[0-9]+-[0-9]+$")))]
  | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty' <<<"$runtimes")
if [ -z "$runtime" ]; then
  echo "test-ios: no iOS simulator runtime; run: xcodebuild -downloadPlatform iOS" >&2
  exit 1
fi
device=$(jq -r --arg r "$runtime" '.runtimes[] | select(.identifier == $r)
  | [.supportedDeviceTypes[] | select(.productFamily == "iPhone")] | first | .identifier // empty' <<<"$runtimes")
udid=$(xcrun simctl create "logos-core-nim-test-$$" "$device" "$runtime")
echo "test-ios: booting $device on $runtime" >&2
xcrun simctl boot "$udid"
# A first boot can stall in data migration (seen for hours in the iOS 27.2
# address-book migrator) while launchd already runs spawned programs, which is
# all the suites need. Wait a bounded time, then run them anyway: a simulator
# that cannot spawn fails every suite.
if ! timeout 300 xcrun simctl bootstatus "$udid" -b >/dev/null; then
  echo "test-ios: the simulator did not report booted within 300 s; running the suites anyway" >&2
fi

# A simulator sees the host's files: only what the suites write has its own place.
export SIMCTL_CHILD_LCN_REPO_ROOT="$work/repo"
export SIMCTL_CHILD_LCN_TMP_DIR="$work/tmp"
export SIMCTL_CHILD_UNITTEST2_OUTPUT_LVL=VERBOSE
mkdir "$work/logs"
while read -r name; do
  echo "=== $name"
  rm -rf "$work/tmp"
  mkdir "$work/tmp"
  status=0
  xcrun simctl spawn "$udid" "$work/cdrun" "$work/repo" "$work/sim/$name" </dev/null 2>&1 |
    tee "$work/logs/$name.log" || status=$?
  printf '\nLCN_EXIT=%s\n' "$status" >>"$work/logs/$name.log"
done <<<"$planned"

"${mobile[@]}" report "${selection[@]}" --logs "$work/logs" --built "$work/sim"
