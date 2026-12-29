# Tests the text key-prompt shows for a YubiKey request, against a made-up /proc.
#
#   nix build .#checks.x86_64-linux.key-prompt -L
{ pkgs }:

pkgs.runCommand "key-prompt-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  test -x ${import ../modules/nixos/config/key-prompt { inherit pkgs; }}/bin/key-prompt-askpass
  PYTHONPATH=${../modules/nixos/config/key-prompt} python3 ${./key-prompt.py} -v
  touch $out
''
