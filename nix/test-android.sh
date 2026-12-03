# The body of `nix run .#test-android` (nix/android.nix sets sdk, suites, data, roots, mobile, list,
# variants and systemImage). Boots a headless x86_64 emulator, pushes the cross-compiled suites and
# the data they read, runs each one the list says runs from the repository root, and stops the
# emulator. A device lost on the way is replaced once by a new one, and the suite it was running
# runs again there. Exits 0 only when each suite ran and passed (tools/mobile.py). Needs /dev/kvm.
#
# Usage: test-android [PATTERN]   the suites whose name, `<suite>-<variant>`, contains PATTERN.

selection=(--list "$list" --platform android --variants "${variants[@]}" --pattern="${1:-}")
planned=$("${mobile[@]}" plan "${selection[@]}")
if [ -z "$planned" ]; then
  echo "test-android: no suite to run" >&2
  exit 1
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "test-android: /dev/kvm is not usable by $(id -un)" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-android-XXXXXX")
export ANDROID_SDK_ROOT="$sdk/libexec/android-sdk"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_USER_HOME="$work/user"
export ANDROID_AVD_HOME="$work/avd"
mkdir "$ANDROID_USER_HOME" "$work/logs"

# Replaces the shell by a program that has none of its descriptors but the standard three. An adb
# server and an emulator outlive the command that started them, and would hold a lock of our
# caller's.
bare() {
  local fd
  for fd in "/proc/$BASHPID/fd"/*; do
    fd=${fd##*/}
    if [ "$fd" -gt 2 ]; then
      exec {fd}>&-
    fi
  done
  exec "$@"
}

adb() { # adb SECONDS ARG...
  (bare timeout --foreground -k 10 "$1" "$ANDROID_SDK_ROOT/platform-tools/adb" "${@:2}") </dev/null
}

unused() { # unused PORT: nothing listens there
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# An adb server of this run's own, at a port below those Linux gives out. It is told of this run's
# emulator by the emulator; it looks for no others, and another server, which looks at ports 5555 to
# 5585, does not find this run's.
export ADB_LOCAL_TRANSPORT_MAX_PORT=5554
for port in $(shuf -i 20000-29999 -n 20); do
  if unused "$port"; then
    export ANDROID_ADB_SERVER_PORT="$port"
    break
  fi
done

emulator=""
state() { # what is known of a device that does not answer
  local runs="has ended"
  sleep 3 # a killed emulator takes a moment to end
  if kill -0 "$emulator" 2>/dev/null; then
    runs="still runs"
  fi
  echo "test-android: adb sees: $(adb 20 devices 2>&1 | tr '\n' ' ')" >&2
  echo "test-android: the emulator $runs; the end of its log:" >&2
  tail -20 "$work/emulator.log" >&2
}

halt() { # stops the emulator, if there is one
  if [ -z "$emulator" ]; then
    return
  fi
  adb 20 emu kill >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    kill -0 "$emulator" 2>/dev/null || break
    sleep 1
  done
  kill -9 "$emulator" 2>/dev/null || true
  wait "$emulator" 2>/dev/null || true
  emulator=""
}

stop() {
  halt
  adb 20 kill-server >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap stop EXIT

adb 60 start-server >"$work/adb.log" 2>&1 || {
  cat "$work/adb.log" >&2
  exit 1
}

dest=/data/local/tmp/lcn

# Starts a new device and gives it the suites and their data. Up to five minutes for it to boot.
boot() {
  local port half
  for half in $(shuf -i 2793-2840); do
    port=$((2 * half))
    if unused "$port" && unused "$((port + 1))"; then
      break
    fi
  done
  export ANDROID_SERIAL="emulator-$port"
  rm -rf "$ANDROID_AVD_HOME"
  mkdir "$ANDROID_AVD_HOME"
  echo no | "$sdk/bin/avdmanager" create avd --force -n lcn -k "$systemImage" \
    -p "$ANDROID_AVD_HOME/lcn.avd" >/dev/null || return 1

  echo "test-android: booting $systemImage on $ANDROID_SERIAL" >&2
  # 4 GiB: the largest suite, test_rmap under refc, uses 2.8, and the device's default is 2.
  bare "$ANDROID_SDK_ROOT/emulator/emulator" -avd lcn -port "$port" -memory 4096 -no-window -no-audio \
    -no-boot-anim -no-snapshot -gpu swiftshader_indirect -accel on \
    </dev/null >"$work/emulator.log" 2>&1 &
  emulator=$!
  local end=$((SECONDS + 300))
  until [ "$(adb 20 shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
    if ! kill -0 "$emulator" 2>/dev/null || [ "$SECONDS" -gt "$end" ]; then
      echo "test-android: $ANDROID_SERIAL did not boot" >&2
      state
      return 1
    fi
    sleep 2
  done
  echo "test-android: booted" >&2
  # The memory the device has, which -memory sets.
  echo "test-android: $(adb 20 shell grep -E "'^Mem(Total|Available):'" /proc/meminfo | tr -s ' \r\n' ' ')" >&2

  # Store files arrive read-only. The suites write under $dest/tmp, and the rest stays writable as in a
  # checkout.
  adb 60 shell mkdir -p "$dest" &&
    adb 900 push "$data/." "$suites" "$dest/" >/dev/null &&
    adb 60 shell chmod -R u+w "$dest"
}

# A run has two devices at most, the first and the one that replaces it.
devices=0
device() {
  while [ "$devices" -lt 2 ]; do
    halt
    devices=$((devices + 1))
    if boot; then
      return 0
    fi
  done
  echo "test-android: no device is left to run on" >&2
  return 1
}

environment="export UNITTEST2_OUTPUT_LVL=VERBOSE LCN_TMP_DIR=$dest/tmp"
while read -r variable directory; do
  environment+=" $variable=$dest/$directory"
done <<<"$roots"

# The device writes the suite's exit status, as the last line: without it the suite did not end, and
# the device is taken for lost. Half an hour for a suite.
run() { # run NAME
  echo "=== $1"
  adb 1800 shell "$environment
    rm -rf $dest/tmp && mkdir $dest/tmp && cd $dest/repo && $dest/bin/$1 2>&1
    status=\$?; echo; echo LCN_EXIT=\$status" 2>&1 | tee "$work/logs/$1.log" || true
  tail -n 1 "$work/logs/$1.log" | grep -qE '^LCN_EXIT=[0-9]+$'
}

# Each replacement, by the suite its device was lost in.
replaced=()
if device; then
  while read -r name; do
    until run "$name"; do
      echo "test-android: $ANDROID_SERIAL was lost while it ran $name" >&2
      state
      device || break 2
      replaced+=(--replaced "$name")
    done
  done <<<"$planned"
fi

"${mobile[@]}" report "${selection[@]}" --logs "$work/logs" --built "$suites" "${replaced[@]}"
