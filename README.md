# agentlock

Claude Code, without access to your whole computer.

agentlock starts Claude Code in a sandbox that holds only the project you are
working on. Your other folders, your SSH keys and the secrets in `.env` files
stay out of reach, and pushing to GitHub is left to you. It works in the
terminal and in VS Code, and new projects need no setup.

![Outside the sandbox the home folder and .env are visible; inside, Claude sees only the project, .env is empty and git push is refused](demo/demo.gif)

**Why not Claude Code's own `/sandbox`?** It limits the shell commands Claude
runs. agentlock runs all of Claude Code inside the sandbox, including its
file tools, hooks and MCP servers.

**How it works:** [agent-sandbox.nix](https://github.com/archie-judd/agent-sandbox.nix)
does the sandboxing (bubblewrap and a network filter). agentlock adds the
rules for Claude Code, per-project settings and a Home Manager module.

agentlock limits what a confused or tricked agent can reach. It is not a
hardened security boundary: for code you do not trust, use a separate VM.

## Quickstart

Needs [Nix](https://nixos.org/download/) with flakes. Tested on NixOS.

**1. Try it** in any project, nothing installed:

```sh
cd ~/src/my-project
nix run github:FreaxMATE/agentlock
```

**2. Install it** with Home Manager. Add the flake input (and pass `inputs`
to Home Manager, e.g. `home-manager.extraSpecialArgs = { inherit inputs; };`):

```nix
inputs.agentlock = {
  url = "github:FreaxMATE/agentlock";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

Then in your Home Manager config:

```nix
imports = [ inputs.agentlock.homeManagerModules.default ];
programs.agentlock.enable = true;
```

Rebuild. `claude` now starts sandboxed (`claude-unsandboxed` is the plain
one). Claude Code is unfree, so `nixpkgs.config.allowUnfree = true` must be
set.

**3. Use it in VS Code.** In `settings.json` (`which agentlock` shows the
path):

```json
"claudeCode.claudeProcessWrapper": "/etc/profiles/per-user/<you>/bin/agentlock"
```

Every new Claude tab now runs sandboxed. The first start with new rules
builds a sandbox, which can take a minute.

## Configure

New projects use the defaults. Change them for every project or for one:

```nix
programs.agentlock.settings = {
  network.host_ports = [ 5432 ];          # a local database
  tools.packages = [ "cargo" "rustc" ];   # from nixpkgs
};
programs.agentlock.projects."~/src/thesis" = {
  files.read_only = [ "~/data/thesis" ];
  network.mode = "allowlist";
  network.domains = [ "pypi.org" "files.pythonhosted.org" ];
};
```

Or, without a rebuild, in `~/.config/agentlock/projects.toml`:

```toml
["~/src/thesis"]
files.read_only = ["~/data/thesis"]
```

Every setting with its default and an explanation:
[`src/defaults.toml`](src/defaults.toml). Changes apply at the next start.

```sh
agentlock status   # the rules for this project, and what was blocked
agentlock shell    # a shell in the same sandbox
```

## Development

```sh
nix flake check -L   # starts the sandbox in a NixOS VM and checks every rule
nix run .#demo       # records demo/demo.gif again
```

## License

MIT
