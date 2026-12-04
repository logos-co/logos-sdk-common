# Android (DECISIONS I46, G124): the SDK pinned from nixpkgs' androidenv, every
# suite cross-compiled with its NDK, and `test-android`, which boots an x86_64
# emulator and runs those tests/mobile.list says run. aarch64 suites are built
# and checked, not run.
#
# Accepting the Android SDK license is the owner's answer (I46); it lives only in
# the package set below, which nothing outside this file uses.
{
  lib,
  pkgs,
  nixpkgs,
  system,
  nimDerivation,
  nimSources,
  testFiles,
  testVariants,
  # Which suites run on the emulator (tools/mobile.py).
  mobileList,
  # Where the packages' own files are on the emulator (logos_sdk_common/testing/repopaths.nim): each
  # variable and its package's source, `nimSources` for the repository under test.
  packageRoots,
  # The audit of a library for a phone (tools/libaudit.py), whose own check is here.
  mobileAudit,
}:
let
  androidPkgs = import nixpkgs {
    inherit system;
    config = {
      android_sdk.accept_license = true;
      # androidenv's packages are unfree; this set builds nothing else.
      allowUnfree = true;
    };
  };

  # Explicit versions from the pinned nixpkgs (its "latest", written out).
  platformVersion = "35";
  systemImageType = "default"; # AOSP: `adb root` works, no Google services
  sdk = androidPkgs.androidenv.composeAndroidPackages {
    cmdLineToolsVersion = "19.0";
    platformToolsVersion = "36.0.0";
    buildToolsVersions = [ "36.1.0" ];
    platformVersions = [ platformVersion ];
    includeEmulator = true;
    emulatorVersion = "36.3.10";
    includeSystemImages = true;
    systemImageTypes = [ systemImageType ];
    abiVersions = [ "x86_64" ];
    includeNDK = true;
    ndkVersions = [ "29.0.14206865" ];
    includeCmake = false;
  };

  # The oldest Android the binaries target: 13 (API 33), the owner's floor (I46,
  # revised 2026-11-19). Bionic has backtrace(), which the wipe audit
  # (sdk/src/logos_sdk/base/wipeaudit.c) needs, only from API 33.
  minApi = "33";
  ndkLlvm = "${sdk.ndk-bundle}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  ndkBin = "${ndkLlvm}/bin";

  abis = {
    x86_64 = {
      cpu = "amd64";
      triple = "x86_64-linux-android";
      target = "x86_64-linux-android${minApi}";
      machine = "Advanced Micro Devices X86-64";
      audit = "android-x86_64";
    };
    arm64-v8a = {
      cpu = "arm64";
      triple = "aarch64-linux-android";
      target = "aarch64-linux-android${minApi}";
      machine = "AArch64";
      audit = "android-arm64";
    };
  };

  # Every suite, under orc, refc and orc-release (the flake's baseVariants), for
  # one ABI. nixpkgs' Nim takes the C and C++ compilers from $CC and $CXX and
  # links with $CC; the NDK's clang finds its own sysroot.
  suites =
    abi:
    let
      a = abis.${abi};
      flags = lib.concatStringsSep " " [
        "--os:android"
        "--cpu:${a.cpu}"
        "--cc:clang"
        "--passC:--target=${a.target}"
        "--passL:--target=${a.target}"
      ];
    in
    nimDerivation {
      name = "logos-core-nim-android-suites-${abi}";
      src = nimSources;
      buildPhase = ''
        runHook preBuild
        export CC=${ndkBin}/clang CXX=${ndkBin}/clang++
        mkdir -p build/bin
      ''
      + lib.concatMapStrings (
        file:
        lib.concatMapStrings (variant: ''
          nim c ${variant.flags} ${flags} --hints:off \
            -o:build/bin/${lib.removeSuffix ".nim" (baseNameOf file)}-${variant.suffix} ${file}
        '') testVariants
      ) testFiles
      + ''
        runHook postBuild
      '';
      # The static check (G124): each binary is a PIE for this ABI and needs only
      # libraries every Android system has; libc++ is linked in (I46).
      installPhase = ''
        runHook preInstall
        for b in build/bin/*; do
          # Read whole, then searched: under stdenv's pipefail, `readelf | grep -q`
          # fails whenever grep stops reading before readelf has written it all.
          header=$(${ndkBin}/llvm-readelf -h "$b")
          grep -q 'Machine: *${a.machine}' <<<"$header" \
            || { echo "$b: not ${abi}"; exit 1; }
          grep -q 'Type: *DYN' <<<"$header" \
            || { echo "$b: not a PIE"; exit 1; }
          extra=$(${ndkBin}/llvm-readelf -d "$b" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' \
            | grep -vxE 'lib(c|m|dl|log)\.so' || true)
          [ -z "$extra" ] || { echo "$b needs $extra"; exit 1; }
        done
        install -Dm755 -t $out/bin build/bin/*
        runHook postInstall
      '';
      # The host's strip and patchelf have no business with Android binaries.
      dontFixup = true;
    };

  # What the suites read at run time, laid out as on the host: the repository
  # (they run from its root) and the packages it depends on.
  otherRoots = lib.filterAttrs (_: src: "${src}" != "${nimSources}") packageRoots;
  data = pkgs.runCommand "logos-core-nim-android-data" { } (
    ''
      mkdir -p $out
      cp -r ${nimSources} $out/repo
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (variable: src: "cp -r ${src} $out/${variable}\n") otherRoots
    )
  );
  # The variables, each with its directory beside the repository's.
  roots = {
    LCN_REPO_ROOT = "repo";
  }
  // lib.mapAttrs (variable: _: if otherRoots ? ${variable} then variable else "repo") packageRoots;

  x86_64 = suites "x86_64";
  arm64 = suites "arm64-v8a";

  # [DECISIONS G910] The audit's own check: a library it takes, and each planted fault it names, for
  # both ABIs, with the NDK's stub libraries of the lowest API level.
  auditPlanted = pkgs.runCommand "mobile-audit-planted" { } (
    ''
      echo 'int planted_call(void) { return 1; }' > good.c
      echo 'int planted_gone(void); int planted_call(void) { return planted_gone(); }' > undefined.c
      echo 'int planted_call(void) { return 1; } int planted_more(void) { return 2; }' > more.c
      printf '%s\n' '#include <dlfcn.h>' \
        'int planted_call(void) { return dlopen("x", RTLD_NOW) != 0; }' > mapping.c
      echo '_planted_call' > planted.exports
      refused() { # refused FAULT [ARG...]
        if audit "''${@:2}" 2> faults; then
          echo "not refused: $1"
          exit 1
        fi
        cat faults
        grep -qF -- "$1" faults
      }
    ''
    + lib.concatMapStrings (
      abi:
      let
        a = abis.${abi};
      in
      ''
        audit() {
          ${lib.getExe mobileAudit} --platform ${a.audit} \
            --platform-libs ${ndkLlvm}/sysroot/usr/lib/${a.triple}/${minApi} \
            --exports planted.exports "$@" libplanted.so
        }
        build() {
          ${ndkBin}/clang --target=${a.target} -shared -fPIC -Wl,-soname,libplanted.so \
            -Wl,-z,max-page-size=16384 -o libplanted.so "$@"
        }
        build good.c
        audit
        build undefined.c
        refused 'undefined symbol planted_gone: in no platform library it needs'
        build more.c
        refused 'exports planted_more, which is not on the list'
        build mapping.c -ldl
        refused 'refused symbol dlopen' --refuse=dlopen
        build good.c -Wl,--no-as-needed -lc++_shared
        refused 'needs libc++_shared.so'
        build good.c -Wl,-z,max-page-size=4096
        refused 'not 16 KiB'
      ''
    ) (lib.attrNames abis)
    + ''
      touch $out
    ''
  );

  testAndroid = pkgs.writeShellApplication {
    name = "test-android";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.python3
    ];
    text = ''
      # Built alongside, so a run also proves the aarch64 suites build and pass
      # their static check: ${arm64}
      sdk=${sdk.androidsdk}
      suites=${x86_64}/bin
      data=${data}
      # One "variable directory" per line.
      roots=${
        lib.escapeShellArg (lib.concatStringsSep "\n" (lib.mapAttrsToList (n: d: "${n} ${d}") roots))
      }
      mobile=(python3 -I ${../tools/mobile.py})
      list=${mobileList}
      variants=(${lib.concatMapStringsSep " " (v: v.suffix) testVariants})
      systemImage="system-images;android-${platformVersion};${systemImageType};x86_64"
      ${builtins.readFile ./test-android.sh}
    '';
  };
in
{
  inherit sdk testAndroid auditPlanted;
  suites-x86_64 = x86_64;
  suites-arm64 = arm64;
}
