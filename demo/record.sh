# Records demo/demo.gif from demo/demo.tape, in a made-up home folder so
# nothing of yours ends up in the GIF. Run from the repository:
#
#   nix run .#demo
#
# demo/default.nix puts agentlock, vhs and git on PATH and sets TAPE.

if [ ! -f flake.nix ] || [ ! -f demo/demo.tape ]; then
  echo "run this from the agentlock repository" >&2
  exit 1
fi
out=$PWD/demo/demo.gif
real_home=$HOME
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A home folder with things Claude should not see.
demo_home=$tmp/home
mkdir -p "$demo_home"/{Documents,Downloads,thesis,.ssh,my-project}
echo "not a real key" >"$demo_home/.ssh/id_ed25519"
echo "# Thesis notes" >"$demo_home/thesis/notes.md"

export HOME=$demo_home
git config --global user.name Demo
git config --global user.email demo@example.com
cd "$demo_home/my-project"
echo 'API_KEY=sk-demo-not-a-real-key' >.env
echo 'print("hello")' >main.py
git init -q
git add main.py
git commit -qm "First commit"
git remote add origin https://github.com/example/my-project.git

# Builds this project's sandbox now, so the recording does not wait for it.
agentlock shell -c true

HOME=$real_home AGENTLOCK_DEMO_HOME=$demo_home vhs "$TAPE" --output "$out"
echo "wrote $out"
