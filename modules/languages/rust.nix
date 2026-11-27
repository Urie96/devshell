{
  pkgs,
  config,
  lib,
  ...
}:
let
  cfg = config.languages.rust;

  multiverse = (config.lib.getInput "multiverse").multiverse.${pkgs.stdenv.hostPlatform.system};

  # rustc, cargo, rustfmt and clippy are one toolchain, so a pinned `version`
  # is resolved once (through rustc, the anchor of the toolchain) and the whole
  # set is taken from that nixpkgs revision. Mixing, say, a cargo from 1.99
  # with a rustc from 1.93 is exactly what cargo refuses to do.
  pinnedPkgs =
    if cfg.version == null then
      pkgs
    else
      let
        rev = multiverse.revOf "rustc" cfg.version;
      in
      if rev == null then
        throw "languages.rust.version: rustc ${cfg.version} is not in the multiverse index (see `mvs query versions rustc`)"
      else
        multiverse.at rev;
in
{
  options.languages.rust = {
    enable = lib.mkEnableOption "tools for Rust development";

    package = lib.mkOption {
      type = lib.types.package;
      default = pinnedPkgs.rustc;
      defaultText = lib.literalExpression "pkgs.rustc";
      description = ''
        The Rust compiler to use. The other components
        (`languages.rust.cargo`, `.rustfmt`, `.clippy`) default to the toolchain
        this compiler belongs to, i.e. they follow `languages.rust.version`.
      '';
    };

    version = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Pin the Rust toolchain to a version that nixpkgs no longer ships.
        Resolved through multiverse, so any version that ever existed in
        nixpkgs works. `null` uses the toolchain of this flake's nixpkgs.
      '';
      example = "1.93.0";
    };

    cargo = {
      enable = lib.mkEnableOption "cargo" // {
        default = true;
      };
      package = lib.mkOption {
        type = lib.types.package;
        default = pinnedPkgs.cargo;
        defaultText = lib.literalExpression "pkgs.cargo";
        description = "The cargo package to use.";
      };
    };

    rustfmt = {
      enable = lib.mkEnableOption "rustfmt" // {
        default = true;
      };
      package = lib.mkOption {
        type = lib.types.package;
        default = pinnedPkgs.rustfmt;
        defaultText = lib.literalExpression "pkgs.rustfmt";
        description = "The rustfmt package to use.";
      };
    };

    clippy = {
      enable = lib.mkEnableOption "clippy" // {
        default = true;
      };
      package = lib.mkOption {
        type = lib.types.package;
        default = pinnedPkgs.clippy;
        defaultText = lib.literalExpression "pkgs.clippy";
        description = "The clippy package to use.";
      };
    };

    lsp = {
      enable = lib.mkEnableOption "Rust Language Server" // {
        default = true;
      };
      package = lib.mkOption {
        type = lib.types.package;
        # Not from `pinnedPkgs`: rust-analyzer is versioned by date upstream and
        # is usable with any toolchain, while pinning it to some old revision
        # would only give a stale server.
        default = pkgs.rust-analyzer;
        defaultText = lib.literalExpression "pkgs.rust-analyzer";
        description = "The rust-analyzer package to use.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # `cargo` shells out to the C compiler to link, and `-sys` crates do the
    # same from their build scripts. The devshell default, `stdenvNoCC`, has no
    # compiler at all, so the shell is built on the real stdenv, which puts
    # `cc` (and its setup hooks) on PATH. `mkDefault` leaves an explicit
    # `stdenv = ...` in the consuming module authoritative.
    stdenv = lib.mkDefault pkgs.stdenv;

    packages = [
      cfg.package
    ]
    ++ lib.optional cfg.cargo.enable cfg.cargo.package
    ++ lib.optional cfg.rustfmt.enable cfg.rustfmt.package
    ++ lib.optional cfg.clippy.enable cfg.clippy.package
    ++ lib.optional cfg.lsp.enable cfg.lsp.package;

    env = lib.optionalAttrs (cfg.lsp.enable && cfg.version == null) {
      # rust-analyzer needs the sources of the standard library for "go to
      # definition" into std; a compiler from the store has no src next to it.
      # Only meaningful for the un-pinned toolchain, since this is the src tree
      # matching *our* nixpkgs. Override `env.RUST_SRC_PATH` when pinning.
      RUST_SRC_PATH = "${pkgs.rustPlatform.rustLibSrc}";
    };
  };
}
