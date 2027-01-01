{ pkgs
, user
, host
, repo
  # Where the last result, the open Atlas ticket and a requested stop are kept.
  # The nightly-update command (cli.nix) reads and writes the same files.
, stateDir ? "${userHome}/.local/state/nixos-nightly-update"
, atlas ? "${userHome}/.local/bin/atlas"
  # Failed checks allowed before they stop until the next nightly run.
, maxFailedChecks ? 5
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
    jq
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
#
#   nixos-nightly-update              the nightly run (root)
#   nixos-nightly-update check [REF]  update the inputs and build REF (default:
#                                     main) the same way, but commit, push,
#                                     switch and report nothing (no root)
pkgs.writeShellApplication {
  name = "nixos-nightly-update";
  inherit runtimeInputs;
  text = ''
    set -euo pipefail

    mode=run
    ref=main
    if [ "$#" -gt 0 ]; then
      if [ "$1" != check ] || [ "$#" -gt 2 ]; then
        echo "Usage: nixos-nightly-update [check [REF]]" >&2
        exit 2
      fi
      mode=check
      ref="''${2:-main}"
    fi

    # A check works in its own worktree and changes nothing, so it needs no lock.
    if [ "$mode" = run ]; then
      exec 9>"${lockFile}"
      if ! flock -n 9; then
        echo "Another nixos-nightly-update run is already in progress; exiting."
        exit 0
      fi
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
      if [ "$EUID" -eq 0 ]; then
        runuser -u "${user}" -- env "''${env_args[@]}" "$@"
      else
        env "''${env_args[@]}" "$@"
      fi
    }

    user_nix() {
      as_user nix --extra-experimental-features 'nix-command flakes' "$@"
    }

    repo_git() {
      as_user git -C "${repo}" "$@"
    }

    state_read() {
      as_user cat "${stateDir}/$1" 2>/dev/null || true
    }

    state_write() {
      as_user mkdir -p "${stateDir}"
      printf '%s\n' "$2" | as_user tee "${stateDir}/$1" > /dev/null
    }

    # When a stop ends: shortly before the next nightly run.
    next_resume() {
      local at
      at="$(date -d '04:00' +%s)"
      if [ "$(date +%s)" -ge "$at" ]; then
        at="$(date -d 'tomorrow 04:00' +%s)"
      fi
      echo "$at"
    }

    stopped_until="$(state_read stopped-until | head -n 1)"
    if [[ "$stopped_until" =~ ^[0-9]+$ ]] && [ "$(date +%s)" -lt "$stopped_until" ]; then
      echo "Stopped until $(date -d "@$stopped_until" '+%a %b %-d %H:%M'): $(state_read stopped-until | tail -n +2)"
      echo "Do not try again before then. To lift the stop: nightly-update resume"
      [ "$mode" = run ] && exit 0
      exit 75
    fi

    # Keep the output of the step that is running, for the report if it fails.
    log=""
    logged() {
      "$@" 2>&1 | tee "$log"
    }

    # The first failed derivation with its last log lines, or else the end of
    # the output.
    excerpt() {
      [ -s "$log" ] || return 0
      { grep -a -m 1 -A 32 'error: Cannot build' "$log" || tail -n 40 "$log"; } | cut -c1-300 | sed 's/^/    /'
    }

    # record <file> <result> <detail>
    record() {
      state_write "$1" "$(printf 'Result: %s\nTime: %s\nCommit: %s\nDetail: %s\n%s' \
        "$2" "$(date '+%Y-%m-%d %H:%M')" "''${base:-unknown}" "$3" "''${4:-}")"
    }

    atlas_cli() {
      as_user timeout 90 "${atlas}" "$@"
    }

    ticket_status() {
      atlas_cli ticket show "$1" --json | jq -er '.task.status'
    }

    atlas_instructions() {
      cat ${./atlas-instructions.md}
    }

    # Ask Atlas to fix a failed run. An outage has one ticket: later failures are
    # added to it as notes. Work is started only on a ticket that is Ready or In
    # progress, so a ticket someone has put on hold stays on hold.
    atlas_result=""
    hand_off() {
      local stage="$1" detail="$2" output="$3" ticket status created report
      atlas_result="Atlas could not be asked to fix it."
      report="$(printf 'The run on %s stopped at: %s. %s\nCommit of main: %s\n\n%s' \
        "$(date '+%Y-%m-%d %H:%M')" "$stage" "$detail" "''${base:-unknown}" "$output")"

      ticket="$(state_read ticket)"
      status=""
      if [ -n "$ticket" ]; then
        status="$(ticket_status "$ticket")" || return 0
        case "$status" in
          Done | Canceled | Duplicate) ticket="" ;;
        esac
      fi

      if [ -z "$ticket" ]; then
        created="$(atlas_cli ticket create --json \
          --title "The nightly software update on ${host} is failing" \
          --prefix ATL --org sre --type ops --priority 2 --status Ready --labels nixos \
          --area "Platform & Infrastructure" --actor "nixos-nightly-update" \
          --problem "The nightly NixOS update on ${host} failed, so ${host} is not getting software updates. Nothing was changed on the running system unless the report below says the switch failed." \
          --root-cause "$report" \
          --repro "Run: nightly-update check" \
          --fix "$(atlas_instructions)" \
          --criterion "nightly-update check passes for the commit with the fix, or for main when no change was needed" \
          --criterion "Every workaround that was added names an open Obligation to remove it" \
          --criterion "A nightly update on ${host} completes")" || return 0
        ticket="$(jq -er '.task.ref' <<< "$created")" || return 0
        state_write ticket "$ticket"
        # The Infrastructure agent gets a worktree of this repository.
        if ! atlas_cli ticket update "$ticket" --agent infra > /dev/null; then
          atlas_result="$ticket was created, but no agent was started."
          return 0
        fi
        status=Ready
      elif ! atlas_cli ticket note "$ticket" "$report" --actor "nixos-nightly-update" > /dev/null; then
        return 0
      fi

      case "$status" in
        Ready | "In progress")
          if atlas_cli ticket start "$ticket"; then
            atlas_result="Atlas is working on it in $ticket."
          else
            atlas_result="$ticket has the details, but its agent did not start."
          fi
          ;;
        *) atlas_result="Added to $ticket, which is $status, so no agent was started." ;;
      esac
    }

    # Tell the ticket of an outage that the update works again.
    close_out() {
      local ticket
      ticket="$(state_read ticket)"
      [ -n "$ticket" ] || return 0
      if atlas_cli ticket note "$ticket" "The update on ${host} completed on $(date '+%Y-%m-%d %H:%M'). $1" --actor "nixos-nightly-update" > /dev/null; then
        as_user rm -f "${stateDir}/ticket"
      fi
    }

    # fail <stage> <notification title> <detail>
    fail() {
      local output resume count
      output="$(excerpt || true)"
      echo "$2: $3"
      if [ "$mode" = check ]; then
        record last-check "failed at: $1" "$3" "$output" || true
        resume="$(next_resume)"
        count=1
        if [ "$(state_read failed-checks | cut -d ' ' -f 1)" = "$resume" ]; then
          count=$(( $(state_read failed-checks | cut -d ' ' -f 2) + 1 ))
        fi
        state_write failed-checks "$resume $count"
        if [ "$count" -ge ${toString maxFailedChecks} ]; then
          state_write stopped-until "$(printf '%s\n%s' "$resume" "$count checks failed")"
          echo "$count checks have failed since the last nightly run. Stopped until $(date -d "@$resume" '+%a %b %-d %H:%M')."
        fi
        exit 1
      fi
      record last-run "failed at: $1" "$3" "$output" || true
      hand_off "$1" "$3" "$output" || true
      echo "$atlas_result"
      report critical "$2" "$3 $atlas_result See: nightly-update status"
      exit 1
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

    if [ "$mode" = check ] && [ "$ref" != main ]; then
      # HEAD and the like mean the worktree of this repository that the command
      # is run in.
      from="${repo}"
      if [ "$(as_user git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = "$(repo_git rev-parse --path-format=absolute --git-common-dir)" ]; then
        from="$PWD"
      fi
      if ! base="$(as_user git -C "$from" rev-parse --verify --quiet "$ref^{commit}")"; then
        echo "$ref is not a commit in ${repo}." >&2
        exit 2
      fi
      untracked="$(repo_git diff "main...$base" -- '*.nix' | grep -E '^\+ *# WORKAROUND' | grep -vE 'OBL-[0-9]+' || true)"
      if [ -n "$untracked" ]; then
        echo "These workarounds do not name the Obligation that will remove them:"
        echo "$untracked"
        echo "Register one and write it as: # WORKAROUND(ATL-1, OBL-2): reason"
        exit 1
      fi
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

    if [ "$mode" = run ] && [ -n "$main_wt" ] && ! as_user git -C "$main_wt" diff --quiet HEAD -- flake.lock; then
      echo "Skipping nightly update: flake.lock has uncommitted changes in $main_wt."
      notify critical "NixOS nightly update skipped" "flake.lock has uncommitted changes in $main_wt. Commit or discard them, then run: sudo systemctl start nixos-nightly-update"
      exit 0
    fi

    # Update and build in a temporary worktree of main, so the checkout is not
    # touched and its uncommitted changes are not built.
    work="$(as_user mktemp -d --tmpdir nixos-nightly.XXXXXX)"
    src="$work/src"
    log="$work/log"
    cleanup() {
      repo_git worktree remove --force "$src" 2>/dev/null || true
      rm -rf "$work"
      repo_git worktree prune 2>/dev/null || true
    }
    trap cleanup EXIT

    repo_git worktree add --quiet --detach "$src" "$base"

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

    today="$(date +%Y-%m-%d)"
    attempt=1
    while true; do
      echo "Running nix flake update in a temporary worktree of $ref ($base)..."
      if ! (cd "$src" && logged user_nix flake update); then
        fail "nix flake update" "NixOS nightly update failed" "nix flake update failed; nothing was committed."
      fi

      lock_changed=0
      if ! as_user git -C "$src" diff --quiet -- flake.lock; then
        lock_changed=1
      else
        echo "flake.lock unchanged; checking whether $ref differs from ${currentSystem}..."
      fi

      echo "Prefetching flake inputs as ${user}..."
      if ! (cd "$src" && logged user_nix flake prefetch-inputs); then
        fail "nix flake prefetch-inputs" "NixOS nightly update failed" "flake prefetch-inputs failed; nothing was committed."
      fi

      echo "Test-building .#${host}..."
      if ! (cd "$work" && logged as_user nixos-rebuild build --flake "$src#${host}"); then
        if [ "$lock_changed" -eq 1 ]; then
          fail "build of ${host}" "NixOS nightly build failed" "Build of .#${host} failed with the new flake.lock; nothing was committed."
        else
          fail "build of ${host}" "NixOS nightly build failed" "Build of .#${host} failed on $ref."
        fi
      fi

      if [ ! -e "$work/result" ]; then
        fail "build of ${host}" "NixOS nightly build failed" "Build of .#${host} produced no result link; nothing was committed."
      fi

      built_system="$(readlink -f "$work/result")"
      current_system="$(readlink -f "${currentSystem}")"

      if [ "$mode" = run ] && [ "$lock_changed" -eq 0 ] && [ "$built_system" = "$current_system" ]; then
        echo "flake.lock unchanged and .#${host} already matches ${currentSystem} ($current_system); already up to date."
        record last-run "already up to date" "No new inputs."
        close_out "It was already up to date."
        exit 0
      fi

      broken=()
      if [ "$lock_changed" -eq 1 ]; then
        # The other hosts are not built here, but a lock they no longer evaluate
        # against is not pushed to them.
        other_hosts=(${pkgs.lib.escapeShellArgs (pkgs.lib.mapAttrsToList (name: attr: "${name}=${attr}") otherHosts)})
        for entry in "''${other_hosts[@]}"; do
          name="''${entry%%=*}"
          echo "Evaluating $name against the new flake.lock..."
          if ! user_nix eval --raw "$src#''${entry#*=}.drvPath" > /dev/null; then
            echo "$name does not evaluate against the new flake.lock."
            broken+=("$name")
          fi
        done
      fi

      if [ "$mode" = check ]; then
        detail="Built $built_system."
        if [ "''${#broken[@]}" -gt 0 ]; then
          detail="$detail Does not evaluate for: ''${broken[*]}."
        fi
        record last-check "passed" "$detail"
        echo "Check passed for $ref. $detail Nothing was committed or switched."
        exit 0
      fi

      [ "$lock_changed" -eq 1 ] || break

      echo "Build succeeded. Committing flake.lock..."
      as_user git -C "$src" add flake.lock
      if ! logged as_user git -C "$src" commit --quiet -m "chore: nightly flake update ($today)"; then
        fail "committing flake.lock" "NixOS nightly update failed" "Could not commit the new flake.lock."
      fi
      new="$(as_user git -C "$src" rev-parse HEAD)"

      if logged land; then
        break
      fi
      if [ "$(repo_git rev-parse refs/heads/main)" = "$base" ]; then
        fail "committing flake.lock" "NixOS nightly update failed" "Could not move main to the new flake.lock commit, so the system was not switched."
      fi
      if [ "$attempt" -ge 3 ]; then
        fail "committing flake.lock" "NixOS nightly update failed" "main moved during each of $attempt builds, so the new flake.lock was not committed and the system was not switched."
      fi
      # What was tested is no longer what main has, so test the new main.
      attempt=$((attempt + 1))
      base="$(repo_git rev-parse refs/heads/main)"
      echo "main moved during the run; starting again from $base (attempt $attempt)..."
      as_user git -C "$src" checkout --quiet --force --detach "$base"
      rm -f "$work/result"
    done

    if [ "$lock_changed" -eq 1 ]; then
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

    if [ "$built_system" = "$current_system" ]; then
      echo "flake.lock committed; .#${host} already matches ${currentSystem} ($current_system), skipping switch."
      report normal "NixOS flake.lock updated ($today)" "Flake inputs updated and committed; running system was already up to date."
      record last-run "updated" "flake.lock was committed; the running system already matched."
      close_out "flake.lock was committed; the running system already matched."
      exit 0
    fi

    if [ -n "$switch_blocker" ]; then
      echo "Not switching: $switch_blocker."
      record last-run "built, not switched" "$switch_blocker."
      close_out "The build works again, but the system was not switched: $switch_blocker."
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
           && logged "$built_system/bin/switch-to-configuration" switch; }; then
      if [ "$lock_changed" -eq 1 ]; then
        fail "switching to the new system" "NixOS nightly switch failed" "flake.lock committed, but switching to the new system failed."
      else
        fail "switching to the new system" "NixOS nightly switch failed" "Switching to the new system failed for .#${host}."
      fi
    fi

    record last-run "updated and switched" "Now running $built_system."
    close_out "The new system is running."
    if [ "$lock_changed" -eq 1 ]; then
      report normal "NixOS updated ($today)" "Flake updated, committed, and switched to the new generation."
    else
      report normal "NixOS updated ($today)" "Switched to new generation from local main."
    fi
    echo "Nightly update and switch completed successfully."
  '';
}
