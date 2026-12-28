# `nix run .#demo` records demo/demo.gif (see record.sh).
{ pkgs, agentlock }:
pkgs.writeShellApplication {
  name = "agentlock-demo";
  runtimeInputs = [
    agentlock
    pkgs.vhs
    pkgs.git
    pkgs.coreutils
    pkgs.gnugrep
  ];
  text = "TAPE=${./demo.tape}\n" + builtins.readFile ./record.sh;
  meta.description = "Record the agentlock demo GIF";
}
