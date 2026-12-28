# agentlock

Run Claude Code in a sandbox on Linux, in the terminal and in VS Code.

Claude sees only the project it is started in. The rest of your home folder
is invisible, `.env` files look empty, services on localhost are blocked and
`git push` is refused. Built on
[agent-sandbox.nix](https://github.com/archie-judd/agent-sandbox.nix) and
[bubblewrap](https://github.com/containers/bubblewrap).

agentlock limits what a confused or tricked agent can reach. It is not a
hardened security boundary: for code you do not trust, use a separate VM.

## Quickstart

Needs Nix with flakes.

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
```

## License

MIT
