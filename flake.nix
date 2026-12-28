{
  description = "agentlock: run Claude Code in a sandbox that only sees your project";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    agent-sandbox = {
      url = "github:archie-judd/agent-sandbox.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      agent-sandbox,
      ...
    }:
    let
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
          system:
          f (
            import nixpkgs {
              inherit system;
              config.allowUnfree = true; # claude-code
            }
          )
        );
    in
    {
      packages = forAllSystems (pkgs: {
        default = import ./nix/package.nix {
          inherit pkgs;
          agentSandbox = agent-sandbox;
        };
      });

      # Records demo/demo.gif: nix run .#demo
      apps = forAllSystems (pkgs: {
        demo = {
          type = "app";
          program = pkgs.lib.getExe (
            import ./demo {
              inherit pkgs;
              agentlock = import ./nix/package.nix {
                inherit pkgs;
                agentSandbox = agent-sandbox;
              };
            }
          );
          meta.description = "Record the agentlock demo GIF";
        };
      });

      homeManagerModules.default = import ./nix/module.nix { inherit agent-sandbox; };

      checks.x86_64-linux.vm = import ./tests/vm.nix {
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          config.allowUnfree = true;
        };
        agentSandbox = agent-sandbox;
      };
    };
}
