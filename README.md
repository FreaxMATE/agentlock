# agentlock

Run Claude Code in a sandbox on Linux, without thinking about it.

> [!WARNING]
> **This is a seatbelt, not a vault.** agentlock keeps Claude away from what
> it does not need: your other projects, SSH keys, `.env` secrets, local
> services. It stops accidents and limits what a confused or tricked agent
> can do. It is **not** a hardened security boundary and does not try to be.
> For code you really do not trust, use a separate VM or machine. Read
> [Limits](#limits) once.

## What Claude can and cannot do

| | Default | Change it with |
|---|---|---|
| This project folder | read and write | |
| Rest of your computer | invisible | `agentlock allow ro\|rw <path>` |
| `.env` files anywhere in the project | look empty | `files.hide`, `files.show` |
| Values from the project's `.env` | given as environment variables | `secrets.inject` |
| Internet | open | `agentlock network allowlist\|off` |
| Services on localhost | blocked | `agentlock allow port 5432` |
| Programs | git, gh, curl, jq, rg, fd, node, python3, uv, make, ... | `agentlock allow pkg cargo` |
| Prebuilt programs (pip wheels, uv's Pythons), fonts | work, through your nix-ld and fonts | see [Python](#python-and-data-work) |
| Your Claude login, history, memory (`~/.claude`) | shared | |
| Your Claude settings, hooks, plugins, skills, CLAUDE.md | read only | |
| The project's `.vscode/` | read only | |
| `git commit` | allowed | `git.allow_commit` |
| Commit messages with AI attribution or em dashes | rejected | `git.reject_in_commit_message` |
| `git push` | blocked | `git.allow_push` |
| Your GitHub login | not given | `secrets.github_token` |

Anything Claude changes outside the project (for example in its home
folder) is thrown away when it exits.

## Setup

For NixOS with flakes and Home Manager. Other distributions with Nix and
Home Manager should work too, but are untested.

1. Add agentlock to your flake inputs (and pass `inputs` to Home Manager,
   e.g. with `home-manager.extraSpecialArgs = { inherit inputs; };`):

   ```nix
   inputs.agentlock = {
     url = "github:FreaxMATE/agentlock";
     inputs.nixpkgs.follows = "nixpkgs";
   };
   ```

2. Enable it in your Home Manager config:

   ```nix
   imports = [ inputs.agentlock.homeManagerModules.default ];
   programs.agentlock.enable = true;
   ```

3. Rebuild (`sudo nixos-rebuild switch --flake .`). Claude Code is unfree,
   so `nixpkgs.config.allowUnfree = true` must be set.

`claude` in a terminal now starts sandboxed. `claude-unsandboxed` is the
plain one, if you ever need it.

### VS Code

1. Install the Claude Code extension.
2. After the rebuild, add this to your VS Code `settings.json`
   (`which agentlock` shows your path):

   ```json
   "claudeCode.claudeProcessWrapper": "/etc/profiles/per-user/<you>/bin/agentlock"
   ```

3. Open a new Claude tab. Every Claude tab now runs in the sandbox.

The first start in a project with new rules prepares a sandbox, which can
take a minute; a desktop notification says so. If a tab does not start, run
`agentlock` in the VS Code terminal in that folder to see why.

## Use

```
agentlock status                         # the rules here, and what was blocked
agentlock allow domain pypi.org          # a website (when network is allowlist)
agentlock allow port 5432                # a service on this computer
agentlock allow pkg postgresql           # a program from nixpkgs
agentlock allow ro ~/src/other-project   # read a folder
agentlock allow rw ~/notes/project-x     # read and change a folder
agentlock remove ro ~/src/other-project  # take it back
agentlock network allowlist              # only Claude + allowed domains
agentlock shell                          # look around inside the sandbox
```

These commands change the rules of the current project only. They are
stored in `~/.config/agentlock/projects.toml`, outside your repositories,
so a cloned repository can never give Claude more access. Rules for every
project go into your Home Manager config:

```nix
programs.agentlock.settings = {
  network.host_ports = [ 5432 ];
  tools.packages = [ "cargo" "rustc" ];
};
```

All settings and their defaults: [`src/defaults.toml`](src/defaults.toml).
Changes apply the next time Claude starts (VS Code: open a new Claude tab).

## Python and data work

On NixOS with `programs.nix-ld.enable = true`, prebuilt programs work inside
the sandbox: numpy or polars wheels, uv's Pythons, downloaded binaries.
They get the libraries of `programs.nix-ld.libraries` and the fonts of
`fonts.packages`. On other systems, set `programs.agentlock.nixLdLibraries`
and `programs.agentlock.fonts`.

uv's settings (`~/.config/uv`) and the Pythons you installed with uv are
read only inside, so a `.venv` works both inside and outside. Install new
Pythons outside the sandbox (`uv python install 3.13`). The sandbox has its
own uv cache in `~/.cache/agentlock/uv`.

## How it works

* agentlock is a small Python program in front of
  [agent-sandbox.nix](https://github.com/archie-judd/agent-sandbox.nix),
  which runs Claude in a [bubblewrap](https://github.com/containers/bubblewrap)
  sandbox with a private home, a private `/tmp` and network filtering.
* At every start agentlock works out the project's rules (defaults, then
  your Nix settings, then `projects.toml`), finds the `.env` files to hide,
  and turns everything into agent-sandbox arguments.
* Each set of rules is built once with Nix and cached in
  `~/.cache/agentlock/sandboxes`, so later starts are instant.
* Values that change at every start (`.env` values, your git name, VS Code's
  variables) never go into the Nix store. They are passed in one environment
  variable and loaded inside.
* Inside, `git` is a wrapper that blocks push and checks commit messages in
  a hook that also runs with `--no-verify`.

The code: [`src/agentlock.py`](src/agentlock.py) (the command),
[`nix/sandbox.nix`](nix/sandbox.nix) (rules to sandbox),
[`nix/git.nix`](nix/git.nix) (git guard),
[`nix/package.nix`](nix/package.nix) and [`nix/module.nix`](nix/module.nix)
(packaging), [`tests/vm.nix`](tests/vm.nix) (tests).

## Limits

* **Claude can read everything it is given:** `.env` values, its login
  token, the transcripts and memory of your other projects in
  `~/.claude/projects` (and it can write there too). With the network open,
  a tricked Claude (for example by instructions hidden in a web page) could
  send those somewhere. `agentlock network allowlist` makes that much
  harder, but still allows Anthropic's API, which works with anyone's API
  key. For sensitive projects also use `secrets.inject = [...]`.
* **Code Claude writes runs with your rights when you run it:** `Makefile`,
  `package.json` scripts, `flake.nix`, `.envrc`, `*.code-workspace` files,
  packages it installs into `.venv` or `node_modules`, Claude hooks in
  `.claude/settings.json`, MCP servers in `.mcp.json`. Review diffs before
  running them, and be careful with `claude-unsandboxed` in a project
  Claude has worked on.
* **Only files named in `files.hide` are hidden.** Secrets in other files
  (`credentials.json`, `.npmrc`) are visible, and so is a hidden file that
  git tracks, through the history (`agentlock status` points these out).
  Files are hidden as they are at start: a new `.env` stays visible until
  Claude restarts. Folders like `node_modules` and `.venv` are not searched.
* **Claude can change its own permissions for the project** in
  `.claude/settings.local.json`, so later sessions there ask you less. The
  sandbox is the boundary, not Claude's permission prompts.
* **The git rules stop accidents, not attacks.** The real git binary called
  by its full path, or plumbing like `git commit-tree`, skips the commit
  message check. Pushing stays blocked either way.
* **The sandbox's uv cache is shared by all projects,** so one project's
  session could leave a tampered package there for another's (inside its
  sandbox). Your own uv cache is never touched.
* **It is only as strong as bubblewrap and your kernel.** It does not hide
  your hostname, username or hardware.

## Upgrading from 0.1

`.agentlock.toml` files in projects are no longer read: add those rules again
with `agentlock allow ...`. Rules from `~/.config/agentlock/config.toml` go
into `programs.agentlock.settings`.

## Development

```
nix build            # the agentlock command, in ./result
nix flake check -L   # starts the sandbox in a NixOS VM and checks every rule
```

## License

MIT, see [LICENSE](LICENSE).
