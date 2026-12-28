# Starts the sandbox in a NixOS VM and checks every rule from inside
# (with `agentlock shell`, so Claude itself is never started).
# Run with: nix flake check -L
{ pkgs, agentSandbox }:
let
  agentlock = import ../nix/package.nix {
    inherit pkgs agentSandbox;
    nixLdLibraries = [ pkgs.zlib ];
    fonts = [ pkgs.dejavu_fonts ];
    projects."~/project".files.hide = [ "secret.txt" ];
  };
  # Stands in for your GitHub login on the host.
  gh = pkgs.writeShellScriptBin "gh" "echo real-secret-token";
  # A program built for other Linux distributions: it starts through
  # /lib64/ld-linux-x86-64.so.2 and only finds libc through nix-ld.
  foreign = pkgs.runCommand "foreign-hello" { nativeBuildInputs = [ pkgs.patchelf ]; } ''
    cp ${pkgs.hello}/bin/hello $out
    chmod +w $out
    patchelf --set-interpreter /lib64/ld-linux-x86-64.so.2 --remove-rpath $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "agentlock";

  nodes.machine = {
    programs.nix-ld.enable = true;
    users.users.alice.isNormalUser = true;
    environment.systemPackages = [
      agentlock
      gh
      pkgs.git
      pkgs.python3
    ];
    nix.settings.substituters = pkgs.lib.mkForce [ ];
    # A service on localhost, for the port rules.
    systemd.services.web = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --directory /var/empty";
    };
    virtualisation = {
      memorySize = 4096;
      diskSize = 8192;
      writableStore = true;
      # The VM is offline: everything a project's own sandbox is built from
      # has to be in its store already.
      additionalPaths = [
        pkgs.path
        pkgs.stdenv
        pkgs.stdenvNoCC
        foreign
      ];
    };
  };

  testScript = ''
    import shlex

    machine.wait_for_unit("multi-user.target")


    def alice(cmd, ok=True):
        run = machine.succeed if ok else machine.fail
        return run("su - alice -c " + shlex.quote(cmd))


    def check(name, cmd, ok=True):
        with subtest(name):
            alice("cd ~/project && agentlock shell -c " + shlex.quote(cmd) + " </dev/null", ok)


    def rules(toml):
        """This project's entry in projects.toml."""
        alice("mkdir -p ~/.config/agentlock && cat > ~/.config/agentlock/projects.toml <<'EOF'\n"
              '["/home/alice/project"]\n' + toml + "\nEOF")


    alice("""
      set -e
      git config --global user.name Alice
      git config --global user.email alice@example.com
      mkdir -p ~/project/sub ~/other ~/.local/share/uv/python
      cd ~/project
      git init -q
      printf 'SECRET="abc 123"\\nexport OTHER=x\\nCOPY=''${HOME}\\n' > .env
      echo X=1 > sub/.env.local
      echo A=1 > .env.example
      echo s > secret.txt
      echo hi > README.md
      cp ${foreign} hello-foreign
      echo data > ~/other/data
      echo Y=1 > ~/other/.env
      echo py > ~/.local/share/uv/python/marker
    """)
    machine.wait_for_open_port(8000)

    # Secrets
    check(".env values given as variables", '[ "$SECRET" = "abc 123" ] && [ "$OTHER" = x ]')
    check(".env cannot copy your variables", """[ "$COPY" = '${"$"}{HOME}' ]""")
    check(".env looks empty", "[ ! -s .env ]")
    check("nested .env hidden", "[ ! -s sub/.env.local ]")
    check("files.hide from programs.agentlock.projects", "[ ! -s secret.txt ]")
    check(".env.example visible", "grep -q A=1 .env.example")
    check(".env not writable", "echo x > .env", ok=False)

    # Files
    check("rest of home invisible", "[ ! -e ~/other ] && [ ! -e ~/.gitconfig ]")
    check("~/.claude/settings.json read-only", "echo x >> ~/.claude/settings.json", ok=False)
    check("~/.claude/hooks read-only", "touch ~/.claude/hooks/x", ok=False)
    check("~/.claude/projects writable", "mkdir -p ~/.claude/projects/t && rmdir ~/.claude/projects/t")
    check(".vscode read-only", "touch .vscode/tasks.json", ok=False)

    # Git
    check("commit works", "git add README.md && git commit -qm 'add readme'")
    check("attribution rejected", "echo a >> README.md && git commit -qam 'x\n\nCo-Authored-By: Claude <noreply@anthropic.com>'", ok=False)
    check("em dash rejected", "echo b >> README.md && git commit -qam \"$(printf 'a \\342\\200\\224 b')\"", ok=False)
    check("--no-verify does not skip the check", "git commit -q --no-verify -am 'Co-Authored-By: Claude'", ok=False)
    check("hooksPath override blocked", "git -c core.hooksPath=/dev/null commit -qam 'Co-Authored-By: Claude'", ok=False)
    check("push blocked", "git push /tmp/elsewhere HEAD", ok=False)
    check("push with the real git blocked",
          "g=$(grep -o '/nix/store/[^ ]*/bin/git' $(command -v git) | tail -1); "
          "$g init -q --bare /tmp/target && ! $g push /tmp/target HEAD 2>/tmp/err && "
          "grep -q agentlock-push-blocked /tmp/err && ! $g --git-dir=/tmp/target rev-parse -q --verify HEAD")

    # Python, fonts, uv
    check("prebuilt programs run (nix-ld)", "./hello-foreign | grep -q 'Hello, world'")
    check("fonts found", "fc-list | grep -qi dejavu")
    check("uv's Pythons visible, read-only", "grep -q py ~/.local/share/uv/python/marker && ! touch ~/.local/share/uv/python/x")
    check("uv cache writable", 'touch "$UV_CACHE_DIR/marker"')
    with subtest("uv cache is the sandbox's own"):
        alice("[ -e ~/.cache/agentlock/uv/marker ] && [ ! -e ~/.cache/uv/marker ]")

    # Project rules
    check("localhost blocked", "curl -sf -m 5 http://127.0.0.1:8000", ok=False)
    rules("network.host_ports = [8000]")
    check("localhost allowed with host_ports", "curl -sf -m 5 http://127.0.0.1:8000")
    rules('files.read_only = ["~/other"]')
    check("allowed folder readable", "grep -q data ~/other/data")
    check("allowed folder read-only", "touch ~/other/x", ok=False)
    check(".env in an allowed folder hidden", "[ ! -s ~/other/.env ]")
    rules("")
    check("removed folder invisible again", "[ ! -e ~/other ]")
    rules("secrets.github_token = true")
    check("GitHub token only as a placeholder",
          '[ -n "$GH_TOKEN" ] && ! env | grep -q real-secret-token')
    with subtest("wrong setting stops the start"):
        rules("network.typo = 1")
        out = alice("cd ~/project && agentlock status 2>&1 || true")
        assert "unknown setting 'network.typo'" in out, out
    rules('network.mode = "allowlist"\nnetwork.host_ports = [8000]')
    check("allowlist sandbox starts", "true")

    with subtest("status"):
        out = alice("cd ~/project && agentlock status")
        assert "8000" in out and "sub/.env.local" in out and "allowlist" in out, out

    with subtest("VS Code style start (claudeProcessWrapper)"):
        # VS Code reads Claude's messages from stdout: nothing else may be there.
        out = alice("cd ~/project && timeout 120 agentlock /opt/vscode/claude --version </dev/null")
        assert "Claude Code" in out and len(out.strip().splitlines()) == 1, out
  '';
}
