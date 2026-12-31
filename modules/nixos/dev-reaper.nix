{ pkgs, ... }:

let
  # Kills dev processes that nothing uses any more:
  #
  # 1. Dev servers (node, php, bun, esbuild) whose working directory is a
  #    worktree under ~/src/.worktrees that has been deleted. Removing a
  #    worktree doesn't stop its Vite or `php -S`; in Oct 2026 three Vite
  #    servers in deleted worktrees held 6 GB for three weeks. Shells, tmux and
  #    claude sessions are never touched, only the commands listed below.
  #
  # 2. atlas-idea's throwaway demo Postgres clusters (`atlas-demo-pg-*`, or
  #    ~/.cache/atlas/demo-pg) that the user's systemd has adopted, meaning
  #    the atlas-server that started them is gone, and that are over 12 hours
  #    old. `pg_ctl start` detaches them; 132 of these held 5 GB.
  #
  # 3. Throwaway MariaDB servers whose data directory is under /tmp, started for
  #    a test or a code review and left running. In Dec 2026 five of them held
  #    1.2 GB of swap for two days. One is stopped only when all of this holds:
  #      - systemd has adopted it, so whatever started it is gone
  #      - it has run for over 12 hours, with no write to its data directory in
  #        that time and no client connected now
  #      - no systemd service of its own, and nothing else still running in the
  #        terminal session it came from
  #      - no other process mentions its directory, socket or port
  #    When a check fails to run, the server is kept. It gets SIGTERM (MariaDB's
  #    normal shutdown) and never SIGKILL, and its files are left in place.
  #
  # Every kill is logged: journalctl --user -u dev-reaper
  # Dry run: dev-reaper --dry-run
  dev-reaper = pkgs.writeShellApplication {
    name = "dev-reaper";
    runtimeInputs = with pkgs; [ procps coreutils findutils gnugrep gnused iproute2 ];
    text = ''
      dry=0
      [ "''${1:-}" = "--dry-run" ] && dry=1
      worktrees="$HOME/src/.worktrees/"
      uid=$(id -u)
      # Only the VM test (checks/dev-reaper.nix) sets this.
      mariadb_min_age=''${DEV_REAPER_MARIADB_MIN_AGE:-43200}
      killed=()
      stopping=()
      dirs=()

      reap() { # signal pid reason
        echo "$3: pid $2 ($(ps -o args= -p "$2" | cut -c1-160))"
        [ "$dry" = 1 ] && return
        if kill "-$1" "$2" 2>/dev/null; then killed+=("$2"); fi
      }

      # Matched on the executable, not the process name: Node 24 names its
      # main thread "MainThread", and npm and npx run as node.
      for p in $(pgrep -u "$uid" .); do
        cwd=$(readlink "/proc/$p/cwd" 2>/dev/null) || continue
        case "$cwd" in "$worktrees"*" (deleted)") ;; *) continue ;; esac
        exe=$(readlink "/proc/$p/exe" 2>/dev/null) || continue
        case "$(basename "''${exe% (deleted)}")" in
          node|php|bun|esbuild) w=''${cwd#"$worktrees"}; reap TERM "$p" "deleted worktree ''${w% (deleted)}" ;;
        esac
      done

      for p in $(pgrep -u "$uid" -x postgres); do
        args=$(ps -o args= -p "$p") || continue
        echo "$args" | grep -qE ' -D [^ ]*(atlas-demo-pg-|atlas/demo-pg/)' || continue
        [ "$(ps -o comm= -p "$(ps -o ppid= -p "$p" | tr -d ' ')")" = systemd ] || continue
        [ "$(ps -o etimes= -p "$p" | tr -d ' ')" -gt 43200 ] || continue
        # SIGINT is Postgres's fast shutdown.
        reap INT "$p" "orphaned demo Postgres"
        data=$(echo "$args" | sed -E 's/.* -D ([^ ]+) .*/\1/')
        dir=$(dirname "$data")
        case "$dir" in
          /tmp/*/atlas-demo-pg-*|"$HOME"/.cache/atlas/demo-pg/pg-*) [ "$dry" = 1 ] || dirs+=("$dir") ;;
        esac
      done

      # Database servers are not owners: an abandoned test run often leaves a
      # Redis behind next to its MariaDB.
      is_owner() { # pid
        case "$(cat "/proc/$1/comm" 2>/dev/null)" in ""|mariadbd|redis-server) return 1 ;; esac
      }

      mariadb_arg() { # pid option
        tr '\0' '\n' <"/proc/$1/cmdline" | sed -n "s/^--$2=//p" | tail -n 1
      }

      # Prints why a MariaDB server must be kept. Prints nothing if abandoned.
      mariadb_in_use() { # pid datadir
        local cgroup unit peers recent dir socket port refs procs q

        cgroup=$(sed -n 's/^0:://p' "/proc/$1/cgroup") || { echo "cannot read its cgroup"; return; }
        unit=$(basename "$cgroup")
        case "$unit" in
          # Runs every Atlas job, so other processes in it say nothing about this one.
          atlas-scheduler.service) ;;
          # Terminal sessions: tmux panes, and windows opened from the desktop.
          *.scope|app-*@*.service)
            peers=$(cat "/sys/fs/cgroup$cgroup/cgroup.procs") || { echo "cannot list its session"; return; }
            for q in $peers; do
              if is_owner "$q"; then echo "pid $q still runs in its session"; return; fi
            done ;;
          *) echo "managed by $unit"; return ;;
        esac

        peers=$(ss -txnpH state connected) || { echo "cannot list connections"; return; }
        if grep -q "pid=$1," <<<"$peers"; then echo "a client is connected"; return; fi

        if [ -d "$2" ]; then
          recent=$(find "$2" -newermt "-$mariadb_min_age seconds" -print -quit) || { echo "cannot read its files"; return; }
          [ -z "$recent" ] || { echo "written to recently"; return; }
        fi

        # The patterns go in on stdin so that grep does not find itself.
        dir=$(dirname "$2"); [ "$dir" != /tmp ] || dir=$2
        socket=$(mariadb_arg "$1" socket)
        port=$(mariadb_arg "$1" port)
        procs=(/proc/[0-9]*/cmdline /proc/[0-9]*/environ)
        refs=$(
          printf '%s\n' "$dir" ''${socket:+"$socket"} | grep -lszF --file=- "''${procs[@]}"
          find /proc -maxdepth 2 -path '/proc/[0-9]*/cwd' -user "$uid" -printf '%p %l\n' 2>/dev/null | grep -F " $dir"
          [ -z "$port" ] || printf '%s\n' "(PORT=|port[= ]|-P ?|:)$port([^0-9]|\$)" |
            grep -lszE --file=- "''${procs[@]}"
          true
        )
        # A working scan always finds the server itself.
        if ! grep -q "^/proc/$1/cmdline" <<<"$refs" || ! grep -q "^/proc/$1/cwd " <<<"$refs"; then
          echo "cannot scan processes"; return
        fi
        while read -r q; do
          if is_owner "$q"; then echo "pid $q refers to it"; return; fi
        done < <(cut -d/ -f3 <<<"$refs" | sort -u)
      }

      for p in $(pgrep -u "$uid" -x mariadbd); do
        # MariaDB runs from inside its data directory, so the two must agree.
        data=$(readlink "/proc/$p/cwd") || continue
        data=''${data% (deleted)}
        case "$data" in /tmp/*) ;; *) continue ;; esac
        [ "$(realpath -m "$(mariadb_arg "$p" datadir)")" = "$data" ] || continue
        parent=$(ps -o ppid= -p "$p" | tr -d ' ') || continue
        [ "$(ps -o comm= -p "$parent")" = systemd ] || continue
        [ "$(ps -o etimes= -p "$p" | tr -d ' ')" -gt "$mariadb_min_age" ] || continue
        why=$(mariadb_in_use "$p" "$data") || continue
        if [ -n "$why" ]; then echo "kept MariaDB pid $p ($data): $why"; continue; fi
        echo "abandoned MariaDB: pid $p ($data)"
        [ "$dry" = 1 ] && continue
        if kill -TERM "$p" 2>/dev/null; then stopping+=("$p"); fi
      done

      [ "$dry" = 1 ] && exit 0
      [ $((''${#killed[@]} + ''${#stopping[@]})) -eq 0 ] && { echo "nothing to reap"; exit 0; }
      for _ in $(seq 15); do
        alive=()
        for p in "''${killed[@]}"; do kill -0 "$p" 2>/dev/null && alive+=("$p"); done
        [ ''${#alive[@]} -eq 0 ] && break
        sleep 1
      done
      for p in "''${alive[@]}"; do echo "SIGKILL pid $p"; kill -KILL "$p" 2>/dev/null || true; done
      for d in "''${dirs[@]}"; do rm -rf "$d"; done
      # Shutdown can be slow when the server is swapped out. The next run
      # checks again, so give up waiting rather than force it.
      for _ in $(seq 60); do
        alive=()
        for p in "''${stopping[@]}"; do kill -0 "$p" 2>/dev/null && alive+=("$p"); done
        [ ''${#alive[@]} -eq 0 ] && break
        sleep 1
      done
      for p in "''${alive[@]}"; do echo "MariaDB pid $p is still shutting down"; done
      echo "reaped $((''${#killed[@]} + ''${#stopping[@]} - ''${#alive[@]})) processes"
    '';
  };
in
{
  environment.systemPackages = [ dev-reaper ];

  systemd.user.services.dev-reaper = {
    description = "Stop dev servers in deleted worktrees and abandoned test databases";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${dev-reaper}/bin/dev-reaper";
    };
  };

  systemd.user.timers.dev-reaper = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "30min";
    };
  };
}
