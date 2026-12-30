{ pkgs, ... }:

let
  # Kills dev processes and transient scopes that nothing uses any more:
  #
  # 1. Dev servers (node, php, bun, esbuild, mariadbd, redis-server) whose
  #    working directory is a worktree under ~/src/.worktrees or
  #    ~/src/atlas-worktrees that has been deleted. Removing a worktree doesn't
  #    stop its Vite or `php -S`; in Oct 2026 three Vite servers in deleted
  #    worktrees held 6 GB for three weeks. Shells, tmux and claude sessions
  #    are never touched, only the commands listed below.
  #
  # 2. atlas-idea's throwaway demo Postgres clusters (`atlas-demo-pg-*`, or
  #    ~/.cache/atlas/demo-pg) that the user's systemd has adopted, meaning
  #    the atlas-server that started them is gone, and that are over 12 hours
  #    old. `pg_ctl start` detaches them; 132 of these held 5 GB.
  #
  # 3. Throwaway scratchpad MariaDB instances (`/tmp/nix-shell.*/claude-*/...`
  #    or `/tmp/con*`) adopted by systemd and over 12 hours old. Never touches
  #    Atlas (:3308), Conductly devenv, or Akonadi databases.
  #
  # 4. Orphaned `tmux-spawn-*.scope` units whose launching tmux server PID is
  #    dead and that are over 10 minutes old (skipping any scope holding
  #    gpg-agent/ssh-agent/keyboxd/scdaemon/dbus-daemon). In Dec 2026, 27
  #    orphaned agent scopes held 5.9 GB of zram swap.
  #
  # 5. Orphaned `app-Alacritty@*.service` units where Alacritty itself has
  #    already exited (>1 hour old) and stale transient `con-<num>*` QA/DB
  #    units created by `systemd-run` (>24 hours old).
  #
  # Every kill is logged: journalctl --user -u dev-reaper
  # Dry run: dev-reaper --dry-run
  dev-reaper = pkgs.writeShellApplication {
    name = "dev-reaper";
    runtimeInputs = with pkgs; [ procps coreutils gnugrep gnused gawk systemd ];
    text = ''
      dry=0
      [ "''${1:-}" = "--dry-run" ] && dry=1
      worktree_roots=("$HOME/src/.worktrees/" "$HOME/src/atlas-worktrees/")
      uid=$(id -u)
      killed=()
      stopped_units=()
      dirs=()

      reap() { # signal pid reason
        local args
        args=$(ps -o args= -p "$2" 2>/dev/null | cut -c1-160 || true)
        echo "$3: pid $2 ($args)"
        [ "$dry" = 1 ] && return
        if kill "-$1" "$2" 2>/dev/null; then killed+=("$2"); fi
      }

      stop_unit() { # unit reason
        echo "$2: unit $1"
        [ "$dry" = 1 ] && return
        if systemctl --user stop "$1" 2>/dev/null; then stopped_units+=("$1"); fi
      }

      unit_age_secs() { # unit
        local enter_us now_us
        enter_us=$(systemctl --user show "$1" -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
        [ -n "$enter_us" ] && [ "$enter_us" -gt 0 ] || { echo 0; return; }
        now_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
        echo $(( (now_us - enter_us) / 1000000 ))
      }

      # 1. Dev servers left running in deleted worktrees.
      # Matched on the executable, not the process name: Node 24 names its
      # main thread "MainThread", and npm and npx run as node.
      for p in $(pgrep -u "$uid" . || true); do
        cwd=$(readlink "/proc/$p/cwd" 2>/dev/null) || continue
        matched_root=""
        for root in "''${worktree_roots[@]}"; do
          case "$cwd" in "$root"*" (deleted)") matched_root="$root"; break ;; esac
        done
        [ -n "$matched_root" ] || continue
        exe=$(readlink "/proc/$p/exe" 2>/dev/null) || continue
        case "$(basename "''${exe% (deleted)}")" in
          node|php|bun|esbuild|mariadbd|mysqld|redis-server)
            w=''${cwd#"$matched_root"}
            reap TERM "$p" "deleted worktree ''${w% (deleted)}"
            ;;
        esac
      done

      # 2. Orphaned demo Postgres clusters (>12h old, adopted by systemd).
      for p in $(pgrep -u "$uid" -x postgres || true); do
        args=$(ps -o args= -p "$p" 2>/dev/null) || continue
        echo "$args" | grep -qE ' -D [^ ]*(atlas-demo-pg-|atlas/demo-pg/)' || continue
        ppid=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)
        [ -n "$ppid" ] && [ "$(ps -o comm= -p "$ppid" 2>/dev/null || true)" = systemd ] || continue
        etimes=$(ps -o etimes= -p "$p" 2>/dev/null | tr -d ' ' || echo 0)
        [ "$etimes" -gt 43200 ] || continue
        # SIGINT is Postgres's fast shutdown.
        reap INT "$p" "orphaned demo Postgres"
        data=$(echo "$args" | sed -E 's/.* -D ([^ ]+) .*/\1/')
        dir=$(dirname "$data")
        case "$dir" in
          /tmp/*/atlas-demo-pg-*|"$HOME"/.cache/atlas/demo-pg/pg-*) [ "$dry" = 1 ] || dirs+=("$dir") ;;
        esac
      done

      # 3. Orphaned scratchpad MariaDB instances (>12h old, adopted by systemd).
      for p in $(pgrep -u "$uid" -x mariadbd || true); do
        args=$(ps -o args= -p "$p" 2>/dev/null) || continue
        echo "$args" | grep -qE -- '--datadir=(/tmp/nix-shell\.[^ ]+/claude-[0-9]+/s/[^ ]+/scratchpad/|/tmp/con[0-9])' || continue
        ppid=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)
        [ -n "$ppid" ] && [ "$(ps -o comm= -p "$ppid" 2>/dev/null || true)" = systemd ] || continue
        etimes=$(ps -o etimes= -p "$p" 2>/dev/null | tr -d ' ' || echo 0)
        [ "$etimes" -gt 43200 ] || continue
        reap TERM "$p" "orphaned scratchpad MariaDB"
      done

      # 4. Orphaned tmux-spawn scopes whose launching tmux server is dead (>10m old).
      while read -r u _ _ _ desc; do
        [ -n "$u" ] || continue
        launcher=$(echo "$desc" | grep -oE 'launched by process [0-9]+' | awk '{print $4}' || true)
        [ -n "$launcher" ] || continue
        kill -0 "$launcher" 2>/dev/null && continue
        age=$(unit_age_secs "$u")
        [ "$age" -gt 600 ] || continue
        cg="/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/app.slice/$u/cgroup.procs"
        if [ -r "$cg" ]; then
          pids=$(tr '\n' ',' < "$cg" | sed 's/,$//')
          if [ -n "$pids" ] && ps -p "$pids" -o comm= 2>/dev/null | grep -qE '^(gpg-agent|ssh-agent|keyboxd|scdaemon|dbus-daemon)$'; then
            continue
          fi
        fi
        stop_unit "$u" "orphaned tmux-spawn scope (launcher $launcher dead, age ''${age}s)"
      done < <(systemctl --user list-units --state=running --no-pager --no-legend 'tmux-spawn-*.scope' 2>/dev/null || true)

      # 5. Dead Alacritty services where Alacritty is gone and ONLY disposable
      #    dev servers remain (>1h old). Never touches persistent daemons like
      #    codex app-server-daemon, tmux, emacs, or gpg-agent.
      while read -r u _; do
        [ -n "$u" ] || continue
        age=$(unit_age_secs "$u")
        [ "$age" -gt 3600 ] || continue
        cg="/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/app.slice/$u/cgroup.procs"
        [ -r "$cg" ] || continue
        pids=$(tr '\n' ',' < "$cg" | sed 's/,$//')
        [ -n "$pids" ] || continue
        comms=$(ps -p "$pids" -o comm= 2>/dev/null || true)
        [ -n "$comms" ] || continue
        if ! echo "$comms" | grep -qvE '^(next-router-wor|npm|node|MainThread|php|\.php-wrapped|vite|esbuild|bun)$'; then
          stop_unit "$u" "orphaned Alacritty dev servers (alacritty dead, age ''${age}s)"
        fi
      done < <(systemctl --user list-units --state=running --no-pager --no-legend 'app-Alacritty@*.service' 2>/dev/null || true)

      # 6. Stale transient systemd-run ticket QA/DB services (con-<num>* >24h old).
      while read -r u _; do
        [ -n "$u" ] || continue
        echo "$u" | grep -qE '^con-?[0-9]+.*\.service$' || continue
        [ "$(systemctl --user show "$u" -p Transient --value 2>/dev/null || true)" = "yes" ] || continue
        age=$(unit_age_secs "$u")
        [ "$age" -gt 86400 ] || continue
        stop_unit "$u" "stale transient ticket unit (age ''${age}s)"
      done < <(systemctl --user list-units --state=running --no-pager --no-legend 'con*.service' 2>/dev/null || true)

      [ "$dry" = 1 ] && exit 0
      if [ ''${#killed[@]} -eq 0 ] && [ ''${#stopped_units[@]} -eq 0 ]; then
        echo "nothing to reap"
        exit 0
      fi
      if [ ''${#killed[@]} -gt 0 ]; then
        for _ in $(seq 15); do
          alive=()
          for p in "''${killed[@]}"; do kill -0 "$p" 2>/dev/null && alive+=("$p"); done
          [ ''${#alive[@]} -eq 0 ] && break
          sleep 1
        done
        for p in "''${alive[@]}"; do echo "SIGKILL pid $p"; kill -KILL "$p" 2>/dev/null || true; done
      fi
      for d in "''${dirs[@]}"; do rm -rf "$d"; done
      echo "reaped ''${#killed[@]} processes, stopped ''${#stopped_units[@]} units"
    '';
  };
in
{
  environment.systemPackages = [ dev-reaper ];

  systemd.user.services.dev-reaper = {
    description = "Kill dev servers in deleted worktrees, orphaned tmux scopes, and stale scratchpad DBs";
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
