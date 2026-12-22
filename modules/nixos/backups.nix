{ config, pkgs, lib, ... }:

let
  user = "dustin";

  # The rev-ops checkout is the off-box target: it already holds RECOVERY.md, and garfield already authenticates to GitHub
  # as ${user}. Nothing new has to be trusted for this to reach a second site.
  repo = "/home/${user}/.local/share/src/rev-ops";

  # age recipients for everything that can't be committed in the clear.
  #
  # The first key is the one that matters: it is present on BOTH felix and
  # garfield today (verified — same key, same comment, both machines), so an
  # encrypted backup stays readable after this host is gone. That is the whole
  # point, and it is why the list does not stop at the host key.
  #
  # The second is the off-box anchor named in nix-secrets/secrets.nix. It is
  # included so these backups become readable the moment that key resurfaces;
  # it is deliberately NOT the only personal recipient, because as of
  # 2026-08-31 that private key could not be found on either machine.
  #
  # The third lets garfield itself decrypt without a human, for a same-host
  # restore (service corruption rather than hardware loss).
  ageRecipients = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAMa1s9TGyJktClvNLvvC1OHQwwXmS81Pr/qFyTiMzbi dustin@dlyons.dev"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO/RZ2j8AcRxzlkW0C4A/nABQbR/7ie5nrBXm/aZ6PpS dustin@dlyons.dev"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJsWsJX0vAXLYYGhNT6adRRz4iHJahpvMPE+5BLse3Bz root@nixos"
  ];
  ageArgs = lib.concatMapStringsSep " " (k: "-r ${lib.escapeShellArg k}") ageRecipients;

  backupScript = pkgs.writeShellApplication {
    name = "gtm-backup";
    runtimeInputs = with pkgs; [
      age
      coreutils
      git
      gnutar
      gzip
      # git pushes over SSH; without this every push failed ("cannot run ssh").
      openssh
      util-linux
    ];
    text = ''
      REPO=${lib.escapeShellArg repo}
      BACKUPS="$REPO/backups"

      if [ ! -d "$REPO/.git" ]; then
        echo "No git checkout at $REPO — nothing to back up into." >&2
        exit 1
      fi

      mkdir -p "$BACKUPS"
      WORK=$(mktemp -d)
      trap 'rm -rf "$WORK"' EXIT

      # age output is randomised per run, so re-encrypting unchanged input
      # would produce a new ciphertext — and a pointless commit — every night.
      # Encrypt only when the plaintext's hash actually moved.
      encrypt_if_changed() {
        local plain="$1" out="$2" sum
        sum=$(sha256sum < "$plain" | cut -d' ' -f1)
        if [ -f "$out" ] && [ -f "$out.sha256" ] && [ "$(cat "$out.sha256")" = "$sum" ]; then
          echo "  = $(basename "$out") unchanged"
          return
        fi
        age ${ageArgs} -o "$out" < "$plain"
        printf '%s\n' "$sum" > "$out.sha256"
        echo "  + $(basename "$out")"
      }

      # ---- 1. Home Assistant state --------------------------------------
      # .storage is the irreplaceable part: the login, the UniFi Protect
      # config entry (which is where the Protect credentials actually live —
      # secrets.yaml was never created), and the entity registry that makes
      # camera.garage resolve to a real camera.
      #
      # Excluded on purpose: deps/ and tts/ are rebuildable caches, and the
      # recorder database is disposable sensor history that would otherwise be
      # copied mid-write from a running SQLite file.
      if [ -d /var/lib/hass ]; then
        echo "Archiving Home Assistant state..."
        tar -czf "$WORK/hass.tar.gz" -C /var/lib/hass \
          --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' \
          --exclude=deps --exclude=tts --exclude=garage-snapshots \
          --exclude='*.log' --exclude='*.log.*' --exclude='*.fault' \
          --exclude='home-assistant_v2.db*' --exclude='.ha_run.lock' \
          .
        encrypt_if_changed "$WORK/hass.tar.gz" "$BACKUPS/home-assistant.tar.gz.age"
      fi

      # ---- 2. Credential inventory ---------------------------------------
      # secrets.md is gitignored, which is correct — but it is also the one
      # file RECOVERY.md lists as a prerequisite, so in plaintext-only form it
      # was the gap in an otherwise complete plan. Encrypted, it can travel.
      if [ -f "$REPO/secrets.md" ]; then
        encrypt_if_changed "$REPO/secrets.md" "$BACKUPS/secrets.md.age"
      fi

      # ---- 3. Commit and push --------------------------------------------
      chown -R ${user}:users "$BACKUPS"

      # Explicit paths, never `add -A`: the checkout carries untracked network
      # diagrams and a gitignored secrets.md that must not be swept in.
      runuser -u ${user} -- git -C "$REPO" add backups

      if runuser -u ${user} -- git -C "$REPO" diff --cached --quiet; then
        echo "No changes to commit."
        exit 0
      fi

      runuser -u ${user} -- git -C "$REPO" \
        commit -q -m "backup: automated export from garfield"
      echo "Committed."

      if runuser -u ${user} -- git -C "$REPO" push -q origin HEAD; then
        echo "Pushed to origin."
      else
        echo "PUSH FAILED — the commit is local only, off-box copy is stale." >&2
        exit 1
      fi
    '';
  };
in
{
  # ========================================
  # Home Assistant backups
  # ========================================
  # Everything on this host that `nixos-rebuild` cannot recreate, pushed to a
  # second site nightly.
  #
  # n8n was retired on 2026-12-22 (ATL-428). Its last workflow exports and
  # database dump stay in rev-ops (workflows/, backups/n8n-db.sql.gz.age).
  # Reading the credentials in that dump needs n8n-encryption-key.age from
  # nix-secrets, so keep that file.
  #
  # Restore path: RECOVERY.md in the rev-ops repo.
  #
  # NOT covered here, because it is not this host's state: the UDM's port
  # forwards, its static DNS record for jenkins.dlyons.dev, and the DHCP
  # reservation for this machine's address. Those survive a garfield failure,
  # but must be re-pointed at whatever replaces it.

  systemd.services.gtm-backup = {
    description = "Back up Home Assistant state to rev-ops";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe backupScript;
      # Root: reads /var/lib/hass and drops to ${user} for git (whose SSH key is what GitHub already trusts).
      User = "root";
    };
  };

  systemd.timers.gtm-backup = {
    description = "Nightly Home Assistant backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      # Catch up after downtime rather than silently skipping a night.
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };
}
