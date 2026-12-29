import os
import socket
import tempfile
import unittest
from unittest import mock

import key_prompt as kp

PIN = "Enter PIN for ED25519-SK key /home/x/.ssh/production_sk: "


class KeyPrompt(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        kp.PROC = self.dir.name

    def process(self, pid, name, parent=1, args=None, env=None, cwd=None, stdin="/dev/null"):
        root = f"{kp.PROC}/{pid}"
        os.makedirs(f"{root}/fd")
        files = {
            "stat": f"{pid} ({name}) S {parent} 0 0",
            "cmdline": "".join(a + "\0" for a in args or [name]),
            "environ": "".join(f"{k}={v}\0" for k, v in (env or {}).items()),
        }
        for file, text in files.items():
            with open(f"{root}/{file}", "w") as f:
                f.write(text)
        os.symlink(stdin, f"{root}/fd/0")
        if cwd:
            os.symlink(cwd, f"{root}/cwd")

    def test_ssh_arguments(self):
        for args, expected in {
            ("production", "uptime"): ("production", "uptime"),
            ("-tt", "-p", "22", "production", "php", "artisan", "about"): ("production", "php artisan about"),
            ("-p22", "-oBatchMode=no", "production"): ("production", ""),
            ("production", "-t", "top", "-l"): ("production", "top -l"),
            ("-vi", "key", "--", "production", "ls"): ("production", "ls"),
        }.items():
            self.assertEqual(expected, kp.parse_ssh(["ssh", *args]), args)

    def test_pin_prompt_from_an_agent(self):
        self.process(10, "claude", cwd="/srv")
        self.process(11, "zsh", 10)
        self.process(12, "ssh", 11, ["ssh", "production", "cd /app/current && php artisan about"], cwd="/srv")
        text = kp.askpass_prompt(PIN, "", 12)
        self.assertEqual(
            ["ssh production", "Command: php artisan about", "Server folder: /app/current", "From: Claude in /srv", "", PIN.strip()],
            text.split("\n"),
        )

    def test_other_prompts_stay_the_same(self):
        self.process(12, "ssh", 1, ["ssh", "production"])
        self.process(13, "git", 1)
        for prompt, pid in [("Enter passphrase for key '/k': ", 12), ("dustin@x's password: ", 12), (PIN, 13)]:
            self.assertEqual(prompt, kp.askpass_prompt(prompt, "", pid))

    def test_touch_window_escapes_the_command(self):
        self.process(12, "ssh", 1, ["ssh", "production", "echo '<b>hi</b>'"])
        text = kp.askpass_prompt("Confirm user presence for key X", "none", 12)
        self.assertIn("&lt;b&gt;hi", text)
        self.assertNotIn("<b>", text)

    def test_runbook_step(self):
        self.process(10, "python3", 1, ["python3", "/x/bin/atlas-pty"])
        self.process(11, "bash", 10)
        self.process(12, "ssh", 11, ["ssh", "production", "cd /app || exit 1; php artisan about"], {"ATLAS_RUNBOOK_REFS": "REQ-1"}, "/srv")
        _, lines = kp.describe_ssh(12)
        self.assertEqual(["Command: php artisan about", "Server folder: /app", "From: Atlas runbook REQ-1 in /srv"], lines)

    def test_copy_shows_the_copy_command(self):
        self.process(11, "scp", 1, ["scp", "-q", "production:a b", "/tmp/x"])
        self.process(12, "ssh", 11, ["ssh", "-x", "-s", "--", "production", "sftp"])
        host, lines = kp.describe_ssh(12)
        self.assertEqual(("production", "Command: scp -q 'production:a b' /tmp/x"), (host, lines[0]))

    def test_a_script_on_standard_input_is_mentioned(self):
        script = f"{self.dir.name}/fix.sh"
        open(script, "w").close()
        self.process(12, "ssh", 1, ["ssh", "production", "bash"], stdin=script)
        self.assertIn(f"Also sends the contents of {script}, not shown here", kp.describe_ssh(12)[1])

    def test_hidden_characters_and_long_commands(self):
        shown = "\N{REPLACEMENT CHARACTER}"
        self.assertEqual(f"a{shown}b{shown}", kp.clean("a\N{RIGHT-TO-LEFT OVERRIDE}b\x1b"))
        text = kp.shorten("a" * 400 + "b" * 400)
        self.assertIn("characters not shown", text)
        self.assertTrue(text.endswith("b"))
        self.process(12, "ssh", 1, ["ssh", "production", "x" * 300])
        self.assertLessEqual(max(map(len, kp.askpass_prompt(PIN, "", 12).split("\n"))), kp.WIDTH)

    def test_touch_for_ssh_atlas_and_nothing(self):
        title, body = kp.touch_message()
        self.assertEqual("Touch the YubiKey", title)
        self.assertIn("do not touch it", body)
        self.process(12, "ssh", 1, ["ssh", "production", "uptime"])
        self.process(13, "ssh-sk-helper", 12)
        title, body = kp.touch_message()
        self.assertEqual("Touch the YubiKey: ssh production", title)
        self.assertIn("Command: uptime", body)
        self.process(14, "fido2-assert", 1, env={"KEY_PROMPT_ABOUT": "Approve REQ-1: Title"})
        title, body = kp.touch_message()
        self.assertIn("2 requests", title)
        self.assertIn("Approve REQ-1: Title", body)

    def test_notification_opens_and_closes_once(self):
        ours, theirs = socket.socketpair()
        theirs.sendall(b"U2F_1MAC_1U2F_0MAC_0")
        theirs.close()
        notification = mock.Mock()
        kp.follow(ours, notification)
        ours.close()
        self.assertEqual(["show", "close"], [c[0] for c in notification.method_calls])


if __name__ == "__main__":
    unittest.main()
