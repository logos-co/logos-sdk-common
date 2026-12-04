{
  description = "logos-sdk-common: Logos Core's language-neutral schema, ABI, commitment, and binding-description layer";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/cd648d6ea62bc0ffba91e61fcfe5e33c1e2004b1";
    # Only for nph 0.7.0 (release-25.11 has 0.6.1, which formats differently).
    nixpkgs-nph.url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
    # The specs under implementation.
    logos-lips = {
      url = "git+https://github.com/logos-co/logos-lips?ref=draft/logos-core-module-specs&rev=6cac8335af8cea0e5d4e2f9ccb2e584c5b27a7c2";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-nph,
      logos-lips,
    }:
    let
      inherit (nixpkgs) lib;
      # Every Nim derivation's source: the repository without its CI and flake files, so a change
      # there rebuilds nothing.
      nimSources = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.difference ./. (
          lib.fileset.unions (
            map lib.fileset.maybeMissing [
              ./.github
              ./flake.nix
              ./flake.lock
            ]
          )
        );
      };
      common = import ./nix/common.nix {
        inherit nixpkgs nixpkgs-nph logos-lips;
        tree = {
          root = ./.;
          inherit nimSources;
          dir = ".";
          # Option (c): the sources sit at the root, beside the tools.
          src = ".";
          srcPaths = [
            "logos_sdk_common"
            "logos_sdk_common.nim"
            "lcn_common.nim"
            "lcn_conform.nim"
          ];
          tests = "tests";
          nimble = "logos_sdk_common.nimble";
          spec = "spec";
        };
      };

      perSystem =
        system:
        let
          t = common.lib.forSystem system;
          deps = common.lib.mkDeps {
            inherit (t) pkgs;
            lockFile = ./nimble.lock;
            hashesFile = ./nix/nimble-deps.json;
          };
          nimDerivation = t.mkNimDerivation {
            inherit (t) nim;
            inherit deps;
          };
        in
        {
          inherit (t) pkgs nim;
          android = t.android {
            inherit nimDerivation nimSources;
            inherit (common) testFiles;
            mobileList = ./tests/mobile.list;
            packageRoots.LCN_COMMON_ROOT = nimSources;
          };
          ios = t.ios {
            inherit (t) nim;
            inherit deps nimSources;
            inherit (common) testFiles;
            mobileList = ./tests/mobile.list;
          };
        };
      bySystem = common.lib.forAllSystems perSystem;
    in
    common
    // {
      packages = common.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        common.packages.${system}
        // lib.optionalAttrs (s.android != null) {
          android-sdk = s.android.sdk.androidsdk;
          # [IMPL; DECISIONS G915] The NDK alone (3.3 GiB against the whole SDK's 7.1 GiB, none of it
          # in a binary cache: androidenv's packages are unfree), for a dependent that only builds
          # libraries, as core's phone packages do. The licence's acceptance stays here (I46).
          android-ndk = s.android.sdk.ndk-bundle;
          android-suites-x86_64 = s.android.suites-x86_64;
          android-suites-arm64 = s.android.suites-arm64;
        }
      );

      apps = common.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        common.apps.${system}
        // lib.optionalAttrs (s.android != null) {
          test-android = {
            type = "app";
            program = lib.getExe s.android.testAndroid;
          };
        }
        // lib.optionalAttrs (s.ios != null) {
          test-ios = {
            type = "app";
            program = lib.getExe s.ios.testIos;
          };
        }
      );

      checks = common.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        common.checks.${system}
        // common.lib.repoChecks {
          inherit system;
          package = "common";
          inherit (common) tree;
          mobileList = ./tests/mobile.list;
        }
        // lib.optionalAttrs (s.android != null) {
          # [DECISIONS G910] The audit of a library for a phone, over planted faults.
          mobile-audit-planted = s.android.auditPlanted;
        }
      );

      # CI's groups (nix/ci-layout.nix): one shard each; counts match .github/workflows/ci.yml.
      legacyPackages = common.lib.forAllSystems (
        system:
        common.lib.ciLayout {
          inherit (bySystem.${system}) pkgs;
          checks = self.checks.${system};
          shardCount = _: 1;
          headMinutes = null;
          weights =
            if builtins.pathExists ./nix/ci-weights.json then lib.importJSON ./nix/ci-weights.json else { };
        }
      );

      devShells = common.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        common.devShells.${system}
        // lib.optionalAttrs (s.android != null) {
          android = s.pkgs.mkShell {
            packages = [
              s.nim
              s.pkgs.nimble
              s.android.sdk.androidsdk
            ];
            ANDROID_SDK_ROOT = "${s.android.sdk.androidsdk}/libexec/android-sdk";
            ANDROID_NDK_ROOT = "${s.android.sdk.ndk-bundle}/libexec/android-sdk/ndk-bundle";
          };
        }
      );
    };
}
