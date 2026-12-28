# The rules for one project, worked out by `agentlock` at every start. It
# only reads small files and uses nixpkgs' lib, so it takes a moment.
#
# Layers, each on top of the one before:
#   src/defaults.toml
#   programs.agentlock.settings          (Nix, every project)
#   programs.agentlock.projects.<path>   (Nix, one project)
#   ~/.config/agentlock/projects.toml    (one project)
# Lists marked "adds up" in defaults.toml are combined; any other setting is
# replaced by the later layer.
#
# The result (JSON) tells the agentlock command what to do: errors and
# warnings to show, folders and files to create, where to look for files to
# hide, what `agentlock status` prints, and the settings nix/sandbox.nix
# builds the sandbox from.
{
  lib,
  defaults, # src/defaults.toml
  config, # from nix/package.nix: { settings, projects, host }
  project, # the git work tree Claude starts in (or the folder)
  cwd, # the folder Claude starts in
  home,
}:
let
  inherit (builtins) pathExists isAttrs isList toJSON;
  join = lib.concatStringsSep ", ";
  projectsFile = "${home}/.config/agentlock/projects.toml";
  claude = "${home}/.claude";

  # ---------------------------------------------------------------- paths

  # "~/x", "/x" or relative to the project, cleaned up lexically (a/../b is
  # b). Symlinks are resolved later, by agent-sandbox.
  expand =
    p:
    toString (
      /.
      + (
        if p == "~" || lib.hasPrefix "~/" p then home + lib.removePrefix "~" p
        else if lib.hasPrefix "/" p then p
        else "${project}/${p}"
      )
    );
  # a is b or inside b
  under = a: b: a == b || lib.hasPrefix "${lib.removeSuffix "/" b}/" a;
  isDir = p: pathExists "${p}/.";
  # What p is, without following a symlink: "directory", "regular",
  # "symlink" or null (missing).
  typeOf = p: if isDir (dirOf p) then (builtins.readDir (dirOf p)).${baseNameOf p} or null else null;

  # ---------------------------------------------------------------- layers

  forProject =
    set: lib.foldl' (merge "") { } (lib.attrValues (lib.filterAttrs (k: v: isAttrs v && expand k == project) set));
  fromFile = if pathExists projectsFile then builtins.fromTOML (builtins.readFile projectsFile) else { };
  layers = [
    { from = "programs.agentlock.settings"; rules = config.settings; }
    { from = "programs.agentlock.projects"; rules = forProject config.projects; }
    { from = projectsFile; rules = forProject fromFile; }
  ];

  additive = [ "network.domains" "network.host_ports" "tools.packages" "files.read_only" "files.read_write" "files.hide" ];
  merge =
    at: base: over:
    base
    // lib.mapAttrs (
      k: v:
      let
        name = at + k;
        old = base.${k} or null;
      in
      if isAttrs v && isAttrs old then merge "${name}." old v
      else if lib.elem name additive && isList v && isList old then lib.unique (old ++ v)
      else v
    ) over;

  # Every setting must exist in defaults.toml and have the type of its default.
  check =
    at: defaults: s:
    lib.concatLists (
      lib.mapAttrsToList (
        k: v:
        let
          name = at + k;
          d = defaults.${k} or null;
        in
        if isAttrs d && isAttrs v then check "${name}." d v
        else if d == null || isAttrs d then [ "unknown setting '${name}' (all settings: src/defaults.toml in agentlock)" ]
        else if !(valid name v d) then [ "'${name}' has a wrong value: ${toJSON v} (default: ${toJSON d})" ]
        else [ ]
      ) s
    );
  listOf = test: v: isList v && lib.all test v;
  valid =
    name: v: d:
    if name == "network.mode" then lib.elem v [ "open" "allowlist" "off" ]
    else if name == "secrets.inject" then v == "all" || listOf builtins.isString v
    else if name == "network.host_ports" then listOf (p: builtins.isInt p && p > 0 && p < 65536) v
    else if isList d then listOf builtins.isString v
    else builtins.typeOf v == builtins.typeOf d;

  errors = lib.concatMap (l: map (e: "${l.from}: ${e}") (check "" defaults l.rules)) layers;
  r = lib.foldl' (acc: l: merge "" acc l.rules) defaults layers;

  # ---------------------------------------------------------------- folders

  # Folders whose contents decide Claude's rules: writing there would widen them.
  managed = [ claude (dirOf projectsFile) "${home}/.cache/agentlock" ];
  problem =
    kind: p:
    if !pathExists p then "it does not exist"
    else if under home p then "that is your home folder or above it"
    else if under p project || under project p then "it overlaps the project"
    else if kind == "read_write" && lib.any (m: under p m || under m p) managed then "agentlock manages files in there"
    else null;
  userPaths = kind: map (entry: rec { inherit entry kind; p = expand entry; why = problem kind p; }) r.files.${kind};
  checked = userPaths "read_only" ++ userPaths "read_write";
  allowed = kind: map (x: x.p) (lib.filter (x: x.kind == kind && x.why == null) checked);
  warnings = map (x: "skipping files.${x.kind} '${x.entry}': ${x.why}.") (lib.filter (x: x.why != null) checked);
  ro = allowed "read_only";
  rw = allowed "read_write";

  # Parts of ~/.claude Claude may read but not change: changing them would
  # let it run code outside the sandbox (hooks) or steer your other sessions.
  # The usual ones are created, so they can be locked.
  lockedDirs = map (n: "${claude}/${n}") [ "hooks" "plugins" "skills" "agents" "commands" "output-styles" "rules" ];
  lockedFiles = map (n: "${claude}/${n}") [ "settings.json" "settings.local.json" "CLAUDE.md" "keybindings.json" ];
  # Scripts your settings run (status line, hooks) may live in ~/.claude too.
  settingsText = if typeOf "${claude}/settings.json" == "regular" then builtins.readFile "${claude}/settings.json" else "";
  scripts = map (m: expand "~/${lib.elemAt m 1}") (
    lib.filter isList (builtins.split "(~|[$]HOME|[$][{]HOME[}]|${lib.escapeRegex home})/([.]claude/[^\"'`;|&) \t\n]+)" settingsText)
  );
  # VS Code runs tasks and settings from .vscode outside the sandbox: lock
  # it in the project and in the folder VS Code may have opened inside it.
  vscode = lib.unique [ "${project}/.vscode" "${cwd}/.vscode" ];

  # Created by the agentlock command when missing.
  createDirs = lib.filter (p: typeOf p == null) (lockedDirs ++ vscode ++ [ "${home}/.cache/agentlock/uv" ]);
  createFiles = lib.filterAttrs (p: _: typeOf p == null) {
    "${claude}/settings.json" = "{}\n";
    "${claude}/CLAUDE.md" = "";
  };
  dirReady = p: typeOf p == "directory" || lib.elem p createDirs;
  fileReady = p: under p claude && (typeOf p == "regular" || createFiles ? ${p});

  lockedClaude = lib.unique (lib.filter dirReady lockedDirs ++ lib.filter fileReady (lockedFiles ++ scripts));
  unlockable = lib.filter (p: typeOf p == "symlink") (lockedDirs ++ lockedFiles ++ scripts);

  # nix-ld, fonts and uv from your computer, where they exist.
  hostRo = lib.filter pathExists (map expand (config.host.roDirs ++ config.host.roFiles));
  hostRw = lib.filter dirReady (map expand config.host.rwDirs);

  readOnly = ro ++ hostRo ++ lib.filter dirReady vscode ++ lockedClaude;
  readWrite = rw ++ hostRw;
  dirs = lib.filter (p: isDir p || lib.elem p createDirs);
  files = lib.filter (p: !(isDir p || lib.elem p createDirs));

  # ---------------------------------------------------------------- status

  n = r.network;
  orNone = none: l: if l == [ ] then none else join (map toString l);
  extraPackages = lib.filter (p: !lib.elem p defaults.tools.packages) r.tools.packages;
  status = [
    [ "project" project ]
    [ "rules" (lib.concatStringsSep " + " ([ "defaults" ] ++ map (l: l.from) (lib.filter (l: l.rules != { }) layers))) ]
    [ "network" (n.mode + lib.optionalString (n.mode == "allowlist" && n.domains != [ ]) ": ${join n.domains}") ]
    [ "localhost" (orNone "blocked" n.host_ports) ]
    [ "read-only" (orNone "-" r.files.read_only) ]
    [ "read-write" (orNone "-" r.files.read_write) ]
    [ "secrets" (
        (if r.secrets.inject == "all" then "all of .env" else orNone "none" r.secrets.inject)
        + lib.optionalString r.secrets.github_token " + GitHub token (through the proxy)"
      ) ]
    [ "git" "commit ${if r.git.allow_commit then "allowed" else "blocked"}, push ${if r.git.allow_push then "allowed" else "blocked"}" ]
    [ "programs" ("defaults" + lib.optionalString (extraPackages != [ ]) " + ${join extraPackages}") ]
  ];
in
# With a wrong setting, only the errors: the rest may not even evaluate.
if errors != [ ] then
  { inherit errors; }
else
  {
    inherit errors warnings status unlockable;
    create = { dirs = createDirs; files = createFiles; };
    hide = { roots = [ project ] ++ lib.filter isDir (ro ++ rw); names = r.files.hide; except = r.files.show; };
    inject = r.secrets.inject;
    sandbox = {
      packages = r.tools.packages;
      network = { inherit (n) mode domains; hostPorts = n.host_ports; };
      githubToken = r.secrets.github_token;
      roDirs = dirs readOnly;
      roFiles = files readOnly;
      rwDirs = dirs readWrite;
      rwFiles = files readWrite;
      git = {
        allowCommit = r.git.allow_commit;
        allowPush = r.git.allow_push;
        reject = r.git.reject_in_commit_message;
      };
    };
  }
