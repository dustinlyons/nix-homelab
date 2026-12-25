{ config, pkgs, user, ... }:

# Nightly unattended NixOS flake update for felix. The script itself is
# ./nightly-update/script.nix, and checks/nightly-update.nix runs it against a
# scratch repository.
#
# It works in a temporary git worktree of main, so what is checked out or
# uncommitted in ~/src/nix-homelab neither blocks the update nor gets built:
#   1. Runs nix flake update and nix flake prefetch-inputs there, as dustin.
#   2. Test-builds .#<host>. If that fails, nothing is committed and the
#      system is not touched.
#   3. Evaluates the other hosts (garfield, the MacBook) against the new
#      flake.lock.
#   4. Commits flake.lock and fast-forwards main to that commit, unless main
#      moved during the run.
#   5. Pushes that commit to origin when the other hosts evaluate and it is
#      the only commit origin lacks. Other commits that are not on origin are
#      never pushed.
#   6. Switches to the built system when ~/src/nix-homelab is on main with no
#      uncommitted changes. Otherwise the running system may come from the
#      branch or the edits there, so it is left alone.
#
# The whole run is skipped only when flake.lock itself has uncommitted changes.
# Every skip, failure and update is reported as a desktop notification.
#
# Run manually anytime:   sudo systemctl start nixos-nightly-update
# View logs:              journalctl -u nixos-nightly-update -e
let
  nightlyUpdate = import ./nightly-update/script.nix {
    inherit pkgs user;
    host = config.networking.hostName;
    repo = "/home/${user}/src/nix-homelab";
    otherHosts = {
      garfield = "nixosConfigurations.garfield.config.system.build.toplevel";
      macbook = "darwinConfigurations.aarch64-darwin.system";
    };
  };
in
{
  systemd.services.nixos-nightly-update = {
    description = "Nightly nix flake update, test-build, commit, and nixos-rebuild switch";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${nightlyUpdate}/bin/nixos-nightly-update";
      TimeoutStartSec = "60min";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.nixos-nightly-update = {
    description = "Run nightly NixOS flake update and switch at 04:30";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "04:30";
      RandomizedDelaySec = "10m";
      Persistent = false;
    };
  };
}
