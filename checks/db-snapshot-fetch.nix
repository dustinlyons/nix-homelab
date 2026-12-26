# Checks which production backup the local database refresh picks
# (modules/nixos/atlas-db-snapshot-loader/gcs_fetch.py), against a stand-in for
# Cloud Storage.
#
#   nix build .#checks.x86_64-linux.db-snapshot-fetch -L
{ pkgs }:

let
  python = pkgs.python3.withPackages (ps: with ps; [ cryptography requests ]);
in
pkgs.runCommand "db-snapshot-fetch" { nativeBuildInputs = [ python ]; } ''
  export PYTHONPATH=${../modules/nixos/atlas-db-snapshot-loader} PYTHONDONTWRITEBYTECODE=1
  python3 ${./db-snapshot-fetch.py} -v
  touch $out
''
