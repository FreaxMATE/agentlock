# The git inside the sandbox: real git plus agentlock's rules (push, commits,
# commit messages). It stops accidents, it is not a wall: a determined agent
# can run the real git binary by its full path.
{
  pkgs,
  rules, # { allowCommit, allowPush, reject }
}:
let
  inherit (pkgs) lib;
  real = "${pkgs.git}/bin/git";
  deny = msg: ''
    echo "agentlock: ${msg}" >&2
    exit 1
  '';
  noCommit = lib.optionalString (!rules.allowCommit) (
    deny "commits are turned off for this project (git.allow_commit). Ask the user to commit."
  );
  noPush = lib.optionalString (!rules.allowPush) (
    deny "pushing is turned off (git.allow_push). Ask the user to push."
  );
  patterns = pkgs.writeText "agentlock-commit-reject" (lib.concatLines rules.reject);

  # One script behind every hook name. It checks agentlock's rules, then runs
  # the project's own hook. --no-verify skips commit-msg but not
  # prepare-commit-msg, which already holds a message given with -m or -F.
  hook = pkgs.writeShellScript "agentlock-hook" ''
    case ''${0##*/} in
      prepare-commit-msg | commit-msg)
        ${noCommit}
        while IFS= read -r pattern; do
          if [ -n "$pattern" ] && ${pkgs.gnugrep}/bin/grep -qiE -e "$pattern" "$1"; then
            ${deny "commit message rejected, it matches '$pattern' (git.reject_in_commit_message). Write it without that."}
          fi
        done <${patterns}
        ;;
      pre-push)
        ${noPush}
        ;;
    esac
    own=$(GIT_CONFIG_COUNT=0 ${real} config --local --get core.hooksPath) ||
      own=$(${real} rev-parse --git-common-dir)/hooks
    case $own in
      /*) ;;
      *) own=$(${real} rev-parse --show-toplevel)/$own ;;
    esac
    if [ -x "$own/''${0##*/}" ]; then
      exec "$own/''${0##*/}" "$@"
    fi
  '';
  hooks = pkgs.runCommand "agentlock-git-hooks" { } ''
    mkdir $out
    for name in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit \
      prepare-commit-msg commit-msg post-commit pre-rebase post-checkout post-merge pre-push \
      post-rewrite; do
      ln -s ${hook} $out/$name
    done
  '';

  # Git's "global" config inside. Not yours: it may sign with gpg or call
  # programs that are not in the sandbox.
  config = pkgs.writeText "agentlock-gitconfig" (
    ''
      [commit]
        gpgSign = false
      [tag]
        gpgSign = false
      [filter "lfs"]
        clean = "${pkgs.git-lfs}/bin/git-lfs clean -- %f"
        smudge = "${pkgs.git-lfs}/bin/git-lfs smudge -- %f"
        process = "${pkgs.git-lfs}/bin/git-lfs filter-process"
        required = true
      # GH_TOKEN is a placeholder: the proxy puts in your real token.
      [credential "https://github.com"]
        helper = "!f() { test \"$1\" = get && test -n \"$GH_TOKEN\" && echo username=x-access-token && echo \"password=$GH_TOKEN\"; }; f"
    ''
    # Blocks pushing even for the real git binary: every push URL is sent to
    # a git remote helper (`name::url`) that does not exist.
    + lib.optionalString (!rules.allowPush) (
      lib.concatMapStrings
        (prefix: ''
          [url "agentlock-push-blocked::${prefix}"]
            pushInsteadOf = "${prefix}"
        '')
        [
          "https://"
          "http://"
          "ssh://"
          "git://"
          "git@"
          "file://"
          "/"
        ]
    )
  );

  wrapper = pkgs.writeShellScriptBin "git" ''
    check() {
      key=''${1%%=*}
      case ''${key,,} in
        core.hookspath | url.* | include.* | includeif.*)
          ${deny "git -c $key is not allowed in this sandbox."}
          ;;
      esac
    }
    # Find the subcommand behind git's own options.
    args=("$@")
    sub=
    for ((i = 0; i < ''${#args[@]}; i++)); do
      case ''${args[i]} in
        -c) i=$((i + 1)) && check "''${args[i]:-}" ;;
        -c*) check "''${args[i]#-c}" ;;
        --config-env*) ${deny "git --config-env is not allowed in this sandbox."} ;;
        -C | --git-dir | --work-tree | --namespace | --super-prefix | --attr-source) i=$((i + 1)) ;;
        -*) ;;
        *) sub=''${args[i]} && break ;;
      esac
    done
    case $sub in
      push | send-pack | http-push) ${noPush} ;;
      commit | merge | rebase | cherry-pick | revert | am | commit-tree) ${noCommit} ;;
    esac
    # Set again on every call, so changing these variables cannot switch the
    # rules off. As environment variables they win over the repository's
    # own core.hooksPath (husky, lefthook); its hooks still run, see above.
    unset GIT_CONFIG_PARAMETERS
    export GIT_CONFIG_GLOBAL=${config} GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=${hooks}
    exec ${real} "$@"
  '';
in
{
  inherit wrapper config;
}
