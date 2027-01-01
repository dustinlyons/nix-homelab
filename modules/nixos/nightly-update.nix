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
#   4. Commits flake.lock and fast-forwards main to that commit. If main moved
#      during the run, starts again from the new main, up to three times.
#   5. Pushes that commit to origin when the other hosts evaluate and it is
#      the only commit origin lacks. Other commits that are not on origin are
#      never pushed.
#   6. Switches to the built system when ~/src/nix-homelab is on main with no
#      uncommitted changes. Otherwise the running system may come from the
#      branch or the edits there, so it is left alone.
#
# The whole run is skipped only when flake.lock itself has uncommitted changes.
# Every skip, failure and update is reported as a desktop notification. A
# failure is also handed to Atlas as a ticket (./nightly-update/atlas-instructions.md
# is what its agent is told). One ticket covers an outage, however many nights it
# lasts, and work starts only if that ticket is Ready or In progress.
#
# The nightly-update command (./nightly-update/cli.nix) works in any directory:
#   nightly-update          run the service now
#   nightly-update check    the same update and build, changing nothing
#   nightly-update status   last results, Atlas ticket, stop, workarounds
#   nightly-update stop     refuse runs and checks until the next nightly run
#   nightly-update logs
let
  host = config.networking.hostName;
  repo = "/home/${user}/src/nix-homelab";
  nightlyUpdate = import ./nightly-update/script.nix {
    inherit pkgs user host repo;
    otherHosts = {
      garfield = "nixosConfigurations.garfield.config.system.build.toplevel";
      macbook = "darwinConfigurations.aarch64-darwin.system";
    };
  };
  cli = import ./nightly-update/cli.nix {
    inherit pkgs user host repo;
    script = nightlyUpdate;
  };
in
{
  environment.systemPackages = [ cli ];

  # For `nix run .#nightly-update` (flake.nix).
  system.build.nightlyUpdate = cli;

  systemd.services.nixos-nightly-update = {
    description = "Nightly nix flake update, test-build, commit, and nixos-rebuild switch";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # This service runs the switch. Without these, a switch that changes or
    # removes the service stops it, which kills the switch partway through.
    restartIfChanged = false;
    unitConfig.X-StopOnRemoval = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${nightlyUpdate}/bin/nixos-nightly-update";
      # Up to three builds, if main moves during the run.
      TimeoutStartSec = "120min";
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
