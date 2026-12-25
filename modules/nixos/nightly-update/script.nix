{ pkgs
, user
, host
, repo
  # name -> flake attribute of a derivation. Each one is evaluated, not built,
  # against the new flake.lock.
, otherHosts ? { }
, userHome ? "/home/${user}"
, currentSystem ? "/run/current-system"
, systemProfile ? "/nix/var/nix/profiles/system"
, lockFile ? "/run/nixos-nightly-update.lock"
, runtimeInputs ? with pkgs; [
    coreutils
    git
    gnugrep
    libnotify
    nix
    nixos-rebuild
    openssh
    util-linux
  ]
}:

# The nightly update script. modules/nixos/nightly-update.nix describes what it
# does and runs it on a timer. The paths and tools are arguments so that
# checks/nightly-update.nix can run it against a scratch repository.
pkgs.writeShellApplication {
  name = "nixos-nightly-update";
  inherit runtimeInputs;
  text = ''
    set -euo pipefail

    exec 9>"${lockFile}"
    if ! flock -n 9; then
      echo "Another nixos-nightly-update run is already in progress; exiting."
      exit 0
    fi

    uid="$(id -u "${user}")"
    user_home="${userHome}"
    ssh_sock=""
    for candidate in \
      "/run/user/$uid/gcr/ssh" \
      "/run/user/$uid/ssh-agent.socket" \
      "/run/user/$uid/openssh_agent" \
      "/run/user/$uid/gnupg/S.gpg-agent.ssh"; do
      if [ -S "$candidate" ]; then
        ssh_sock="$candidate"
        break
      fi
    done

    as_user() {
      local env_args=(
        "HOME=$user_home"
        "USER=${user}"
        "XDG_RUNTIME_DIR=/run/user/$uid"
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus"
        "PATH=$PATH:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin"
      )
      if [ -n "$ssh_sock" ]; then
        env_args+=("SSH_AUTH_SOCK=$ssh_sock")
      fi
      runuser -u "${user}" -- env "''${env_args[@]}" "$@"
    }

    user_nix() {
      as_user nix --extra-experimental-features 'nix-command flakes' "$@"
    }

    repo_git() {
      as_user git -C "${repo}" "$@"
    }

    notify() {
      local urgency="$1"
      local title="$2"
      local body="$3"
      as_user notify-send --urgency="$urgency" --app-name="NixOS Update" "$title" "$body" || true
    }

    # Like notify, with the notes about the push added to the body. A note that
    # needs attention makes the notification critical.
    notes=()
    attention=0
    report() {
      local urgency="$1"
      local body="$3"
      if [ "''${#notes[@]}" -gt 0 ]; then
        body="$body ''${notes[*]}"
      fi
      if [ "$attention" -eq 1 ]; then
        urgency=critical
      fi
      notify "$urgency" "$2" "$body"
    }

    if [ ! -d "${repo}/.git" ]; then
      echo "Repo not found at ${repo}; skipping."
      notify critical "NixOS nightly update skipped" "Repo not found at ${repo}."
      exit 0
    fi

    if ! base="$(repo_git rev-parse --verify --quiet refs/heads/main)"; then
      echo "Skipping nightly update: ${repo} has no 'main' branch."
      notify critical "NixOS nightly update skipped" "${repo} has no 'main' branch."
      exit 0
    fi

    # The worktree that has main checked out, if there is one. The lock commit
    # is fast-forwarded there, so that its files follow the branch.
    repo_git worktree prune
    main_wt=""
    wt=""
    while IFS= read -r line; do
      case "$line" in
        "worktree "*) wt="''${line#worktree }" ;;
        "branch refs/heads/main") main_wt="$wt" ;;
      esac
    done < <(repo_git worktree list --porcelain)

    if [ -n "$main_wt" ] && ! as_user git -C "$main_wt" diff --quiet HEAD -- flake.lock; then
      echo "Skipping nightly update: flake.lock has uncommitted changes in $main_wt."
      notify critical "NixOS nightly update skipped" "flake.lock has uncommitted changes in $main_wt. Commit or discard them, then run: sudo systemctl start nixos-nightly-update"
      exit 0
    fi

    # The system is switched only when the checkout is on main with nothing
    # uncommitted, because only then is the running system known to come from
    # main. Otherwise it may have been built from the branch or the edits in
    # the checkout, and switching to main would undo them. The lock is updated
    # either way.
    switch_blocker=""
    branch="$(repo_git symbolic-ref --quiet --short HEAD || true)"
    if [ "$branch" != "main" ]; then
      switch_blocker="${repo} is not on main (''${branch:-detached HEAD})"
    elif [ -n "$(repo_git status --porcelain --untracked-files=no)" ]; then
      switch_blocker="${repo} has uncommitted changes"
    fi

    # Update and build in a temporary worktree of main, so the checkout is not
    # touched and its uncommitted changes are not built.
    work="$(as_user mktemp -d --tmpdir nixos-nightly.XXXXXX)"
    src="$work/src"
    cleanup() {
      repo_git worktree remove --force "$src" 2>/dev/null || true
      rm -rf "$work"
      repo_git worktree prune 2>/dev/null || true
    }
    trap cleanup EXIT

    repo_git worktree add --quiet --detach "$src" "$base"

    echo "Running nix flake update in a temporary worktree of main ($base)..."
    if ! (cd "$src" && user_nix flake update); then
      notify critical "NixOS nightly update failed" "nix flake update failed; nothing was committed. See: journalctl -u nixos-nightly-update"
      exit 1
    fi

    lock_changed=0
    if ! as_user git -C "$src" diff --quiet -- flake.lock; then
      lock_changed=1
    else
      echo "flake.lock unchanged; checking whether main differs from ${currentSystem}..."
    fi

    echo "Prefetching flake inputs as ${user}..."
    if ! (cd "$src" && user_nix flake prefetch-inputs); then
      notify critical "NixOS nightly update failed" "flake prefetch-inputs failed; nothing was committed. See: journalctl -u nixos-nightly-update"
      exit 1
    fi

    echo "Test-building .#${host}..."
    if ! (cd "$work" && as_user nixos-rebuild build --flake "$src#${host}"); then
      if [ "$lock_changed" -eq 1 ]; then
        notify critical "NixOS nightly build failed" "Build of .#${host} failed with the new flake.lock; nothing was committed. See: journalctl -u nixos-nightly-update"
      else
        notify critical "NixOS nightly build failed" "Build of .#${host} failed on main. See: journalctl -u nixos-nightly-update"
      fi
      exit 1
    fi

    if [ ! -e "$work/result" ]; then
      notify critical "NixOS nightly build failed" "Build of .#${host} produced no result link; nothing was committed. See: journalctl -u nixos-nightly-update"
      exit 1
    fi

    built_system="$(readlink -f "$work/result")"
    current_system="$(readlink -f "${currentSystem}")"
    today="$(date +%Y-%m-%d)"

    if [ "$lock_changed" -eq 0 ] && [ "$built_system" = "$current_system" ]; then
      echo "flake.lock unchanged and .#${host} already matches ${currentSystem} ($current_system); already up to date."
      exit 0
    fi

    if [ "$lock_changed" -eq 1 ]; then
      # The other hosts are not built here, but a lock they no longer evaluate
      # against is not pushed to them.
      other_hosts=(${pkgs.lib.escapeShellArgs (pkgs.lib.mapAttrsToList (name: attr: "${name}=${attr}") otherHosts)})
      broken=()
      for entry in "''${other_hosts[@]}"; do
        name="''${entry%%=*}"
        echo "Evaluating $name against the new flake.lock..."
        if ! user_nix eval --raw "$src#''${entry#*=}.drvPath" > /dev/null; then
          echo "$name does not evaluate against the new flake.lock."
          broken+=("$name")
        fi
      done

      echo "Build succeeded. Committing flake.lock..."
      as_user git -C "$src" add flake.lock
      if ! as_user git -C "$src" commit --quiet -m "chore: nightly flake update ($today)"; then
        notify critical "NixOS nightly update failed" "Could not commit the new flake.lock. See: journalctl -u nixos-nightly-update"
        exit 1
      fi
      new="$(as_user git -C "$src" rev-parse HEAD)"

      # Move main to the new commit, but only if main is still where this run
      # started.
      land() {
        [ "$(repo_git rev-parse refs/heads/main)" = "$base" ] || return 1
        if [ -n "$main_wt" ]; then
          as_user git -C "$main_wt" merge --quiet --ff-only "$new"
        else
          repo_git update-ref -m "nightly flake update" refs/heads/main "$new" "$base"
        fi
      }
      if ! land; then
        echo "main moved during the run; the new flake.lock was not committed to it."
        notify critical "NixOS nightly update failed" "main moved during the run, so the new flake.lock was not committed and the system was not switched. Run it again: sudo systemctl start nixos-nightly-update"
        exit 1
      fi

      # Push only this run's commit. If main already had commits that origin
      # lacks, publishing them is left to whoever made them.
      upstream="$(repo_git rev-parse --verify --quiet refs/remotes/origin/main || true)"
      if [ "''${#broken[@]}" -gt 0 ]; then
        notes+=("Not pushed, because the new flake.lock does not evaluate for: ''${broken[*]}.")
        attention=1
      elif [ "$upstream" != "$base" ]; then
        notes+=("Not pushed, because main already had commits that are not on origin.")
      elif repo_git push --quiet origin "$new:refs/heads/main"; then
        echo "Pushed the flake.lock commit to origin."
      else
        notes+=("git push failed, so main is ahead of origin.")
        attention=1
      fi
    fi

    if [ "$built_system" = "$current_system" ]; then
      echo "flake.lock committed; .#${host} already matches ${currentSystem} ($current_system), skipping switch."
      report normal "NixOS flake.lock updated ($today)" "Flake inputs updated and committed; running system was already up to date."
      exit 0
    fi

    if [ -n "$switch_blocker" ]; then
      echo "Not switching: $switch_blocker."
      if [ "$lock_changed" -eq 1 ]; then
        report critical "NixOS nightly switch skipped" "flake.lock was updated and committed, but the system was not switched: $switch_blocker. To switch: nix run .#build-switch"
      else
        report critical "NixOS nightly switch skipped" "main differs from the running system, but the system was not switched: $switch_blocker. To switch: nix run .#build-switch"
      fi
      exit 0
    fi

    echo "Switching to new generation (.#${host}: $current_system -> $built_system)..."
    # Activate the system already built above rather than re-evaluating the flake
    # as root: libgit2 refuses to open the ${user}-owned repo as root ("not owned
    # by current user"), which made nixos-rebuild switch --flake fail.
    if ! { nix-env -p "${systemProfile}" --set "$built_system" \
           && "$built_system/bin/switch-to-configuration" switch; }; then
      if [ "$lock_changed" -eq 1 ]; then
        report critical "NixOS nightly switch failed" "flake.lock committed, but switching to the new system failed. See: journalctl -u nixos-nightly-update"
      else
        report critical "NixOS nightly switch failed" "Switching to the new system failed for .#${host}. See: journalctl -u nixos-nightly-update"
      fi
      exit 1
    fi

    if [ "$lock_changed" -eq 1 ]; then
      report normal "NixOS updated ($today)" "Flake updated, committed, and switched to the new generation."
    else
      report normal "NixOS updated ($today)" "Switched to new generation from local main."
    fi
    echo "Nightly update and switch completed successfully."
  '';
}
