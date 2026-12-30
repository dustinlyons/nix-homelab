# Verifies felix's jenkins-garfield-tunnel systemd unit and exercises its SSH
# flags against a real OpenSSH sshd inside the Nix build sandbox using the
# restricted authorized_keys option line (ATL-520).
#
#   nix build .#checks.x86_64-linux.jenkins-garfield-tunnel -L
{ pkgs, felix }:

let
  inherit (pkgs) lib;

  unit = felix.systemd.services.jenkins-garfield-tunnel;
  sc = unit.serviceConfig;
  uc = unit.unitConfig;

  assertUnit =
    assert lib.assertMsg (sc.User == "jenkins-tunnel")
      "jenkins-garfield-tunnel must run as jenkins-tunnel, got ${sc.User}";
    assert lib.assertMsg (sc.Group == "jenkins-tunnel")
      "jenkins-garfield-tunnel must run in group jenkins-tunnel, got ${sc.Group}";
    assert lib.assertMsg (uc.ConditionPathExists == "/etc/jenkins-tunnel/id_ed25519")
      "jenkins-garfield-tunnel must stay dormant until /etc/jenkins-tunnel/id_ed25519 exists";
    assert lib.assertMsg (uc.StartLimitIntervalSec == 0)
      "jenkins-garfield-tunnel must disable start burst limits across garfield reboots";
    assert lib.assertMsg (sc.Restart == "always")
      "jenkins-garfield-tunnel must set Restart=always";
    assert lib.assertMsg (lib.hasInfix "-F /dev/null" sc.ExecStart)
      "ExecStart must ignore ambient ssh_config via -F /dev/null";
    assert lib.assertMsg (lib.hasInfix "-N -T -4" sc.ExecStart)
      "ExecStart must pass -N -T -4";
    assert lib.assertMsg (lib.hasInfix "StrictHostKeyChecking=yes" sc.ExecStart)
      "ExecStart must enforce StrictHostKeyChecking=yes";
    assert lib.assertMsg (lib.hasInfix "ExitOnForwardFailure=yes" sc.ExecStart)
      "ExecStart must enforce ExitOnForwardFailure=yes";
    assert lib.assertMsg (lib.hasInfix "-R 127.0.0.1:18081:127.0.0.1:8080" sc.ExecStart)
      "ExecStart must reverse-forward 127.0.0.1:18081 to 127.0.0.1:8080";
    sc.ExecStart;

  testScript = pkgs.writeText "jenkins-garfield-tunnel-test.py" ''
    import os
    import shlex
    import socket
    import subprocess
    import sys
    import tempfile
    import threading
    import time
    import urllib.request
    from http.server import BaseHTTPRequestHandler, HTTPServer

    EXEC_START = shlex.split(sys.argv[1])
    SSHD = "${pkgs.openssh}/bin/sshd"
    SSH = "${pkgs.openssh}/bin/ssh"
    KEYGEN = "${pkgs.openssh}/bin/ssh-keygen"
    SFTP_SERVER = "${pkgs.openssh}/libexec/sftp-server"
    FALSE_BIN = "${pkgs.coreutils}/bin/false"
    SH_BIN = "${pkgs.bash}/bin/bash"
    NSS_WRAPPER = "${pkgs.nss_wrapper}/lib/libnss_wrapper.so"


    def free_port():
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        return port


    class FakeJenkins(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("X-Jenkins-Session", "sandbox-session-ok")
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")

        def log_message(self, *args):
            pass


    def rewrite_exec_start(args, key_path, known_hosts, ssh_port, remote_port, local_port):
        out = []
        i = 0
        while i < len(args):
            tok = args[i]
            if tok == "-i":
                out.extend(["-i", key_path])
                i += 2
            elif tok == "-p":
                out.extend(["-p", str(ssh_port)])
                i += 2
            elif tok == "-R":
                out.extend(["-R", f"127.0.0.1:{remote_port}:127.0.0.1:{local_port}"])
                i += 2
            elif tok == "-o" and i + 1 < len(args) and args[i + 1].startswith("GlobalKnownHostsFile="):
                out.extend(["-o", f"GlobalKnownHostsFile={known_hosts}"])
                i += 2
            elif i == len(args) - 1:
                out.append("127.0.0.1")
                i += 1
            else:
                out.append(tok)
                i += 1
        return out


    def wait_for_port(port, timeout=5.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    return True
            except OSError:
                time.sleep(0.05)
        return False


    def main():
        jenkins_port = free_port()
        ssh_port = free_port()
        allowed_r_port = free_port()
        denied_r_port = free_port()
        local_fwd_port = free_port()

        httpd = HTTPServer(("127.0.0.1", jenkins_port), FakeJenkins)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        with tempfile.TemporaryDirectory() as td:
            host_key = os.path.join(td, "host_ed25519")
            wrong_host_key = os.path.join(td, "wrong_host_ed25519")
            client_key = os.path.join(td, "client_ed25519")
            subprocess.run([KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", host_key], check=True)
            subprocess.run([KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", wrong_host_key], check=True)
            subprocess.run([KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", client_key], check=True)

            host_pub = open(host_key + ".pub").read().strip()
            wrong_pub = open(wrong_host_key + ".pub").read().strip()
            client_pub = open(client_key + ".pub").read().strip()

            known_hosts = os.path.join(td, "known_hosts")
            with open(known_hosts, "w") as fh:
                fh.write(f"[127.0.0.1]:{ssh_port} {host_pub}\n")

            wrong_known_hosts = os.path.join(td, "wrong_known_hosts")
            with open(wrong_known_hosts, "w") as fh:
                fh.write(f"[127.0.0.1]:{ssh_port} {wrong_pub}\n")

            auth_keys = os.path.join(td, "authorized_keys")
            opts = (
                f'restrict,port-forwarding,permitlisten="127.0.0.1:{allowed_r_port}",'
                f'permitopen="127.0.0.1:9",command="{FALSE_BIN}",from="127.0.0.1"'
            )
            with open(auth_keys, "w") as fh:
                fh.write(f"{opts} {client_pub}\n")
            os.chmod(auth_keys, 0o600)

            sshd_cfg = os.path.join(td, "sshd_config")
            with open(sshd_cfg, "w") as fh:
                fh.write(f"""
    Port {ssh_port}
    ListenAddress 127.0.0.1
    HostKey {host_key}
    AuthorizedKeysFile {auth_keys}
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    UsePAM no
    StrictModes no
    GatewayPorts no
    PidFile {td}/sshd.pid
    Subsystem sftp {SFTP_SERVER}
    """)

            # The Nix build sandbox gives nixbld a nonexistent /noshell login shell,
            # which sshd rejects before checking authorized_keys. Give the sandbox
            # UID a valid shell via nss_wrapper.
            passwd_file = os.path.join(td, "passwd")
            group_file = os.path.join(td, "group")
            uid, gid = os.getuid(), os.getgid()
            with open(passwd_file, "w") as fh:
                fh.write(f"nixbld:x:{uid}:{gid}:Nix build user:{td}:{SH_BIN}\n")
            with open(group_file, "w") as fh:
                fh.write(f"nixbld:x:{gid}:\n")
            sshd_env = os.environ.copy()
            sshd_env["LD_PRELOAD"] = NSS_WRAPPER
            sshd_env["NSS_WRAPPER_PASSWD"] = passwd_file
            sshd_env["NSS_WRAPPER_GROUP"] = group_file

            sshd = subprocess.Popen(
                [SSHD, "-D", "-e", "-f", sshd_cfg],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=sshd_env,
            )
            try:
                assert wait_for_port(ssh_port), "sandbox sshd did not start"

                # 1. Positive test: evaluated ExecStart flags establish reverse tunnel and forward HTTP.
                tunnel_cmd = rewrite_exec_start(
                    EXEC_START, client_key, known_hosts, ssh_port, allowed_r_port, jenkins_port
                )
                tunnel = subprocess.Popen(tunnel_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    if not wait_for_port(allowed_r_port):
                        tunnel.terminate()
                        _, terr = tunnel.communicate(timeout=3)
                        sshd.terminate()
                        _, serr = sshd.communicate(timeout=3)
                        raise AssertionError(
                            f"reverse tunnel port never opened\ncmd={tunnel_cmd}\nssh stderr:\n{terr}\nsshd stderr:\n{serr}"
                        )
                    with urllib.request.urlopen(f"http://127.0.0.1:{allowed_r_port}/login", timeout=3) as resp:
                        assert resp.status == 200, resp.status
                        assert resp.headers.get("X-Jenkins-Session") == "sandbox-session-ok", resp.headers
                        assert resp.read() == b"ok"
                    print("ok   reverse tunnel forwarded HTTP with X-Jenkins-Session")
                finally:
                    tunnel.terminate()
                    tunnel.wait(timeout=3)

                base_ssh = [
                    SSH, "-F", "/dev/null", "-4", "-i", client_key,
                    "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
                    "-o", "StrictHostKeyChecking=yes",
                    "-o", "UserKnownHostsFile=/dev/null",
                    "-o", f"GlobalKnownHostsFile={known_hosts}",
                    "-p", str(ssh_port), "127.0.0.1",
                ]

                # 2. Negative test: remote command execution is refused.
                cmd_res = subprocess.run(base_ssh + ["id"], capture_output=True, text=True, timeout=5)
                assert cmd_res.returncode != 0 and cmd_res.stdout == "", (cmd_res.returncode, cmd_res.stdout)
                print("ok   remote command refused")

                # 3. Negative test: sftp subsystem is refused.
                sftp_res = subprocess.run(base_ssh + ["-s", "sftp"], input=b"", capture_output=True, timeout=5)
                assert sftp_res.returncode != 0, sftp_res.returncode
                print("ok   sftp subsystem refused")

                # 4. Negative test: -R to an unpermitted port is refused.
                bad_r = subprocess.run(
                    base_ssh + ["-N", "-T", "-o", "ExitOnForwardFailure=yes", "-R", f"127.0.0.1:{denied_r_port}:127.0.0.1:{jenkins_port}"],
                    capture_output=True, text=True, timeout=5,
                )
                assert bad_r.returncode != 0, bad_r.returncode
                print("ok   disallowed -R port refused")

                # 5. Negative test: -L local port forwarding is refused.
                l_proc = subprocess.Popen(
                    base_ssh + ["-N", "-T", "-L", f"127.0.0.1:{local_fwd_port}:127.0.0.1:{jenkins_port}"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                try:
                    assert wait_for_port(local_fwd_port), "local -L listener did not bind"
                    try:
                        urllib.request.urlopen(f"http://127.0.0.1:{local_fwd_port}/login", timeout=2)
                        raise AssertionError("disallowed -L forwarding unexpectedly succeeded")
                    except Exception:
                        pass
                finally:
                    l_proc.terminate()
                    _, l_err = l_proc.communicate(timeout=3)
                assert "administratively prohibited" in l_err, l_err
                print("ok   disallowed -L forwarding refused")

                # 6. Negative test: mismatched host key is rejected.
                wrong_cmd = rewrite_exec_start(
                    EXEC_START, client_key, wrong_known_hosts, ssh_port, allowed_r_port, jenkins_port
                )
                wrong_res = subprocess.run(wrong_cmd, capture_output=True, text=True, timeout=5)
                assert wrong_res.returncode != 0, wrong_res.returncode
                print("ok   mismatched host key rejected")
            finally:
                sshd.terminate()
                sshd.wait(timeout=3)
                httpd.shutdown()


    if __name__ == "__main__":
        main()
  '';
in
pkgs.runCommand "jenkins-garfield-tunnel" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 ${testScript} ${lib.escapeShellArg assertUnit}
  touch $out
''
