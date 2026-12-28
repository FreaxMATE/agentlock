# Home Manager module: programs.agentlock.
{ agent-sandbox }:
{
  config,
  lib,
  pkgs,
  osConfig ? null,
  ...
}:
let
  cfg = config.programs.agentlock;
  # On NixOS (Home Manager as a NixOS module), defaults come from your system.
  nixos = path: default: if osConfig == null then default else lib.attrByPath path default osConfig;
  package = import ./package.nix {
    inherit pkgs;
    agentSandbox = agent-sandbox;
    inherit (cfg)
      settings
      projects
      nixLdLibraries
      fonts
      ;
  };
in
{
  options.programs.agentlock = {
    enable = lib.mkEnableOption "agentlock, a sandbox for Claude Code";

    replaceClaude = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Make `claude` start sandboxed. The plain one stays available as `claude-unsandboxed`.";
    };

    settings = lib.mkOption {
      type = (pkgs.formats.json { }).type;
      default = { };
      example = {
        network.host_ports = [ 5432 ];
        tools.packages = [ "cargo" ];
      };
      description = "Rules for every project. Keys and defaults: src/defaults.toml in agentlock.";
    };

    projects = lib.mkOption {
      type = lib.types.attrsOf (pkgs.formats.json { }).type;
      default = { };
      example = {
        "~/src/thesis".files.read_only = [ "~/data/thesis" ];
      };
      description = "Rules for single projects, by folder (the git work tree), on top of `settings`. Projects not listed use `settings`.";
    };

    nixLdLibraries = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = if nixos [ "programs" "nix-ld" "enable" ] false then osConfig.programs.nix-ld.libraries else [ ];
      defaultText = lib.literalExpression "osConfig.programs.nix-ld.libraries, if nix-ld is enabled";
      description = "Libraries for prebuilt programs inside the sandbox (pip wheels like numpy, uv's Pythons). Empty: no nix-ld inside.";
    };

    fonts = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = nixos [ "fonts" "packages" ] [ ];
      defaultText = lib.literalExpression "osConfig.fonts.packages";
      description = "Fonts inside the sandbox (matplotlib and others).";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      package
    ]
    ++ lib.optionals cfg.replaceClaude [
      # hiPrio: wins over a claude-code installed elsewhere.
      (lib.hiPrio (pkgs.writeShellScriptBin "claude" ''exec ${lib.getExe package} run "$@"''))
      (pkgs.writeShellScriptBin "claude-unsandboxed" ''exec ${lib.getExe pkgs.claude-code} "$@"'')
    ];
  };
}
