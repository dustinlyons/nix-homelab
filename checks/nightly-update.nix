# Runs felix's nightly update script (modules/nixos/nightly-update/script.nix)
# against a scratch git repository and checks what it commits, pushes and
# switches. nix, nixos-rebuild, nix-env, runuser, id and notify-send are
# stand-ins; git is real.
#
#   nix build .#checks.x86_64-linux.nightly-update -L
{ pkgs }:

let
  root = "/tmp/nightly-update-check";
  ctl = "${root}/ctl";

  standIns = [
    # runuser -u <user> -- <command>
    (pkgs.writeShellScriptBin "runuser" ''
      shift 3
      exec "$@"
    '')

    (pkgs.writeShellScriptBin "id" ''
      echo 1000
    '')

    (pkgs.writeShellScriptBin "notify-send" ''
      printf '%s\n' "$*" >> ${ctl}/notifications
    '')

    # nix --extra-experimental-features 'nix-command flakes' <command>
    (pkgs.writeShellScriptBin "nix" ''
      shift 2
      case "$1 $2" in
        "flake update")
          [ ! -e ${ctl}/update-fails ] || exit 1
          if [ -e ${ctl}/new-inputs ]; then
            cp ${ctl}/new-inputs flake.lock
          fi
          ;;
        "flake prefetch-inputs") ;;
        "eval --raw")
          for host in $(cat ${ctl}/broken-hosts 2>/dev/null); do
            case "$3" in
              *"$host"*)
                echo "error: $host does not evaluate" >&2
                exit 1
                ;;
            esac
          done
          echo /nix/store/stand-in.drv
          ;;
        *)
          echo "unexpected nix call: $*" >&2
          exit 2
          ;;
      esac
    '')

    # nixos-rebuild build --flake <path>#<host>. The stand-in system is named
    # after the flake.lock and configuration it was built from.
    (pkgs.writeShellScriptBin "nixos-rebuild" ''
      if [ "$1 $2" != "build --flake" ]; then
        echo "unexpected nixos-rebuild call: $*" >&2
        exit 2
      fi
      [ ! -e ${ctl}/build-fails ] || exit 1
      src="''${3%%#*}"
      if [ -e ${ctl}/during-build ]; then
        . ${ctl}/during-build
      fi
      name="$(cat "$src/flake.lock" "$src/config.txt" | sha256sum | cut -c1-12)"
      system="${ctl}/systems/$name"
      mkdir -p "$system/bin"
      {
        echo "#!${pkgs.runtimeShell}"
        echo "echo \"\$1 $name\" >> ${ctl}/switches"
      } > "$system/bin/switch-to-configuration"
      chmod +x "$system/bin/switch-to-configuration"
      ln -sfn "$system" result
    '')

    # nix-env -p <profile> --set <system>
    (pkgs.writeShellScriptBin "nix-env" ''
      ln -sfn "$4" "$2"
      ln -sfn "$4" ${ctl}/current-system
    '')
  ];

  script = import ../modules/nixos/nightly-update/script.nix {
    inherit pkgs;
    user = "dustin";
    host = "felix";
    repo = "${root}/repo";
    otherHosts = {
      garfield = "nixosConfigurations.garfield.config.system.build.toplevel";
      macbook = "darwinConfigurations.aarch64-darwin.system";
    };
    userHome = "${root}/home";
    currentSystem = "${ctl}/current-system";
    systemProfile = "${ctl}/profile";
    lockFile = "${ctl}/lock";
    runtimeInputs = standIns ++ (with pkgs; [ coreutils git gnugrep util-linux ]);
  };
in
pkgs.runCommand "nightly-update" { nativeBuildInputs = [ pkgs.python3 pkgs.git ]; } ''
  rm -rf ${root}
  mkdir -p ${root}
  python3 ${./nightly-update.py} ${script}/bin/nixos-nightly-update ${root}
  touch $out
''
