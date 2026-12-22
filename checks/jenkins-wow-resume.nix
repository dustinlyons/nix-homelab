# Simulates World of Warcraft closing on felix (ATL-655): runs the exact
# ExecStopPost command felix's atlas-wow.service is configured with, against a
# stand-in Jenkins, and checks which pauses it lifts.
#
# Runs in the Nix build sandbox, which has its own network and process
# namespaces: 127.0.0.1:8080 is the stand-in and the live controller and any
# real game are out of reach.
#
#   nix build .#checks.x86_64-linux.jenkins-wow-resume -L
{ pkgs, felix }:

let
  inherit (pkgs) lib;

  ctl = lib.findFirst (p: lib.getName p == "jenkins-felix-worker")
    (throw "felix does not install jenkins-felix-worker")
    felix.environment.systemPackages;

  hook = felix.systemd.user.services.atlas-wow.serviceConfig.ExecStopPost;
  prefix = "-/run/current-system/sw/bin/";
  command =
    assert lib.assertMsg (lib.hasPrefix "${prefix}jenkins-felix-worker " hook)
      "atlas-wow.service ExecStopPost does not call jenkins-felix-worker: ${hook}";
    "${ctl}/bin/${lib.removePrefix prefix hook}";

  test = pkgs.writeText "jenkins-wow-resume.py" ''
    import json, os, subprocess, sys, threading
    from http.server import BaseHTTPRequestHandler, HTTPServer

    COMMAND = sys.argv[1].split()
    GAME = "WoW is running on felix"
    PR_SET_NAME = 15
    GAME_PROCESS = f"""
    import ctypes, sys, time
    ctypes.CDLL(None).prctl({PR_SET_NAME}, sys.argv[1].encode(), 0, 0, 0)
    print("ready", flush=True)
    time.sleep(60)
    """
    node = {}
    toggles = []


    class Jenkins(BaseHTTPRequestHandler):
        def reply(self, code, body=b""):
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.startswith("/computer/felix-worker/api/json"):
                self.reply(200, json.dumps(node).encode())
            elif self.path.startswith("/crumbIssuer/"):
                self.reply(200, b'{"crumbRequestField": "Jenkins-Crumb", "crumb": "c"}')
            else:
                self.reply(404)

        def do_POST(self):
            assert self.path == "/computer/felix-worker/toggleOffline", self.path
            assert self.headers["Jenkins-Crumb"] == "c"
            toggles.append(self.path)
            node["temporarilyOffline"] = node["offline"] = not node["temporarilyOffline"]
            self.reply(200)

        def log_message(self, *args):
            pass


    threading.Thread(target=HTTPServer(("127.0.0.1", 8080), Jenkins).serve_forever, daemon=True).start()
    with open("token", "w") as fh:
        fh.write("test-token\n")
    os.environ["JENKINS_TOKEN_FILE"] = os.path.abspath("token")


    def close_game(name, reason, resumes, paused=True, still_running=None):
        node.clear()
        node.update(temporarilyOffline=paused, offline=paused, idle=True, offlineCauseReason=reason)
        toggles.clear()
        game = None
        if still_running:
            # Names itself the way Wine names the game's process.
            game = subprocess.Popen([sys.executable, "-c", GAME_PROCESS, still_running], stdout=subprocess.PIPE)
            game.stdout.readline()
            with open(f"/proc/{game.pid}/comm") as fh:
                assert fh.read().strip() == still_running
        try:
            out = subprocess.run(COMMAND, check=True, capture_output=True, text=True).stdout.strip()
            assert game is None or game.poll() is None, "the stand-in game exited early"
        finally:
            if game:
                game.kill()
                game.wait()
        ok = len(toggles) == (1 if resumes else 0)
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {out or 'no change'}", flush=True)
        return ok


    results = [
        close_game("game closed, game pause", GAME, resumes=True),
        close_game("Wow.exe still running", GAME, resumes=False, still_running="Wow.exe"),
        close_game("WowB.exe still running", GAME, resumes=False, still_running="WowB.exe"),
        close_game("WowClassic.exe still running", GAME, resumes=False, still_running="WowClassic.exe"),
        close_game("only the launcher left open", GAME, resumes=True, still_running="Battle.net.exe"),
        close_game("maintenance pause", "Disk maintenance", resumes=False),
        close_game("similar but different reason", GAME + " (keep off)", resumes=False),
        close_game("pause without a reason", "", resumes=False),
        close_game("not paused", "", resumes=False, paused=False),
    ]
    sys.exit(0 if all(results) else 1)
  '';
in
pkgs.runCommand "jenkins-wow-resume" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 ${test} "${command}"
  touch $out
''
