# Nim 2.2.14 on top of nixpkgs' own Nim 2.2 (2.2.4 on release-25.11, 2.2.12 on release-26.11), as
# logos-storage-nim does. 2.2.10 has a refc heap-corruption bug (Nim#25992), so nothing older than 2.2.14.
#
# Use `lcn-nim`: this overlay's name for its Nim, which no nixpkgs defines. `nim-2_2` is the same
# derivation, kept for those who name it. On release-26.11 nixpkgs' own `nim` is 2.2.14 too, but without
# the limit on C compilers below (G769).
final: prev:
let
  # nixpkgs up to release-25.11 names Nim 2.2 `nim-unwrapped-2_2` and `nim-2_2`. release-26.11 has only
  # `nim-unwrapped` and `nim`: its `nim-unwrapped-2_2` is an alias that throws, and `nim-2_2` is gone.
  # Each is overridden under the name the given nixpkgs has, and the old names stay this overlay's names
  # for the results, so it can also be applied over itself.
  oldNames = prev ? "nim-2_2";
  unwrappedName = if oldNames then "nim-unwrapped-2_2" else "nim-unwrapped";
  wrappedName = if oldNames then "nim-2_2" else "nim";
in
{
  ${unwrappedName} = prev.${unwrappedName}.overrideAttrs (old: rec {
    version = "2.2.14";
    src = prev.fetchurl {
      url = "https://nim-lang.org/download/nim-${version}.tar.xz";
      hash = "sha256-iSc/g/I3lGX0lMgnHv46Y82eeJITCLhHP0/+1TjbtTY=";
    };
    # extra-mangling-2.patch (25.11) does not apply to 2.2.14. 26.11's extra-mangling.patch does: it
    # rotates the module part of Nim's internal C names, to keep store paths out of them. Ours have none
    # (builds copy the packages into nimbledeps/pkgs2, a path Nim 2.2.14 drops), and without it both
    # pins build one Nim 2.2.14, with the same internal names. openssl.patch only changes how
    # std/openssl loads libssl, which nothing here imports. The `nim-overlay` check lists the patches
    # left on both pins, so a rename shows there.
    patches = builtins.filter (
      p:
      !(builtins.elem (baseNameOf (toString p)) [
        "extra-mangling-2.patch"
        "extra-mangling.patch"
        "openssl.patch"
      ])
    ) old.patches;
    # 2.2.10 and later no longer compile with this flag.
    kochArgs = builtins.filter (f: f != "-d:nativeStacktrace") old.kochArgs;
  });
  # [DECISIONS G769] Nim counts the machine's processors and starts that many C compilers, whatever
  # `cores` a nix build was given. The wrapper's own configuration says it, as it names `$CC`: so it
  # holds for a suite, for the compilers a running suite starts (they inherit NIM_CONFIG_PATH) and for
  # Nimble below, and no build reads one more configuration file. Not in a dev shell: its NIX_BUILD_CORES
  # is the one its environment was built with, whatever `--option cores` says later.
  nim-2_2 = prev.${wrappedName}.overrideAttrs (old: {
    postBuild = (old.postBuild or "") + ''
      cat >> config/config.nims << 'WTF'

      if existsEnv"NIX_BUILD_CORES" and not existsEnv"IN_NIX_SHELL":
        switch("parallelBuild", getEnv"NIX_BUILD_CORES")
      WTF
    '';
  });
  lcn-nim = final.nim-2_2;
  # [G436] Nimble 0.26.2 from that tree's dist/nimble, in place of nixpkgs' 0.20.1, for the dev shell
  # and the android shell.
  nimble = final.callPackage ./nimble.nix { nim = final.lcn-nim; };
}
// prev.lib.optionalAttrs (!oldNames) { nim-unwrapped-2_2 = final.nim-unwrapped; }
