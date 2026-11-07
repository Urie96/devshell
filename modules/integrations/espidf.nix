{
  pkgs,
  config,
  lib,
  ...
}:
let
  cfg = config.espidf;

  # nixpkgs-esp-dev is pinned in nix/sources.json to the head of PR #135
  # ("Update to v6.1 with updated and working QEMU", commit 48858f2f, based on
  # master), because that is the only place ESP-IDF 6.x exists: upstream master
  # still defaults to v5.5.2 in pkgs/esp-idf/default.nix, and the earlier
  # 6.0/6.0.1 attempts (#122, #125) were folded into #135. Its
  # `"branch": "master"` in sources.json is metadata only: `niv update
  # nixpkgs-esp-dev` follows master and silently downgrades ESP-IDF to 5.5.2.
  esp-dev-src = config.lib.getInput {
    name = "nixpkgs-esp-dev";
    flake = false;
  };

  # PR #135 does not build as-is. ESP-IDF 6.1 ships prebuilt gdb tarballs that
  # contain one wrapper per Python ABI, among them `riscv32-esp-elf-gdb-3.14`.
  # `tools.nix` lists 3.10/3.9/3.8/... in `autoPatchelfIgnoreMissingDeps` but
  # not 3.14, and 26.05 has no python3.14, so auto-patchelf aborts with
  # "libpython3.14.so.1.0 -> not found". Only that convenience wrapper is
  # affected -- the plain `riscv32-esp-elf-gdb` links libpython3.13 -- so it
  # gets the same treatment as its siblings. The `grep` guard makes this a
  # no-op once the fix lands upstream.
  esp-dev = pkgs.runCommand "nixpkgs-esp-dev-v6.1" { } ''
    cp -r ${esp-dev-src.outPath} $out
    chmod -R u+w $out
    tools=$out/pkgs/esp-idf/tools.nix
    if ! grep -q libpython3.14 "$tools"; then
      substituteInPlace "$tools" \
        --replace-fail '"libpython3.13.so.1.0"' '"libpython3.14.so.1.0" "libpython3.13.so.1.0"'
    fi
  '';

  # flake-compat reads ${esp-dev.outPath}/flake.nix and locks the inputs by the
  # hashes in its own flake.lock, i.e. it does *not* share this flake's inputs
  # the way `config.lib.mkFlake` does. That is exactly what is needed here,
  # because nixpkgs-esp-dev builds its own pkgs instance against nixos-26.05,
  # while this flake is on nixpkgs-unstable, and sharing would break it:
  #
  #  * Its flake.nix builds its own pkgs instance with a `config` spelled out in
  #    full, including
  #
  #      config.permittedInsecurePackages = [
  #        "python3.13-ecdsa-0.19.1"
  #        "python3.13-ecdsa-0.19.2"
  #      ];
  #
  #    so nothing from this flake reaches it. Against our nixpkgs esptool's
  #    `ecdsa` is `python3.14-ecdsa-0.19.2`, which is not on that list, and
  #    evaluation aborts with "Refusing to evaluate package ... marked as
  #    insecure" — even though this flake's own config permits it.
  #  * The ESP-IDF tools are prebuilt Espressif binaries that link against the
  #    interpreter of their own toolchain (`libpython3.13.so.1.0` in 26.05).
  #    They are patched, not built, so they cannot be moved onto our python.
  #
  # The cost is a second nixpkgs in the closure, but only the ESP tools come
  # from it; the rest of the shell stays on this flake's nixpkgs.
  flake-compat = config.lib.getInput {
    name = "flake-compat";
    flake = false;
  };

  esp-dev-outputs =
    (import "${flake-compat.outPath}/default.nix" {
      src = esp-dev.outPath;
      inherit (pkgs.stdenv.hostPlatform) system;
    }).outputs;

  mk-qoi-conv =
    pythonPackage:
    pythonPackage.buildPythonPackage rec {
      pname = "qoi-conv";
      version = "1.0.2";

      src = pkgs.fetchPypi {
        inherit pname version;
        sha256 = "sha256-Fc97/jZOlHJOSkw8kD+i1pEMYAqNAAS08HZKdrRMKcE=";
      };
      pyproject = true;
      build-system = [ pythonPackage.setuptools ];
      dependencies = with pythonPackage; [
        numpy
        pillow
      ];
    };

  # `esp-idf-full` carries both toolchain architectures (xtensa: esp32, esp32s2,
  # esp32s3; riscv: esp32c2/c3/c5/c6/c61/h2/h21/p4), the ULP assembler, openocd,
  # the Python environment with esptool, and esp-clang. The `esp-idf-xtensa` /
  # `esp-idf-riscv` variants only trim `toolsToInclude`; one shell that can
  # target every chip is worth the larger closure here, so they are not offered.
  idf-unwrapped = esp-dev-outputs.packages.${pkgs.stdenv.hostPlatform.system}.esp-idf-full;

  idf = idf-unwrapped.override {
    extraPythonPackages =
      p: with p; [
        patch
        pillow
        (mk-qoi-conv p)
      ];
    # ESP-IDF 6.1 ships clangd as a tool of its own instead of bundling it into
    # `esp-clang`, but upstream's `toolsToInclude` still lists only the
    # compiler. Starting from the tools the package resolved for itself keeps
    # this in sync with upstream instead of duplicating the list here.
    toolsToInclude = builtins.attrNames idf-unwrapped.tools ++ [ "esp-clangd" ];
  };

  # Espressif's clang: the compiler the clangd below borrows its builtin headers
  # from, and the only LLVM that knows the xtensa/riscv targets. A nixpkgs
  # `clang`/`clangd` would not understand the ESP-IDF compile flags.
  esp-clang = idf.tools.esp-clang;

  # The `esp-clangd` tarball contains the `clangd` binary and nothing else:
  # clang resolves its builtin headers (`stddef.h`, `stdint.h`, ...) relative to
  # its own binary, i.e. in `$out/esp-clangd/lib/clang/<version>/include`, which
  # would not exist, and every `#include <stdint.h>` ends up as "file not
  # found". The per-chip newlib/libc headers are not affected: clangd finds
  # those next to the gcc driver it is allowed to query. Linking `esp-clang`'s
  # `lib/clang` in is all that is needed.
  esp-clangd = idf.tools.esp-clangd.overrideAttrs (old: {
    postFixup = (old.postFixup or "") + ''
      mkdir -p $out/esp-clangd/lib
      ln -s ${esp-clang}/lib/clang $out/esp-clangd/lib/clang
    '';
  });

  # The gcc drivers clangd is allowed to query. ESP-IDF ships newlib and
  # libstdc++ inside the toolchains, so their include paths cannot be guessed --
  # they have to be asked for. The two toolchain directories are stable for
  # `esp-idf-full`; only the compilers' basenames differ per chip
  # (xtensa-esp32-elf-gcc, xtensa-esp32s3-elf-gcc, riscv32-esp-elf-gcc, ...).
  xtensaToolchain = idf.tools.xtensa-esp-elf;
  riscvToolchain = idf.tools.riscv32-esp-elf;

  # ESP-IDF's own answer to code intelligence is clangd plus the
  # `compile_commands.json` that CMake writes into the build directory
  # (`project.cmake` sets CMAKE_EXPORT_COMPILE_COMMANDS ON, so `idf.py build`
  # and `idf.py reconfigure` both produce it). clangd finds that file on its own
  # (it also looks into a `build` subdirectory), but it does not ask the gcc
  # driver named in the compile command for the system includes unless the
  # driver matches `--query-driver`. Without that, every `#include <stdint.h>`
  # that should come from newlib is "file not found" -- which is exactly what
  # this wrapper fixes.
  #
  # Editors should see a plain `clangd`: the wrapper is installed under that
  # name (shadowing any other clangd in the shell), so it works without any
  # editor configuration. Arguments given by the editor are forwarded; a
  # `--query-driver` of its own is kept and ours is added on top.
  clangd = pkgs.writeShellScriptBin "clangd" ''
    exec ${esp-clangd}/bin/clangd \
      --query-driver='${xtensaToolchain}/bin/*-gcc,${xtensaToolchain}/bin/*-g++,${riscvToolchain}/bin/*-gcc,${riscvToolchain}/bin/*-g++' \
      "$@"
  '';
in
{
  options.espidf = {
    enable = lib.mkEnableOption "tools for ESP-IDF (Espressif IoT Development Framework) development";

    lsp.enable =
      lib.mkEnableOption "`clangd` (Espressif's clangd, wired to this shell's ESP-IDF toolchains)"
      // {
        default = true;
      };
  };

  config = lib.mkIf cfg.enable {
    # Order matters: `mkShell` appends each package's `bin` to $PATH in list
    # order, so the *first* package wins a name collision. `idf` puts the
    # tools' `bin` directories on $PATH, and `esp-clangd`'s contains a bare
    # `clangd` (no `--query-driver`). Listed after `idf`, our wrapper would be
    # shadowed by it: the editor then starts the bare binary, clangd cannot ask
    # `xtensa-esp32-elf-gcc` for the newlib include paths, and every
    # `#include <string.h>` in an ESP-IDF project is "file not found". Hence
    # the wrapper goes first.

    packages = lib.optional cfg.lsp.enable clangd ++ [ idf ];
  };
}
