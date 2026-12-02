# The agentlock command, with your settings baked in.
{
  pkgs,
  agentSandbox, # the agent-sandbox.nix source
  settings ? { }, # rules for every project, keys as in src/defaults.toml
  nixLdLibraries ? [ ], # libraries for prebuilt programs (pip wheels, uv's Pythons)
  fonts ? [ ], # fonts for matplotlib and others
}:
let
  inherit (pkgs) lib;
  version = "0.2.0";
  python = pkgs.python3.withPackages (ps: [
    ps.tomlkit
    ps.python-dotenv
  ]);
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

  # Sandboxes for the default rules (with open and with filtered network),
  # built along with agentlock: they put Claude, the default programs and
  # the network filter in the Nix store, so a project's own sandbox later
  # only has to build a few small files.
  prebuilt = map prebuild [
    "open"
    "allowlist"
  ];
  prebuild =
    mode:
    import ./sandbox.nix {
      inherit pkgs agentSandbox;
      settings = {
        packages = defaults.tools.packages ++ settings.tools.packages or [ ];
        storePaths = [ ];
        env = { };
        network = {
          inherit mode;
          domains = [ ];
          hostPorts = [ ];
        };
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
pkgs.runCommand "agentlock-${version}"
  {
    meta = {
      description = "Run Claude Code in a sandbox, without thinking about it";
      mainProgram = "agentlock";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
    passthru = { inherit prebuilt; };
  }
  ''
    mkdir -p $out/bin
    {
      echo "#!${python}/bin/python3 -P"
      echo "# prebuilt sandboxes (keep their packages in the store): ${toString prebuilt}"
      cat ${../src/agentlock.py}
    } > $out/bin/agentlock
    chmod +x $out/bin/agentlock
    substituteInPlace $out/bin/agentlock \
      --replace-fail @sandboxNix@ ${./.}/sandbox.nix \
      --replace-fail @agentSandbox@ ${agentSandbox} \
      --replace-fail @nixpkgs@ ${pkgs.path} \
      --replace-fail @system@ ${pkgs.stdenv.hostPlatform.system} \
      --replace-fail @git@ ${pkgs.git}/bin/git \
      --replace-fail @defaults@ ${../src/defaults.toml} \
      --replace-fail @global@ ${pkgs.writeText "agentlock-settings.json" (builtins.toJSON settings)} \
      --replace-fail @host@ ${pkgs.writeText "agentlock-host.json" (builtins.toJSON host)}
  ''
