# shellcheck shell=bash
# agentlock: run Claude Code in a sandbox.
#
# At every start: work out the project's rules (nix/rules.nix), find the
# files to hide, build an agent-sandbox.nix sandbox for exactly these rules
# (once, then cached) and start Claude in it.
#
# nix/package.nix fills in @rules@ and @build@ and runs this with
# `set -euo pipefail` and jq, git, find etc. on PATH.

RULES=@rules@ # nix/rules.nix with your Nix settings
BUILD=@build@ # nix/sandbox.nix with nixpkgs and agent-sandbox.nix
CACHE=$HOME/.cache/agentlock/sandboxes
SESSIONS=${XDG_STATE_HOME:-$HOME/.local/state}/agent-sandbox # agent-sandbox's logs
PATH=$PATH:/run/current-system/sw/bin                        # nix-build, also from VS Code

# Environment variables handed from your terminal or VS Code to Claude.
PASS='^(CLAUDE_|ANTHROPIC_|MCP_|OTEL_|DISABLE_|MAX_THINKING)|^(TERM|COLORTERM|TZ|NO_COLOR|FORCE_COLOR|EDITOR|VISUAL)$'
# Never taken from .env files or passed through: the sandbox sets these itself.
RESERVED='^(PATH|HOME|USER|LOGNAME|SHELL|TMPDIR|PWD|LANG|BASH_ENV|ENV|PKG_CONFIG_PATH|SSL_CERT_FILE|NODE_EXTRA_CA_CERTS|REQUESTS_CA_BUNDLE|NODE_TLS_REJECT_UNAUTHORIZED|CLAUDE_CONFIG_DIR|CLAUDE_CODE_SSE_PORT|(AGENTLOCK|GIT|LD|LC|BASH_FUNC)_.*|.*_(PROXY|proxy))$'
# Folders not searched for files to hide.
SKIP=(.git node_modules .venv venv __pycache__ .direnv .mypy_cache .pytest_cache .ruff_cache)

HELP="agentlock: runs Claude Code in a sandbox.

  agentlock [claude options]     start Claude here, sandboxed
  agentlock shell [-c command]   open a shell in the same sandbox, to look around
  agentlock status               show the rules for this project and what was blocked

Rules for every project: programs.agentlock.settings in Home Manager.
Rules for one project: programs.agentlock.projects, or ~/.config/agentlock/projects.toml.
Changes apply the next time Claude starts (VS Code: open a new Claude tab)."

# stderr only: VS Code talks to Claude over stdout.
say() { echo "agentlock: $*" >&2; }
die() {
  say "$@"
  exit 1
}
# Also on the desktop when no terminal shows it (VS Code).
notify() {
  say "$@"
  if [ ! -t 2 ] && command -v notify-send >/dev/null; then
    notify-send -a agentlock agentlock "$*" </dev/null >/dev/null 2>&1 || true
  fi
}
# Text from inside the sandbox (file names, blocked hosts): no terminal control characters.
show() { LC_ALL=C sed 's/[[:cntrl:]]/?/g; s/\xc2[\x80-\x9f]/?/g' <<<"$*"; }
# $1 is $2 or inside it.
under() { [[ $1 == "$2" || $1 == "${2%/}"/* ]]; }
# A list from the rules into an array (file names may hold any character).
items() { mapfile -d '' "$1" < <(jq -j "$2"' | .[] | . + "\u0000"' <<<"$rules"); }

# ---------------------------------------------------------------- rules

# Sets cwd, project and rules.
load_rules() {
  cwd=$(pwd -P)
  if under "$HOME" "$cwd"; then
    die "refusing to start in your home folder or above it: open a project folder (or use claude-unsandboxed)."
  fi
  project=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || project=$cwd
  if under "$HOME" "$project"; then project=$cwd; fi
  [ -d "$HOME/.claude" ] || mkdir -m 700 "$HOME/.claude"
  rules=$(nix-instantiate --eval --strict --json "$RULES" \
    --argstr project "$project" --argstr cwd "$cwd" --argstr home "$HOME") ||
    die "could not read the rules (see above)."
  if jq -e '.errors != []' <<<"$rules" >/dev/null; then
    jq -r '.errors[]' <<<"$rules" | while IFS= read -r e; do say "$e"; done
    exit 1
  fi
  jq -r '.warnings[]' <<<"$rules" | while IFS= read -r w; do say "$w"; done
}

# Files under the visible folders matching files.hide and not files.show.
# Prints them NUL-separated.
hidden_files() {
  local roots names except match=() skip=() prune=() f r
  items roots '.hide.roots'
  items names '.hide.names'
  items except '.hide.except'
  [ ${#names[@]} -gt 0 ] || return 0
  for f in "${names[@]}"; do match+=(-o -iname "$f"); done
  for f in "${except[@]}"; do skip+=(! -iname "$f"); done
  for f in "${SKIP[@]}"; do prune+=(-o -name "$f"); done
  find "${roots[@]}" -type d \( "${prune[@]:1}" \) -prune -o \
    \( -type f -o -type l \) \( "${match[@]:1}" \) "${skip[@]}" -print0 |
    while IFS= read -r -d '' f; do
      # A link: hide what it points to. Outside these folders it is invisible anyway.
      f=$(realpath -e -- "$f") && [ -f "$f" ] || continue
      for r in "${roots[@]}"; do
        if under "$f" "$r"; then
          printf '%s\0' "$f"
          break
        fi
      done
    done | sort -zu
}

# The sandbox's settings: the rules plus the hidden files.
settings() {
  local masks
  mapfile -d '' masks < <(hidden_files)
  jq -cS '.sandbox + { maskedFiles: $ARGS.positional }' --args "${masks[@]}" <<<"$rules"
}

# ---------------------------------------------------------------- start

# Creates what rules.nix expects to lock or share (the usual parts of
# ~/.claude, .vscode, the uv cache).
create() {
  local dirs files i
  items dirs '.create.dirs'
  [ ${#dirs[@]} -eq 0 ] || mkdir -p -- "${dirs[@]}"
  mapfile -d '' files < <(jq -j '.create.files | to_entries[] | .key + "\u0000" + .value + "\u0000"' <<<"$rules")
  for ((i = 0; i < ${#files[@]}; i += 2)); do
    [ -e "${files[i]}" ] || [ -L "${files[i]}" ] || printf '%s' "${files[i + 1]}" >"${files[i]}"
  done
  # Inside, CLAUDE_CONFIG_DIR=~/.claude, so Claude keeps its app state in
  # ~/.claude/.claude.json. Start it from yours once.
  if [ ! -e "$HOME/.claude/.claude.json" ] && [ -f "$HOME/.claude.json" ]; then
    install -m 600 "$HOME/.claude.json" "$HOME/.claude/.claude.json"
  fi
}

# Prints the launcher for these settings, built with Nix if new.
build() {
  local settings=$1 key out err
  key=$(printf '%s\n%s' "$BUILD" "$settings" | sha256sum | cut -c1-20)
  out=$CACHE/$key
  if [ ! -e "$out/bin/agentlock-claude" ]; then
    mkdir -p "$CACHE"
    printf '%s' "$settings" >"$out.json"
    notify "new rules for this project, preparing the sandbox (may take a minute) ..."
    if ! err=$(nix-build --quiet -o "$out" "$BUILD" --argstr settingsFile "$out.json" 2>&1 >/dev/null); then
      printf '%s\n' "$err" >&2
      notify "building the sandbox failed; a wrong package name is the usual cause." \
        "Run \`agentlock\` in a terminal in the project to see the error."
      exit 1
    fi
    # Old sandboxes keep their packages from being garbage collected: keep 10.
    find "$CACHE" -maxdepth 1 -type l -printf '%T@ %p\n' | sort -rn | tail -n +11 | cut -d' ' -f2- |
      while IFS= read -r old; do rm -f -- "$old" "$old.json"; done
  fi
  touch -h "$out" # recently used: keep it
  echo "$out/bin/agentlock-claude"
}

# KEY and value pairs (NUL-separated) from a .env file. One KEY=value per
# line, as most .env files are: optional `export`, values in '...' or "..."
# or bare (a bare value ends at " #"). No escapes and no multi-line values.
# No ${VAR} expansion: a cloned project's .env could otherwise copy your own
# variables (and secrets) into the sandbox.
dotenv() {
  local line v
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
    v=${BASH_REMATCH[3]}
    printf '%s\0' "${BASH_REMATCH[2]}"
    if [[ $v =~ ^\"(.*)\"[[:space:]]*(#.*)?$ || $v =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
      v=${BASH_REMATCH[1]}
    else
      v=${v%%[[:space:]]#*}
      v=${v%"${v##*[![:space:]]}"}
    fi
    printf '%s\0' "$v"
  done <"$1"
}

# Variables for inside, as shell code. They are set at every start and never
# written to disk; the sandbox's entry script loads them.
runtime_env() {
  local -A env=()
  local line k v inject
  while IFS= read -r -d '' line; do
    if [[ ${line%%=*} =~ $PASS ]]; then env[${line%%=*}]=${line#*=}; fi
  done < <(env -0)
  if [ -f "$project/.env" ]; then
    inject=$(jq -r '.inject | if . == "all" then "all" else .[] end' <<<"$rules")
    while IFS= read -r -d '' k && IFS= read -r -d '' v; do
      if [ "$inject" = all ] || grep -qxF -- "$k" <<<"$inject"; then env[$k]=$v; fi
    done < <(dotenv "$project/.env")
  fi
  if [ "${1:-}" = shell ]; then env[AGENTLOCK_SHELL]=1; fi
  for k in "${!env[@]}"; do
    if [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && { [ "$k" = AGENTLOCK_SHELL ] || ! [[ $k =~ $RESERVED ]]; }; then
      printf 'export %s=%q\n' "$k" "${env[$k]}"
    fi
  done
}

run() {
  local mode=$1 settings launcher token=
  shift
  # VS Code's claudeCode.claudeProcessWrapper calls `agentlock <its claude> <args>`.
  # The sandbox brings its own Claude, so that path is dropped.
  if [[ ${1:-} == /* && ${1##*/} == claude* ]]; then shift; fi
  load_rules
  if [ "$(cat /proc/sys/dev/tty/legacy_tiocsti 2>/dev/null)" = 1 ]; then
    say "warning: dev.tty.legacy_tiocsti is on, so programs in the sandbox can type into your" \
      'terminal. Turn it off: boot.kernel.sysctl."dev.tty.legacy_tiocsti" = 0;'
  fi
  create
  settings=$(settings)
  # agent-sandbox reads $VAR in paths: `.env.$HOME` would hide the wrong file.
  if jq -e '[.roDirs, .roFiles, .rwDirs, .rwFiles, .maskedFiles] | flatten | any(contains("$"))' \
    <<<"$settings" >/dev/null; then
    die "cannot start: a path contains '\$', which the sandbox would read as a variable. Rename it."
  fi
  launcher=$(build "$settings")
  if jq -e '.githubToken' <<<"$settings" >/dev/null; then
    token=$(gh auth token 2>/dev/null) ||
      say "secrets.github_token is on, but \`gh auth token\` gave nothing (run \`gh auth login\`)."
  fi
  AGENTLOCK_ENV=$(runtime_env "$mode") PWD=$cwd AGENTLOCK_GH_TOKEN=$token \
    AGENTLOCK_GIT_NAME=$(git config --global --get user.name || true) \
    AGENTLOCK_GIT_EMAIL=$(git config --global --get user.email || true) \
    exec "$launcher" "$@"
}

# ---------------------------------------------------------------- status

status() {
  local row masks f sessions i blocked
  load_rules
  jq -j '.status[] | .[0] + ":\u0000" + .[1] + "\u0000"' <<<"$rules" |
    while IFS= read -r -d '' k && IFS= read -r -d '' v; do show "$(printf '%-12s%s' "$k" "$v")"; done
  mapfile -d '' masks < <(hidden_files)
  row=$(for f in "${masks[@]}"; do
    if under "$f" "$project"; then echo "${f#"$project"/}"; else echo "${f/#"$HOME"/\~}"; fi
  done | paste -sd, - | sed 's/,/, /g')
  show "$(printf '%-12s%s' hidden: "${row:--}")"
  jq -r '.unlockable[]' <<<"$rules" | while IFS= read -r f; do
    show "note: ${f/#"$HOME"/\~} is a symlink, so Claude could replace it. Make it a real file to lock it."
  done
  if [ ${#masks[@]} -gt 0 ]; then
    git -C "$project" ls-files -- "${masks[@]}" 2>/dev/null | while IFS= read -r f; do
      show "note: $f is hidden but tracked by git, so Claude can read it from the history."
    done
  fi
  # The last 10 sessions in this project.
  sessions=("$SESSIONS"/*-agentlock-claude)
  blocked=$(for ((i = ${#sessions[@]} - 1; i >= 0 && i >= ${#sessions[@]} - 10; i--)); do
    if grep -qF -- "$project" "${sessions[i]}/launch.log" 2>/dev/null; then
      grep -F ' blocked' "${sessions[i]}/proxy.log" 2>/dev/null || true
    fi
  done | head -n 20 || true)
  if [ -z "$blocked" ]; then
    echo $'\nNothing blocked recently.'
    return
  fi
  echo $'\nRecently blocked:'
  while IFS= read -r f; do show "  $f"; done <<<"$blocked"
  echo "To allow a website: add it to network.domains (with network.mode = \"allowlist\")."
}

case ${1:-} in
status) status ;;
shell) run shell "${@:2}" ;;
help) echo "$HELP" ;;
run) run claude "${@:2}" ;;
*) run claude "$@" ;;
esac
