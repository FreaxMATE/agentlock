# One sandbox for one set of rules: agentlock's settings turned into
# agent-sandbox.nix's mkSandbox arguments. The agentlock command writes the
# settings (see sandbox_settings in agentlock.py) and builds this file.
{
  pkgs,
  agentSandbox,
  settingsFile ? null,
  settings ? builtins.fromJSON (builtins.readFile settingsFile),
}:
let
  inherit (pkgs) lib;
  s = settings;
  git = import ./git.nix {
    inherit pkgs;
    rules = s.git;
  };

  package =
    name:
    lib.attrByPath (lib.splitString "." name) (throw
      "agentlock: nixpkgs has no package '${name}' (see https://search.nixos.org/packages)"
    ) pkgs;

  # Prepared by nix/package.nix: nix-ld libraries and fonts.conf.
  storePath = p: { outPath = builtins.storePath p; };

  # Loads the per-start variables (.env values, git identity, VS Code's
  # variables), then runs Claude, or bash for `agentlock shell`.
  entry = pkgs.writeShellScriptBin "agentlock-entry" ''
    eval "$AGENTLOCK_ENV"
    unset AGENTLOCK_ENV
    if [ "''${AGENTLOCK_SHELL:-}" = 1 ]; then
      unset AGENTLOCK_SHELL
      exec bash "$@"
    fi
    exec ${lib.getExe pkgs.claude-code} "$@"
  '';

  claudeDomains = [
    "anthropic.com"
    "claude.com"
    "claude.ai"
  ];
in
(import agentSandbox { inherit pkgs; }).mkSandbox {
  pkg = entry;
  binName = "agentlock-entry";
  outName = "agentlock-claude";
  # The git guard comes first, so it is the git on PATH.
  allowedPackages = [ git.wrapper ] ++ map package s.packages ++ map storePath s.storePaths;
  rwDirs = [ "$HOME/.claude" ] ++ s.rwDirs;
  inherit (s)
    rwFiles
    roDirs
    roFiles
    maskedFiles
    ;
  env = s.env // {
    CLAUDE_CONFIG_DIR = "$HOME/.claude";
    # Also for the real git binary, which then cannot push either.
    GIT_CONFIG_GLOBAL = "${git.config}";
    # Your git name and email (empty when you have none).
    GIT_AUTHOR_NAME = "$AGENTLOCK_GIT_NAME";
    GIT_COMMITTER_NAME = "$AGENTLOCK_GIT_NAME";
    GIT_AUTHOR_EMAIL = "$AGENTLOCK_GIT_EMAIL";
    GIT_COMMITTER_EMAIL = "$AGENTLOCK_GIT_EMAIL";
    AGENTLOCK_ENV = "$AGENTLOCK_ENV";
    LANG = "C.UTF-8";
  };
  allowedDomains =
    {
      open = null;
      allowlist = claudeDomains ++ s.network.domains;
      off = claudeDomains;
    }
    .${s.network.mode};
  allowedHostPorts = s.network.hostPorts;
}
