# What Claude Code sees with agentlock. Recorded by `nix run .#demo`
# (demo/record.sh), which writes demo/demo.gif. Syntax: VHS by Charm.

Set Shell "bash"
Set FontSize 20
Set Width 1100
Set Height 640
Set Padding 30
Set TypingSpeed 35ms

# Use the made-up home folder from record.sh, and hide agent-sandbox's
# [INFO] lines (they show the temporary folder's path).
Hide
Type `export HOME="$AGENTLOCK_DEMO_HOME" PS1='$ ' && unset XDG_STATE_HOME XDG_CACHE_HOME && cd ~/my-project`
Enter
Type `agentlock() { command agentlock "$@" 2> >(grep --line-buffered -v '^\[INFO\]' >&2); }`
Enter
Type "clear"
Enter
Sleep 500ms
Show

Type "# Outside the sandbox: your home folder and the project's secrets"
Enter
Type "ls -A ~"
Enter
Sleep 1.5s
Type "cat .env"
Enter
Sleep 2s

Type "# Inside: what Claude sees (agentlock shell runs a command in its sandbox)"
Enter
Type "agentlock shell -c 'ls -A ~'"
Enter
Sleep 4s
Type "agentlock shell -c 'wc -c .env'"
Enter
Sleep 4s
Type "agentlock shell -c 'git push'"
Enter
Sleep 6s
