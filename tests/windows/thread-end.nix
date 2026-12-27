# thread_end.cpp for x86_64 Windows, with the compiler and the thread runtime of the Windows programs that are given out
# (logos-qt-host's nixpkgs: GCC 16 with mcfgthread). Built on Linux and run on Windows: .github/workflows/windows-threads.yml.
# Not an output of the flake: whoever takes this repository as an input does not get a second nixpkgs with it. So the revision is
# written here once more, and moves by hand when the programs' compiler moves. Basecamp's tests on Windows have the row of the
# `std::thread` too, built with the compiler of its own package.
{
  nixpkgs ? builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/e4f0a1cdc464d85ad96c5597276d11acb0248ad0.tar.gz";
    sha256 = "sha256-C5ucR3WXPDea0kRuuPzntLpKWFb+kQ2QrEOPrppY8ZM=";
  },
}:
let
  windows = import nixpkgs {
    localSystem = "x86_64-linux";
    crossSystem = {
      config = "x86_64-w64-mingw32";
      libc = "ucrt";
    };
  };
in
windows.stdenv.mkDerivation {
  name = "thread-end-windows";
  dontUnpack = true;
  buildPhase = ''
    runHook preBuild
    $CC -O2 -Wall -Wextra -Werror -c ${../../logos_sdk_common/base/thread_exit.c} -o thread_exit.o
    $CXX -std=c++20 -O2 -Wall -Wextra -Werror ${./thread_end.cpp} thread_exit.o -o thread_end.exe
    $CXX -std=c++20 -O2 -Wall -Wextra -Werror -shared ${./thread_end_library.cpp} thread_exit.o -o thread_end_user.dll
    cp thread_end_user.dll thread_end_other.dll
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp thread_end.exe thread_end_user.dll thread_end_other.dll $out/
    cp -L ${windows.windows.mcfgthreads}/bin/libmcfgthread-2.dll $out/
    find ${windows.stdenv.cc.cc} ${windows.stdenv.cc.cc.lib} \( -name 'libgcc_s*.dll' -o -name 'libstdc++-6.dll' \) -exec cp -Ln {} $out/ \;
    runHook postInstall
  '';
}
