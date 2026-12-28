# One sandbox for one set of rules: the `sandbox` part of nix/rules.nix
# (plus the hidden files the agentlock command found) turned into
# agent-sandbox.nix's mkSandbox arguments.
{
  pkgs,
  agentSandbox,
  settings,
  host ? {
    storePaths = [ ];
    env = { };
  }, # nix-ld libraries and fonts.conf, from nix/package.nix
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

  # Loads the per-start variables (.env values, VS Code's variables), then
  # runs Claude, or bash for `agentlock shell`.
  entry = pkgs.writeShellScriptBin "agentlock-entry" ''
    eval "$AGENTLOCK_ENV"
    unset AGENTLOCK_ENV
    if [ "''${AGENTLOCK_SHELL:-}" = 1 ]; then
      unset AGENTLOCK_SHELL
      exec bash "$@"
    fi
    exec ${lib.getExe pkgs.claude-code} "$@"
  '';

  claude = [
    "anthropic.com"
    "claude.com"
    "claude.ai"
  ];
  github = lib.optional s.githubToken "github.com";
in
(import agentSandbox { inherit pkgs; }).mkSandbox {
  pkg = entry;
  binName = "agentlock-entry";
  outName = "agentlock-claude";
  # The git guard comes first, so it is the git on PATH.
  allowedPackages = [
    git.wrapper
  ]
  ++ map package s.packages
  # Strings from JSON: storePath brings back what they depend on.
  ++ map (p: { outPath = builtins.storePath p; }) host.storePaths;
  rwDirs = [ "$HOME/.claude" ] ++ s.rwDirs;
  inherit (s)
    rwFiles
    roDirs
    roFiles
    maskedFiles
    ;
  env = host.env // {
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
  # Always through agent-sandbox's proxy (HTTP and HTTPS only), so blocked
  # requests are logged and the GitHub token can be added there.
  allowedDomains =
    {
      open."*" = "*";
      allowlist = claude ++ github ++ s.network.domains;
      off = claude ++ github;
    }
    .${s.network.mode};
  allowedHostPorts = s.network.hostPorts;
  # Claude gets a placeholder; the proxy puts your token into requests to
  # GitHub, so Claude can use it but never read it.
  injectedCredentials = lib.optionalAttrs s.githubToken {
    GH_TOKEN = {
      secret = "$AGENTLOCK_GH_TOKEN";
      placeholder = "agentlock-placeholder";
      hosts = {
        "api.github.com".scheme = "bearer";
        "uploads.github.com".scheme = "bearer";
        "github.com" = {
          scheme = "basic";
          username = "x-access-token";
        };
      };
    };
  };
}
