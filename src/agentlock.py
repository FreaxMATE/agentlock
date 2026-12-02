"""agentlock: run Claude Code in a sandbox.

Every start works out the rules for the project (defaults, your Nix
settings, the project's entry in projects.toml), builds an agent-sandbox.nix
sandbox for exactly those rules (once, then cached) and runs Claude in it.
"""

import fnmatch
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path
from typing import NoReturn

import tomlkit
from dotenv import dotenv_values

# Filled in by nix/package.nix.
SANDBOX_NIX = "@sandboxNix@"
AGENT_SANDBOX = "@agentSandbox@"
NIXPKGS = "@nixpkgs@"
SYSTEM = "@system@"
GIT = "@git@"
DEFAULTS = tomllib.loads(Path("@defaults@").read_text())
GLOBAL = json.loads(Path("@global@").read_text())  # programs.agentlock.settings
HOST = json.loads(Path("@host@").read_text())  # nix-ld, fonts and uv setup

HOME = Path.home()
CLAUDE = HOME / ".claude"
PROJECTS_FILE = Path(os.environ.get("XDG_CONFIG_HOME", HOME / ".config")) / "agentlock" / "projects.toml"
CACHE = Path(os.environ.get("XDG_CACHE_HOME", HOME / ".cache")) / "agentlock" / "sandboxes"
SESSIONS = Path(os.environ.get("XDG_STATE_HOME", HOME / ".local" / "state")) / "agent-sandbox"

# Lists that add up across defaults, Nix settings and projects.toml.
ADDITIVE = {"network.domains", "network.host_ports", "tools.packages",
            "files.read_only", "files.read_write", "files.hide"}
# Folders not searched for files to hide.
SKIP_DIRS = {".git", "node_modules", ".venv", "venv", "__pycache__", ".direnv",
             ".mypy_cache", ".pytest_cache", ".ruff_cache"}
# Environment variables handed from your terminal or VS Code to Claude.
PASS = re.compile(r"(CLAUDE_|ANTHROPIC_|MCP_|OTEL_|DISABLE_|MAX_THINKING)|"
                  r"(TERM|COLORTERM|TZ|NO_COLOR|FORCE_COLOR|EDITOR|VISUAL)$")
# Never taken from .env files or passed through: the sandbox sets these itself.
RESERVED = re.compile(r"PATH|HOME|USER|LOGNAME|SHELL|TMPDIR|PWD|LANG|BASH_ENV|ENV|PKG_CONFIG_PATH"
                      r"|SSL_CERT_FILE|NODE_EXTRA_CA_CERTS|REQUESTS_CA_BUNDLE|NODE_TLS_REJECT_UNAUTHORIZED"
                      r"|CLAUDE_CONFIG_DIR|CLAUDE_CODE_SSE_PORT|(AGENTLOCK|GIT|LD|LC|BASH_FUNC)_\w*|\w*_(PROXY|proxy)")
# Parts of ~/.claude Claude may read but not change: changing them would let
# it run code outside the sandbox (hooks) or steer your other sessions.
LOCKED_FILES = ["settings.json", "settings.local.json", "CLAUDE.md", "keybindings.json"]
LOCKED_DIRS = ["hooks", "plugins", "skills", "agents", "commands", "output-styles", "rules"]

HELP = """agentlock: runs Claude Code in a sandbox.

  agentlock [claude options]     start Claude here, sandboxed
  agentlock shell [-c command]   open a shell in the same sandbox, to look around
  agentlock status               show the rules for this project and what was blocked

  agentlock allow domain|port|pkg|ro|rw <value>...   give this project more access
  agentlock remove domain|port|pkg|ro|rw <value>...  take it back
  agentlock network open|allowlist|off               set this project's internet access

Rules for every project: programs.agentlock.settings in Home Manager.
Rules for one project: ~/.config/agentlock/projects.toml (allow/remove/network edit it).
Changes apply the next time Claude starts (VS Code: open a new Claude tab)."""


def say(msg: str) -> None:
    # stderr only: VS Code talks to Claude over stdout.
    print(f"agentlock: {msg}", file=sys.stderr)


def die(msg: str) -> NoReturn:
    say(msg)
    sys.exit(1)


def notify(msg: str) -> None:
    """Say it, and also show it on the desktop when no terminal shows it (VS Code)."""
    say(msg)
    if not sys.stderr.isatty() and shutil.which("notify-send"):
        subprocess.run(["notify-send", "-a", "agentlock", "agentlock", msg], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def output(*cmd: str) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    except OSError:
        return ""
    return r.stdout.strip() if r.returncode == 0 else ""


def expand(p: str, base: Path) -> Path:
    path = Path(os.path.expanduser(p))
    return path if path.is_absolute() else base / path


def tilde(p: Path) -> str:
    return f"~/{p.relative_to(HOME)}" if p.is_relative_to(HOME) else str(p)


# ---------------------------------------------------------------- rules


def project_dir(cwd: Path) -> Path:
    """The git work tree around cwd, or cwd itself."""
    top = output(GIT, "-C", str(cwd), "rev-parse", "--show-toplevel")
    root = Path(top).resolve() if top else cwd
    return root if not HOME.is_relative_to(root) else cwd


def load_projects() -> dict:
    try:
        return tomllib.loads(PROJECTS_FILE.read_text()) if PROJECTS_FILE.exists() else {}
    except tomllib.TOMLDecodeError as e:
        die(f"{PROJECTS_FILE}: {e}")


def merge(base: dict, over: dict, at: str = "") -> dict:
    out = dict(base)
    for k, v in over.items():
        key = at + k
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = merge(out[k], v, key + ".")
        elif key in ADDITIVE and isinstance(v, list):
            out[k] = list(dict.fromkeys([*out.get(k, []), *v]))
        else:
            out[k] = v
    return out


def valid(name: str, v, default) -> bool:
    if name == "network.mode":
        return v in ("open", "allowlist", "off")
    if name == "secrets.inject":
        return v == "all" or isinstance(v, list) and all(type(x) is str for x in v)
    if isinstance(default, list):
        item = int if name == "network.host_ports" else str
        return isinstance(v, list) and all(type(x) is item for x in v)
    return type(v) is type(default)


def check(s: dict, defaults: dict = DEFAULTS, at: str = "") -> None:
    """Every setting must exist and have the type of its default."""
    for k, v in s.items():
        name, default = at + k, defaults.get(k)
        if isinstance(default, dict) and isinstance(v, dict):
            check(v, default, name + ".")
        elif default is None or isinstance(default, dict):
            die(f"unknown setting '{name}' (all settings: see defaults.toml in agentlock)")
        elif not valid(name, v, default):
            die(f"'{name}' has a wrong value: {v!r} (default: {default!r})")


def rules(project: Path) -> dict:
    s = merge(merge(DEFAULTS, GLOBAL), load_projects().get(str(project), {}))
    check(s)
    return s


# ---------------------------------------------------------------- sandbox


def user_paths(s: dict, project: Path, kind: str) -> list[Path]:
    # Folders whose contents decide Claude's rules: writing there would widen them.
    managed = [CLAUDE, PROJECTS_FILE.parent, CACHE.parent]
    out = []
    for entry in s["files"][kind]:
        p = expand(entry, project).resolve()
        problem = ("it does not exist" if not p.exists()
                   else "that is your home folder or above it" if HOME.is_relative_to(p)
                   else "it overlaps the project" if p.is_relative_to(project) or project.is_relative_to(p)
                   else "agentlock manages files in there" if kind == "read_write"
                   and any(p.is_relative_to(m) or m.is_relative_to(p) for m in managed)
                   else "")
        if problem:
            say(f"skipping files.{kind} '{entry}': {problem}.")
        else:
            out.append(p)
    return out


def hidden_files(roots: list[Path], s: dict) -> list[Path]:
    """Files under the visible folders matching files.hide and not files.show."""
    hide = [p.lower() for p in s["files"]["hide"]]
    show = [p.lower() for p in s["files"]["show"]]
    found = set()
    for top in roots:
        for root, dirs, files in os.walk(top):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for name in files:
                low = name.lower()
                if any(fnmatch.fnmatch(low, p) for p in hide) and not any(fnmatch.fnmatch(low, p) for p in show):
                    # A link: hide what it points to. Outside these folders it is invisible anyway.
                    p = Path(root, name).resolve()
                    if p.is_file() and any(p.is_relative_to(r) for r in roots):
                        found.add(p)
    return sorted(found)


def claude_locked(create: bool) -> tuple[list[Path], list[Path]]:
    """Parts of ~/.claude to lock (creating the usual ones so they can be),
    and the ones that cannot be locked because they are symlinks."""
    if create:
        CLAUDE.mkdir(mode=0o700, exist_ok=True)
        for d in LOCKED_DIRS:
            if not (CLAUDE / d).is_symlink():
                (CLAUDE / d).mkdir(exist_ok=True)
        for name, content in (("settings.json", "{}\n"), ("CLAUDE.md", "")):
            if not (CLAUDE / name).exists() and not (CLAUDE / name).is_symlink():
                (CLAUDE / name).write_text(content)
        # Inside, CLAUDE_CONFIG_DIR=~/.claude, so Claude keeps its app state
        # in ~/.claude/.claude.json. Start it from yours once.
        inner, outer = CLAUDE / ".claude.json", HOME / ".claude.json"
        if not inner.exists() and outer.is_file():
            shutil.copy2(outer, inner)
            inner.chmod(0o600)
    paths = [CLAUDE / n for n in LOCKED_FILES + LOCKED_DIRS]
    # Scripts your settings run (status line, hooks) may live in ~/.claude too.
    try:
        text = (CLAUDE / "settings.json").read_text()
        for m in re.finditer(r"(~|\$HOME|\$\{HOME\}|" + re.escape(str(HOME)) + r")/(\.claude/[^\s\"'`;|&)]+)", text):
            paths.append(HOME / m.group(2))
    except OSError:
        pass
    locked, unlockable = [], []
    for p in dict.fromkeys(paths):
        if p.is_symlink():
            unlockable.append(p)
        elif p.exists() and p.resolve().is_relative_to(CLAUDE):
            locked.append(p)
    return locked, unlockable


def sandbox_settings(project: Path, cwd: Path, s: dict, create: bool = True) -> dict:
    """The arguments for nix/sandbox.nix: everything a sandbox is built from."""
    ro = user_paths(s, project, "read_only")
    rw = user_paths(s, project, "read_write")
    hidden = hidden_files([project] + [p for p in ro + rw if p.is_dir()], s)
    # nix-ld, fonts and uv from your computer, where they exist.
    ro += [p for p in (expand(x, project) for x in HOST["roDirs"] + HOST["roFiles"]) if p.exists()]
    for d in HOST["rwDirs"]:
        p = expand(d, project)
        if create:
            p.mkdir(parents=True, exist_ok=True)
        if p.is_dir():
            rw.append(p)
    # VS Code runs tasks and settings from .vscode outside the sandbox: lock
    # it in the project and in the folder VS Code may have opened inside it.
    for vscode in dict.fromkeys([project / ".vscode", cwd / ".vscode"]):
        if create and not vscode.is_symlink():
            vscode.mkdir(exist_ok=True)
        if vscode.is_dir() and not vscode.is_symlink():
            ro.append(vscode)
    ro += claude_locked(create)[0]
    n, g = s["network"], s["git"]
    out = {
        "packages": sorted(set(s["tools"]["packages"])),
        "storePaths": HOST["storePaths"],
        "env": HOST["env"],
        "network": {"mode": n["mode"], "domains": sorted(set(n["domains"])),
                    "hostPorts": sorted(set(n["host_ports"]))},
        "roDirs": [str(p) for p in ro if p.is_dir()],
        "roFiles": [str(p) for p in ro if not p.is_dir()],
        "rwDirs": [str(p) for p in rw if p.is_dir()],
        "rwFiles": [str(p) for p in rw if not p.is_dir()],
        "maskedFiles": [str(p) for p in hidden],
        "git": {"allowCommit": g["allow_commit"], "allowPush": g["allow_push"],
                "reject": g["reject_in_commit_message"]},
    }
    # agent-sandbox expands $VAR in paths: `.env.$HOME` would hide the wrong file.
    for key in ("roDirs", "roFiles", "rwDirs", "rwFiles", "maskedFiles"):
        for p in out[key]:
            if "$" in p:
                die(f"cannot start: the path {p!r} contains '$', which the sandbox would read "
                    "as a variable. Rename it.")
    return out


def build(settings: dict) -> Path:
    """The sandbox launcher for these settings, built with Nix if new."""
    blob = json.dumps(settings, sort_keys=True)
    key = hashlib.sha256("\n".join([SANDBOX_NIX, AGENT_SANDBOX, NIXPKGS, blob]).encode()).hexdigest()[:20]
    out = CACHE / key
    launcher = out / "bin" / "agentlock-claude"
    if launcher.exists():
        os.utime(out, follow_symlinks=False)  # recently used: keep it
        return launcher
    CACHE.mkdir(parents=True, exist_ok=True)
    settings_file = CACHE / f"{key}.json"
    settings_file.write_text(blob)
    notify("new rules for this project, preparing the sandbox (may take a minute) ...")
    expr = (f'{{ settingsFile }}: import {SANDBOX_NIX} {{ pkgs = import {NIXPKGS} {{ system = "{SYSTEM}"; '
            f"config.allowUnfree = true; }}; agentSandbox = {AGENT_SANDBOX}; inherit settingsFile; }}")
    nix_build = shutil.which("nix-build") or "/run/current-system/sw/bin/nix-build"
    r = subprocess.run([nix_build, "--quiet", "-o", str(out), "--argstr", "settingsFile", str(settings_file),
                        "-E", expr], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                       text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stderr)
        notify("building the sandbox failed; a wrong package name is the usual cause. "
               "Run `agentlock` in a terminal in the project to see the error.")
        sys.exit(1)
    # Old sandboxes keep their packages from being garbage collected: keep 10.
    links = sorted((p for p in CACHE.iterdir() if p.is_symlink()), key=lambda p: p.lstat().st_mtime, reverse=True)
    for link in links[10:]:
        link.unlink(missing_ok=True)
        link.with_suffix(".json").unlink(missing_ok=True)
    return launcher


def runtime_env(project: Path, s: dict, shell: bool) -> str:
    """Variables for inside, as shell code. They are set at every start and
    never written to disk; the sandbox's entry script loads them."""
    env = {k: v for k, v in os.environ.items() if PASS.match(k)}
    inject = s["secrets"]["inject"]
    if (project / ".env").is_file():
        # No ${VAR} expansion: it would copy your own variables (and secrets)
        # into the sandbox when a cloned project's .env asks for them.
        for k, v in dotenv_values(project / ".env", interpolate=False).items():
            if v is not None and (inject == "all" or k in inject):
                env[k] = v
    env = {k: v for k, v in env.items() if not RESERVED.fullmatch(k)}
    if s["secrets"]["github_token"]:
        token = output("gh", "auth", "token")
        if token:
            env["GH_TOKEN"] = env["GITHUB_TOKEN"] = token
        else:
            say("secrets.github_token is on, but `gh auth token` gave nothing (run `gh auth login`).")
    if shell:
        env["AGENTLOCK_SHELL"] = "1"
    return "".join(f"export {k}={shlex.quote(v)}\n" for k, v in sorted(env.items())
                   if re.fullmatch(r"[A-Za-z_]\w*", k))


def run(argv: list[str], shell: bool = False) -> None:
    # VS Code's claudeCode.claudeProcessWrapper calls `agentlock <its claude> <args>`.
    # The sandbox brings its own Claude, so that path is dropped.
    if argv and os.path.isabs(argv[0]) and Path(argv[0]).name.startswith("claude"):
        argv = argv[1:]
    cwd = Path.cwd().resolve()
    if HOME.is_relative_to(cwd):
        die("refusing to start in your home folder or above it: open a project folder "
            "(or use claude-unsandboxed).")
    project = project_dir(cwd)
    if (project / ".agentlock.toml").exists():
        say("note: .agentlock.toml is from agentlock 0.1 and no longer read; "
            f"project rules now live in {PROJECTS_FILE}.")
    try:
        if Path("/proc/sys/dev/tty/legacy_tiocsti").read_text().strip() == "1":
            say("warning: dev.tty.legacy_tiocsti is on, so programs in the sandbox can type into your "
                'terminal. Turn it off: boot.kernel.sysctl."dev.tty.legacy_tiocsti" = 0;')
    except OSError:
        pass
    s = rules(project)
    launcher = build(sandbox_settings(project, cwd, s))
    env = dict(os.environ, AGENTLOCK_ENV=runtime_env(project, s, shell), PWD=str(cwd),
               AGENTLOCK_GIT_NAME=output(GIT, "config", "--global", "--get", "user.name"),
               AGENTLOCK_GIT_EMAIL=output(GIT, "config", "--global", "--get", "user.email"))
    os.execve(launcher, [str(launcher), *argv], env)


# ---------------------------------------------------------------- commands


def show(text: str) -> None:
    # File names and blocked hostnames come from inside the sandbox: no
    # terminal control characters.
    print(re.sub(r"[\x00-\x1f\x7f-\x9f]", "?", text))


def status() -> None:
    cwd = Path.cwd().resolve()
    project = project_dir(cwd)
    s = rules(project)
    st = sandbox_settings(project, cwd, s, create=False)
    n, f, g = st["network"], s["files"], s["git"]
    inj = s["secrets"]["inject"]
    extra = [p for p in s["tools"]["packages"] if p not in DEFAULTS["tools"]["packages"]]
    host = [name for name, var in (("nix-ld", "NIX_LD"), ("fonts", "FONTCONFIG_FILE")) if var in HOST["env"]]
    rows = {
        "project": str(project),
        "rules": "defaults + Nix settings" + (f" + {PROJECTS_FILE}" if str(project) in load_projects() else ""),
        "network": n["mode"] + (f": {', '.join(n['domains'])}" if n["mode"] == "allowlist" and n["domains"] else ""),
        "localhost": ", ".join(map(str, n["hostPorts"])) or "blocked",
        "read-only": ", ".join(f["read_only"]) or "-",
        "read-write": ", ".join(f["read_write"]) or "-",
        "hidden": ", ".join(str(Path(p).relative_to(project)) if Path(p).is_relative_to(project)
                            else tilde(Path(p)) for p in st["maskedFiles"]) or "-",
        "secrets": ("all of .env" if inj == "all" else ", ".join(inj) or "none")
        + (" + GitHub token" if s["secrets"]["github_token"] else ""),
        "git": f"commit {'allowed' if g['allow_commit'] else 'blocked'}, push {'allowed' if g['allow_push'] else 'blocked'}",
        "programs": "defaults" + (f" + {', '.join(extra)}" if extra else ""),
        "from host": ", ".join(host + ["uv"]) + " (read-only)",
    }
    for k, v in rows.items():
        show(f"{k + ':':12}{v}")
    for p in claude_locked(create=False)[1]:
        show(f"note: {tilde(p)} is a symlink, so Claude could replace it. Make it a real file to lock it.")
    if st["maskedFiles"]:
        for f in output(GIT, "-C", str(project), "ls-files", "--", *st["maskedFiles"]).splitlines():
            show(f"note: {f} is hidden but tracked by git, so Claude can read it from the history.")
    blocked = []
    for d in sorted(SESSIONS.glob("*-agentlock-claude"), reverse=True)[:10] if SESSIONS.is_dir() else []:
        try:
            if str(project) in (d / "launch.log").read_text(errors="replace"):
                blocked += [line for line in (d / "proxy.log").read_text(errors="replace").splitlines()
                            if " blocked" in line]
        except OSError:
            pass
    print("\nRecently blocked:" if blocked else "\nNothing blocked recently.")
    for line in blocked[:20]:
        show(f"  {line}")
    if blocked:
        print("To allow a website: agentlock allow domain <name> (and agentlock network allowlist)")


KINDS = {"domain": ("network", "domains"), "port": ("network", "host_ports"), "pkg": ("tools", "packages"),
         "ro": ("files", "read_only"), "rw": ("files", "read_write")}


def edit_project(section: str, change) -> Path:
    """Change one section of this project's entry in projects.toml."""
    project = project_dir(Path.cwd().resolve())
    doc = tomlkit.parse(PROJECTS_FILE.read_text()) if PROJECTS_FILE.exists() else tomlkit.document()
    if str(project) not in doc:
        doc[str(project)] = tomlkit.table(True)
    if section not in doc[str(project)]:
        doc[str(project)][section] = tomlkit.table()
    change(doc[str(project)][section])
    check(merge(DEFAULTS, doc.unwrap()[str(project)]))
    PROJECTS_FILE.parent.mkdir(parents=True, exist_ok=True)
    PROJECTS_FILE.write_text(tomlkit.dumps(doc))
    return project


def allow(args: list[str], remove: bool) -> None:
    if len(args) < 2 or args[0] not in KINDS:
        die(f"usage: agentlock {'remove' if remove else 'allow'} domain|port|pkg|ro|rw <value>...")
    kind, values = args[0], args[1:]
    section, key = KINDS[kind]
    paths = kind in ("ro", "rw")

    def entry(v: str) -> str | int:
        """The value as it is stored: ports as numbers, paths with ~."""
        if kind == "port":
            if not v.isdigit() or not 0 < int(v) < 65536:
                die(f"'{v}' is not a port number.")
            return int(v)
        if paths:
            p = expand(v, Path.cwd()).resolve()
            if not remove and not p.exists():
                die(f"{p} does not exist.")
            return tilde(p)
        return v

    def same(a, b) -> bool:
        if paths:  # ~/x and /home/you/x are the same folder
            return expand(str(a), HOME).resolve() == expand(str(b), HOME).resolve()
        return a == b

    changed = []

    def change(table) -> None:
        current = list(table.get(key, []))
        for v in values:
            new = entry(v)
            found = any(same(x, new) for x in current)
            if remove and found:
                current = [x for x in current if not same(x, new)]
            elif not remove and not found:
                current.append(new)
            else:
                say(f"{kind} {v} is {'not' if remove else 'already'} in this project's rules.")
                continue
            changed.append(v)
        table[key] = current

    project = edit_project(section, change)
    if changed:
        say(f"{'removed' if remove else 'allowed'} {kind} {' '.join(changed)} for {project}. "
            "Applies from the next Claude start (VS Code: open a new Claude tab).")


def network(args: list[str]) -> None:
    if len(args) != 1 or args[0] not in ("open", "allowlist", "off"):
        die("usage: agentlock network open|allowlist|off")
    project = edit_project("network", lambda table: table.__setitem__("mode", args[0]))
    say(f"network {args[0]} for {project}. Applies from the next Claude start.")


def main() -> None:
    args = sys.argv[1:]
    match args[:1]:
        case ["status"]:
            status()
        case ["shell"]:
            run(args[1:], shell=True)
        case ["allow" | "remove"]:
            allow(args[1:], remove=args[0] == "remove")
        case ["network"]:
            network(args[1:])
        case ["help"]:
            print(HELP)
        case ["run"]:
            run(args[1:])
        case _:
            run(args)


if __name__ == "__main__":
    main()
