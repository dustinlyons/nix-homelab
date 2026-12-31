# Runs felix's dev-reaper against real MariaDB servers in a throwaway VM and
# checks which ones it stops (ATL-852). Each server that must survive differs
# from an abandoned one in a single way.
#
#   nix build .#checks.x86_64-linux.dev-reaper -L
{ pkgs, felix }:

let
  inherit (pkgs) lib;

  dev-reaper = lib.findFirst (p: lib.getName p == "dev-reaper")
    (throw "felix does not install dev-reaper")
    felix.environment.systemPackages;

  # Small files, because every server in the test gets its own copy.
  sizes = "--innodb-log-file-size=4M --innodb-undo-tablespaces=0 --innodb-buffer-pool-size=8M";
  template = pkgs.runCommand "mariadb-template" { nativeBuildInputs = [ pkgs.mariadb ]; } ''
    mariadb-install-db --no-defaults --auth-root-authentication-method=normal --datadir=$out ${sizes}
  '';

  # start-db DIR PORT: a detached server, like the ones test scripts leave behind.
  # With FOREGROUND=1 it stays the caller's child.
  start-db = pkgs.writeShellScriptBin "start-db" ''
    mkdir -p "$1"
    cp -r --no-preserve=mode ${template} "$1/data"
    set -- ${pkgs.mariadb}/bin/mariadbd --no-defaults --datadir="$1/data" \
      --socket="$1/s.sock" --pid-file="$1/pid" --port="$2" --bind-address=127.0.0.1 \
      --log-error="$1/log.err" ${sizes}
    if [ -n "''${FOREGROUND:-}" ]; then exec "$@"; fi
    setsid "$@" &
  '';
in
pkgs.testers.runNixOSTest {
  name = "dev-reaper";

  nodes.machine = {
    virtualisation = { memorySize = 3072; diskSize = 4096; cores = 4; };
    environment.systemPackages = [ dev-reaper start-db pkgs.mariadb pkgs.redis ];
    users.users = lib.genAttrs [ "alice" "bob" ] (_: { isNormalUser = true; linger = true; });
  };

  testScript = ''
    import shlex

    MIN_AGE = 5

    def user(cmd, name="alice"):
        return machine.succeed(
            f"su - {name} -c " + shlex.quote("export XDG_RUNTIME_DIR=/run/user/$(id -u); " + cmd))

    def unit(name, cmd, kind="--scope", who="alice"):
        # A scope runs in the foreground, so its command must detach what it leaves.
        user(f"systemd-run --user {kind} --collect --unit={name} "
             f"bash -lc {shlex.quote(cmd)} >/tmp/{name}.out 2>&1 </dev/null", who)

    def pid(d):
        return machine.succeed(f"cat {d}/pid").strip()

    def wait_ready(d):
        try:
            machine.wait_until_succeeds(f"grep -qs 'ready for connections' {d}/log.err", timeout=30)
        except Exception:
            print(machine.execute(f"df -h /tmp; ls -la /tmp {d}; tail -n 20 {d}/log.err /tmp/*.out 2>&1")[1])
            raise

    def alive(d):
        return machine.execute(f"kill -0 {pids[d]}")[0] == 0

    def reap(args="", age=MIN_AGE):
        env = f"DEV_REAPER_MARIADB_MIN_AGE={age} " if age else ""
        out = user(f"{env}dev-reaper {args}")
        print(out)
        return out

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")
    machine.wait_for_unit("user@1001.service")

    # Abandoned: from a closed terminal, and from an Atlas job that also left a Redis.
    unit("tmux-spawn-closed", "start-db /tmp/closed 4001")
    unit("atlas-scheduler", "start-db /tmp/job 4002; (cd /tmp/job; redis-server --port 4102 --daemonize yes); exec sleep 9999", "")
    # In use or not ours to stop.
    unit("tmux-spawn-open", "start-db /tmp/open 4003; setsid sleep 9999 &")
    unit("tmux-spawn-client", "start-db /tmp/client 4004")
    unit("tmux-spawn-port", "start-db /tmp/port 4005")
    unit("tmux-spawn-path", "start-db /tmp/path 4006")
    unit("tmux-spawn-written", "start-db /tmp/written 4007")
    unit("my-database", "FOREGROUND=1 exec start-db /tmp/managed 4008", "")
    unit("app-terminal@1", "FOREGROUND=1 start-db /tmp/child 4012; true", "")
    unit("my-daemon", "start-db /tmp/daemon 4009", "--property=Type=oneshot --property=RemainAfterExit=yes")
    unit("tmux-spawn-home", "start-db /home/alice/db 4010")
    unit("tmux-spawn-bob", "start-db /tmp/bob 4011", who="bob")

    kept = {
        "/tmp/open": "still runs in its session",
        "/tmp/client": "a client is connected",
        "/tmp/port": "refers to it",
        "/tmp/path": "refers to it",
        "/tmp/written": "written to recently",
        "/tmp/managed": "managed by my-database.service",
        "/tmp/daemon": "managed by my-daemon.service",
        # Skipped before the in-use checks, so no reason is logged.
        "/tmp/child": None,
        "/home/alice/db": None,
        "/tmp/bob": None,
    }
    abandoned = ["/tmp/closed", "/tmp/job"]
    dirs = abandoned + list(kept)
    for d in dirs:
        wait_ready(d)
    pids = {d: pid(d) for d in dirs}

    unit("client", "exec mariadb --no-defaults -h 127.0.0.1 -P 4004 --skip-ssl -u root -e 'select sleep(9999)'", "")
    unit("by-port", "DB_PORT=4005 exec sleep 9999", "")
    unit("by-path", "DB_SOCKET=/tmp/path/s.sock exec sleep 9999", "")
    machine.wait_until_succeeds("ss -tnH state established '( sport = :4004 )' | grep -q .", timeout=20)
    machine.sleep(MIN_AGE + 1)

    def quiet_files():
        for d in pids:
            if d != "/tmp/written":
                machine.succeed(f"find {d}/data -exec touch -d '2 days ago' {{}} +")
        machine.succeed("touch -d '1 hour' /tmp/written/data/ib_logfile0")

    with subtest("nothing under 12 hours old is stopped"):
        quiet_files()
        assert "nothing to reap" in reap(age=None)
        assert all(alive(d) for d in pids)

    with subtest("a dry run names the abandoned servers and stops nothing"):
        quiet_files()
        out = reap("--dry-run")
        for d in abandoned:
            assert f"abandoned MariaDB: pid {pids[d]} " in out, d
        assert out.count("abandoned MariaDB") == len(abandoned), out
        assert all(alive(d) for d in pids)

    with subtest("only the abandoned servers stop"):
        quiet_files()
        out = reap()
        for d in abandoned:
            assert not alive(d), d
            machine.succeed(f"grep -q 'Shutdown complete' {d}/log.err")
            machine.succeed(f"test -f {d}/data/ibdata1")
        for d, reason in kept.items():
            assert alive(d), d
            line = [x for x in out.splitlines() if f"pid {pids[d]} " in x]
            assert (reason in line[0]) if reason else not line, (d, line)
        assert "reaped 2 processes" in out, out

    with subtest("a second run finds nothing"):
        assert "nothing to reap" in reap()
  '';
}
