# The agentlock command, with your settings baked in.
{
  pkgs,
  agentSandbox, # the agent-sandbox.nix source
  settings ? { }, # rules for every project, keys as in src/defaults.toml
  projects ? { }, # rules for single projects: { "~/src/x" = { ... }; }
  nixLdLibraries ? [ ], # libraries for prebuilt programs (pip wheels, uv's Pythons)
  fonts ? [ ], # fonts for matplotlib and others
}:
let
  inherit (pkgs) lib;
  version = "0.3.1";
  defaults = builtins.fromTOML (builtins.readFile ../src/defaults.toml);

  nixLd = nixLdLibraries != [ ];
  nixLdEnv = pkgs.buildEnv {
    name = "agentlock-nix-ld-libraries";
    paths = map lib.getLib nixLdLibraries;
    pathsToLink = [ "/lib" ];
    ignoreCollisions = true;
  };
  fontsConf = pkgs.makeFontsConf { fontDirectories = fonts; };

  # Shared from your computer into every sandbox. Paths that do not exist
  # on your computer are left out at start.
  host = {
    storePaths =
      lib.optionals nixLd [
        "${nixLdEnv}"
        "${lib.getLib pkgs.stdenv.cc.libc}"
      ]
      ++ lib.optional (fonts != [ ]) "${fontsConf}";
    env = {
      # The sandbox's own uv cache: your real one feeds code into programs
      # that run outside the sandbox.
      UV_CACHE_DIR = "$HOME/.cache/agentlock/uv";
      UV_LINK_MODE = "copy";
    }
    // lib.optionalAttrs nixLd {
      NIX_LD = pkgs.stdenv.cc.bintools.dynamicLinker;
      NIX_LD_LIBRARY_PATH = "${nixLdEnv}/lib";
    }
    // lib.optionalAttrs (fonts != [ ]) { FONTCONFIG_FILE = "${fontsConf}"; };
    # nix-ld's loader: what prebuilt programs start with.
    roFiles = lib.optionals nixLd [
      "/lib64/ld-linux-x86-64.so.2"
      "/lib/ld-linux-aarch64.so.1"
    ];
    # uv's settings and the Pythons you installed with it (so the project's
    # .venv works inside too). Install new Pythons outside the sandbox.
    roDirs = [
      "~/.config/uv"
      "~/.local/share/uv/python"
    ];
    rwDirs = [ "~/.cache/agentlock/uv" ];
  };
  hostFile = pkgs.writeText "agentlock-host.json" (
    builtins.toJSON { inherit (host) storePaths env; }
  );
  config = pkgs.writeText "agentlock-config.json" (
    builtins.toJSON {
      inherit settings projects;
      host = { inherit (host) roDirs roFiles rwDirs; };
    }
  );

  # Reads a JSON file from the store. Nix refuses to parse store paths in
  # such a file unless their context is dropped; sandbox.nix brings it back
  # with builtins.storePath.
  fromJSON = "f: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile f))";

  # The two Nix files the agentlock command runs: one works out a project's
  # rules, one builds its sandbox.
  rules = pkgs.writeText "agentlock-rules.nix" ''
    { project, cwd, home }:
    let fromJSON = ${fromJSON}; in
    import ${./.}/rules.nix {
      lib = import ${pkgs.path}/lib;
      defaults = builtins.fromTOML (builtins.readFile ${../src/defaults.toml});
      config = fromJSON ${config};
      inherit project cwd home;
    }
  '';
  build = pkgs.writeText "agentlock-build.nix" ''
    { settingsFile }:
    let fromJSON = ${fromJSON}; in
    import ${./.}/sandbox.nix {
      pkgs = import ${pkgs.path} {
        system = "${pkgs.stdenv.hostPlatform.system}";
        config.allowUnfree = true;
      };
      agentSandbox = ${agentSandbox};
      settings = fromJSON settingsFile;
      host = fromJSON ${hostFile};
    }
  '';

  # A sandbox for the default rules, built along with agentlock: it puts
  # Claude, the default programs and the network filter into the Nix store,
  # so a project's own sandbox later only has to build a few small files.
  prebuilt = import ./sandbox.nix {
    inherit pkgs agentSandbox;
    settings = {
      packages = defaults.tools.packages ++ settings.tools.packages or [ ];
      network = {
        mode = "open";
        domains = [ ];
        hostPorts = [ ];
      };
      githubToken = false;
      roDirs = [ ];
      roFiles = [ ];
      rwDirs = [ ];
      rwFiles = [ ];
      maskedFiles = [ ];
      git = {
        allowCommit = true;
        allowPush = false;
        reject = [ ];
      };
    };
  };
in
pkgs.writeShellApplication {
  name = "agentlock";
  runtimeInputs = with pkgs; [
    coreutils
    findutils
    gnugrep
    gnused
    git
    jq
  ];
  text =
    builtins.replaceStrings [ "@rules@" "@build@" ] [ "${rules}" "${build}" ] (
      builtins.readFile ../src/agentlock.sh
    )
    + ''
      # prebuilt sandbox (keeps its packages in the store): ${prebuilt}
    '';
  derivationArgs = { inherit version; };
  meta = {
    description = "Run Claude Code in a sandbox that only sees your project";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
