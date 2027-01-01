{ pkgs
, user
, host
, repo
  # The script that the service runs (script.nix).
, script
, userHome ? "/home/${user}"
, stateDir ? "${userHome}/.local/state/nixos-nightly-update"
, atlas ? "${userHome}/.local/bin/atlas"
, runtimeInputs ? with pkgs; [ coreutils git gnugrep systemd ]
}:

# The nightly-update command: run, test, inspect or stop the nightly update from
# any directory. `nix run .#nightly-update` runs the same program.
pkgs.writeShellApplication {
  name = "nightly-update";
  inherit runtimeInputs;
  text = ''
    unit=nixos-nightly-update.service
    state="${stateDir}"

    usage() {
      cat <<'TEXT'
    Usage: nightly-update [COMMAND]

      run            Start the nightly update service now and follow its log:
                     update, build, commit flake.lock and switch (default)
      check [REF]    Update the inputs and build REF (default: main) with the same
                     code, but commit, push and switch nothing. Needs no root.
      status         Show the last results, the Atlas ticket, a stop and the
                     workarounds on main
      stop [REASON]  Refuse runs and checks until shortly before the next nightly run
      resume         Lift a stop
      logs           Show the service's log
    TEXT
    }

    stopped_until() {
      local at
      at="$(head -n 1 "$state/stopped-until" 2>/dev/null || true)"
      if [[ "$at" =~ ^[0-9]+$ ]] && [ "$(date +%s)" -lt "$at" ]; then
        echo "$(date -d "@$at" '+%a %b %-d %H:%M') ($(tail -n +2 "$state/stopped-until"))"
      fi
    }

    need_host() {
      if [ "$(cat /proc/sys/kernel/hostname)" != "${host}" ]; then
        echo "The nightly update runs on ${host} only." >&2
        exit 1
      fi
    }

    run() {
      need_host
      local stopped follower result=0
      stopped="$(stopped_until)"
      if [ -n "$stopped" ]; then
        echo "Stopped until $stopped. To lift the stop: nightly-update resume"
        exit 75
      fi
      if [ "$(systemctl show -p ActiveState --value "$unit")" = activating ]; then
        echo "The update is already running. Follow it with: journalctl -u $unit -f"
        exit 75
      fi
      if ! systemctl show -p ExecStart --value "$unit" | grep -qF "${script}/"; then
        echo "Note: the installed service differs from this version of the script. The installed one runs."
      fi
      # Without a terminal, systemctl asks for the password in a desktop dialog.
      local start=(systemctl start "$unit")
      if [ -t 0 ]; then
        /run/wrappers/bin/sudo -v
        start=(/run/wrappers/bin/sudo "''${start[@]}")
      fi
      journalctl -u "$unit" -f -n 0 -o cat &
      follower=$!
      "''${start[@]}" || result=$?
      sleep 1
      kill "$follower" 2>/dev/null || true
      echo
      status
      return "$result"
    }

    status() {
      local stopped ticket file
      if [ "$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)" = activating ]; then
        echo "Running now: yes"
      else
        echo "Running now: no"
      fi
      stopped="$(stopped_until)"
      if [ -n "$stopped" ]; then echo "Stopped: until $stopped"; else echo "Stopped: no"; fi
      ticket="$(cat "$state/ticket" 2>/dev/null || true)"
      echo "Atlas ticket: ''${ticket:-none}"
      for file in last-run last-check; do
        echo
        echo "== $file"
        cat "$state/$file" 2>/dev/null || echo "none recorded"
      done
      echo
      echo "== workarounds on main"
      git -C "${repo}" grep -hE '^ *# WORKAROUND' main -- '*.nix' || echo "none"
    }

    stop() {
      local reason="''${*:-no reason given}" at ticket
      at="$(date -d '04:00' +%s)"
      if [ "$(date +%s)" -ge "$at" ]; then
        at="$(date -d 'tomorrow 04:00' +%s)"
      fi
      mkdir -p "$state"
      printf '%s\n%s\n' "$at" "$reason" > "$state/stopped-until"
      echo "Stopped until $(stopped_until)."
      ticket="$(cat "$state/ticket" 2>/dev/null || true)"
      if [ -n "$ticket" ]; then
        timeout 90 "${atlas}" ticket note "$ticket" "Work on the nightly update is stopped until $(stopped_until). Do not run another check before then." \
          || echo "Could not add the stop to $ticket."
      fi
    }

    command="''${1:-run}"
    [ "$#" -eq 0 ] || shift
    case "$command" in
      run) run ;;
      check)
        need_host
        exec ${script}/bin/nixos-nightly-update check "$@"
        ;;
      status) status ;;
      stop) stop "$@" ;;
      resume)
        rm -f "$state/stopped-until" "$state/failed-checks"
        echo "Runs and checks are allowed."
        ;;
      logs) exec journalctl -u "$unit" -e ;;
      help | -h | --help) usage ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
  '';
}
