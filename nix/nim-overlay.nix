# Nim 2.2.14 on top of nixpkgs' 2.2.4, as logos-storage-nim does. 2.2.10 has a
# refc heap-corruption bug (Nim#25992), so nothing older than 2.2.14.
final: prev: {
  nim-unwrapped-2_2 = prev.nim-unwrapped-2_2.overrideAttrs (old: rec {
    version = "2.2.14";
    src = prev.fetchurl {
      url = "https://nim-lang.org/download/nim-${version}.tar.xz";
      hash = "sha256-iSc/g/I3lGX0lMgnHv46Y82eeJITCLhHP0/+1TjbtTY=";
    };
    # Neither patch applies to 2.2.14; openssl.patch only changes how
    # std/openssl loads libssl, which nothing here imports.
    patches = builtins.filter (
      p:
      !(builtins.elem (baseNameOf (toString p)) [
        "extra-mangling-2.patch"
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
  nim-2_2 = prev.nim-2_2.overrideAttrs (old: {
    postBuild = (old.postBuild or "") + ''
      cat >> config/config.nims << 'WTF'

      if existsEnv"NIX_BUILD_CORES" and not existsEnv"IN_NIX_SHELL":
        switch("parallelBuild", getEnv"NIX_BUILD_CORES")
      WTF
    '';
  });
  # [G436] Nimble 0.26.2 from that tree's dist/nimble, in place of nixpkgs' 0.20.1, for the dev shell
  # and the android shell.
  nimble = final.callPackage ./nimble.nix { nim = final.nim-2_2; };
}
