"""Says what a YubiKey PIN or touch is for.

askpass  ssh starts this to ask for the PIN. It adds the command to the prompt and
         hands over to ksshaskpass, so the PIN never passes through this program.
watch    Shows a notification while the key waits for a touch, using the socket of
         yubikey-touch-detector.

The text comes from /proc. Another program running as the same user can fake it, so
it describes a request and does not prove anything about it.
"""

import html
import os
import re
import shlex
import socket
import stat
import subprocess
import sys
import textwrap
import time
import unicodedata

PROC = "/proc"
SSH_HELPER = "ssh-sk-helper"
FIDO_TOOLS = {"fido2-assert", "fido2-cred"}
ABOUT = "KEY_PROMPT_ABOUT"
# Programs that start ssh themselves. Their own command says more than ssh's does.
WRAPPERS = {"scp", "sftp", "rsync", "git"}
AGENTS = {"claude": "Claude", "codex": "Codex", "agy": "Antigravity"}
SSH_FLAGS_WITH_VALUE = set("BbcDEeFIiJLlmOoPpQRSWw")
MAX_COMMAND = 500
WIDTH = 90


def _read(pid, name):
    try:
        with open(f"{PROC}/{pid}/{name}", "rb") as f:
            return f.read()
    except OSError:
        return b""


def _strings(pid, name):
    raw = _read(pid, name).decode("utf-8", "replace")
    return raw.rstrip("\0").split("\0") if raw else []


def argv(pid):
    return _strings(pid, "cmdline")


def environ(pid):
    return dict(e.split("=", 1) for e in _strings(pid, "environ") if "=" in e)


def _stat(pid):
    """(name, parent pid). The name may itself contain spaces and brackets."""
    raw = _read(pid, "stat").decode("utf-8", "replace")
    if ")" not in raw:
        return "", 0
    return raw[raw.index("(") + 1 : raw.rindex(")")], int(raw[raw.rindex(")") + 1 :].split()[1])


def name(pid):
    return _stat(pid)[0]


def ancestors(pid):
    """The process and its parents, nearest first."""
    seen = []
    while pid > 1 and pid not in seen and len(seen) < 40:
        seen.append(pid)
        pid = _stat(pid)[1]
    return seen


def _link(pid, what):
    try:
        return os.readlink(f"{PROC}/{pid}/{what}")
    except OSError:
        return ""


def clean(text):
    """Make control characters and invisible or direction-changing ones visible."""
    return "".join(
        c if c == "\n" or unicodedata.category(c) not in ("Cc", "Cf", "Cs", "Co") else "\N{REPLACEMENT CHARACTER}"
        for c in text.replace("\r\n", "\n").replace("\t", "    ")
    )


def shorten(text, limit=MAX_COMMAND):
    if len(text) <= limit:
        return text
    head, tail = limit * 2 // 3, limit // 3
    return f"{text[:head]}\n[{len(text) - head - tail} characters not shown]\n{text[-tail:]}"


def parse_ssh(args):
    """(destination, remote command) from ssh's own arguments."""
    host, i = "", 1
    while i < len(args):
        arg = args[i]
        if arg == "--":
            i += 1
            if not host and i < len(args):
                host = args[i]
                i += 1
            break
        if len(arg) > 1 and arg[0] == "-":
            for at, flag in enumerate(arg[1:], 1):
                if flag in SSH_FLAGS_WITH_VALUE:
                    i += at == len(arg) - 1
                    break
        elif not host:
            host = arg
        else:
            break
        i += 1
    return host, " ".join(args[i:])


def split_directory(command):
    """Separate a leading "cd DIR &&" or "cd DIR || exit 1;" from the rest."""
    found = re.match(r"cd ([^\s;&|<>$()\x60]+)\s*(?:&&|\|\|\s*exit 1\s*;)\s*(.+)", command, re.S)
    return (found[1], found[2]) if found else ("", command)


def input_note(pid):
    """A script sent through standard input is not part of the command, so say it is there."""
    try:
        mode = os.stat(f"{PROC}/{pid}/fd/0").st_mode
    except OSError:
        return ""
    if stat.S_ISREG(mode):
        return f"Also sends the contents of {_link(pid, 'fd/0')}, not shown here"
    if stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode):
        return "May also send piped input, not shown here"
    return ""


def origin(pid):
    who = ""
    for p in ancestors(pid)[1:]:
        args = argv(p)
        names = {name(p), os.path.basename(args[0]) if args else ""}
        if any(os.path.basename(a) == "atlas-pty" for a in args[:3]):
            refs = environ(pid).get("ATLAS_RUNBOOK_REFS", "")
            who = f"Atlas runbook {refs}".strip()
            break
        agent = next((label for key, label in AGENTS.items() if key in names), "")
        if agent:
            key = environ(pid).get("ATLAS_AGENT_KEY", "")
            who = f"{agent}, Atlas agent {key}" if key else agent
            break
    who = who or "A terminal or script"
    folder = _link(pid, "cwd")
    home = os.path.expanduser("~")
    if folder == home or folder.startswith(home + "/"):
        folder = "~" + folder[len(home) :]
    return f"{who} in {folder}" if folder else who


def describe_ssh(pid):
    """(destination, lines) for an ssh process."""
    host, command = parse_ssh(argv(pid))
    lines = []
    wrapper = next((p for p in reversed(ancestors(pid)[1:4]) if name(p) in WRAPPERS), None)
    if wrapper:
        lines.append(f"Command: {shorten(clean(shlex.join(argv(wrapper))))}")
    else:
        folder, command = split_directory(command)
        lines.append(f"Command: {shorten(clean(command))}" if command else "Command: none, opens a session")
        if folder:
            lines.append(f"Server folder: {clean(folder)}")
        lines.append(clean(input_note(pid)))
    lines.append(f"From: {clean(origin(pid))}")
    return clean(host) or "unknown server", [line for line in lines if line]


def waiting():
    """What is using the key now, as (title, lines). ssh talks to it through a helper process."""
    found = []
    for entry in os.listdir(PROC):
        if not entry.isdigit():
            continue
        pid = int(entry)
        program, parent = _stat(pid)
        if program == SSH_HELPER and name(parent) == "ssh":
            host, lines = describe_ssh(parent)
            found.append((f"ssh {host}", lines))
        elif program in FIDO_TOOLS:
            about = environ(pid).get(ABOUT, "")
            if about:
                found.append(("Atlas", [shorten(clean(about), 900)]))
            else:
                found.append((program, [f"From: {clean(origin(pid))}"]))
    return found


def touch_message():
    found = waiting()
    if not found:
        return "Touch the YubiKey", (
            "No ssh command or Atlas approval is asking. It may be a website or another program.\n"
            "If you did not start anything, do not touch it."
        )
    if len(found) == 1:
        title, lines = found[0]
        return f"Touch the YubiKey: {title}", "\n".join(lines)
    body = "\n\n".join("\n".join([title, *lines]) for title, lines in found)
    return f"Touch the YubiKey: {len(found)} requests are waiting", body


def wrap(text):
    return "\n".join(
        piece
        for line in text.split("\n")
        for piece in (textwrap.wrap(line, WIDTH, break_on_hyphens=False, replace_whitespace=False) or [""])
    )


def askpass_prompt(prompt, kind, parent):
    """The prompt with the command above it, or unchanged when it is not about a security key."""
    touch = kind == "none"
    if name(parent) != "ssh" or not (touch or re.match(r"Enter PIN (and confirm user presence )?for \S+ key ", prompt)):
        return prompt
    host, lines = describe_ssh(parent)
    text = wrap("\n".join([f"ssh {host}", *lines, "", prompt]))
    # The touch window guesses whether its text is HTML, so give it HTML that is escaped.
    return "<qt>" + html.escape(text).replace("\n", "<br>") + "</qt>" if touch else text


def askpass(args):
    target = os.environ["KEY_PROMPT_KSSHASKPASS"]
    try:
        if args:
            args = [askpass_prompt(args[0], os.environ.get("SSH_ASKPASS_PROMPT", ""), os.getppid()), *args[1:]]
    except Exception as e:  # The PIN window has to open whatever happens here
        print(f"key-prompt: {e!r}", file=sys.stderr)
    os.execv(target, [target, *args])


class Notification:
    def __init__(self):
        self.id = None

    def show(self, title, body):
        shown = subprocess.run(
            ["notify-send", "--print-id", "--app-name=YubiKey", "--icon=yubikey-touch-detector", "--urgency=critical",
             "--expire-time=0", "--hint=boolean:transient:true", "--", title, html.escape(body, quote=False)],
            capture_output=True, text=True, timeout=10,
        )
        if shown.returncode:
            print(f"key-prompt: {shown.stderr.strip()}", file=sys.stderr, flush=True)
        self.id = shown.stdout.strip() or None

    def close(self):
        if self.id:
            subprocess.run(
                ["gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications",
                 "--object-path", "/org/freedesktop/Notifications",
                 "--method", "org.freedesktop.Notifications.CloseNotification", self.id],
                capture_output=True, timeout=10,
            )
        self.id = None


def follow(connection, notification):
    """Read the detector's five-character messages (U2F_1, U2F_0, ...) until it goes away."""
    active, buffer = set(), b""
    while data := connection.recv(64):
        buffer += data
        while len(buffer) >= 5:
            message, buffer = buffer[:5].decode("ascii", "replace"), buffer[5:]
            was = bool(active)
            (active.add if message.endswith("1") else active.discard)(message[:3])
            if active and not was:
                try:
                    title, body = touch_message()
                except Exception as e:
                    print(f"key-prompt: {e!r}", file=sys.stderr, flush=True)
                    title, body = "Touch the YubiKey", "Could not read which command is asking"
                notification.show(title, body)
            elif was and not active:
                notification.close()


def watch():
    path = os.path.join(os.environ["XDG_RUNTIME_DIR"], "yubikey-touch-detector.socket")
    notification = Notification()
    while True:
        try:
            with socket.socket(socket.AF_UNIX) as connection:
                connection.connect(path)
                follow(connection, notification)
        except (OSError, subprocess.SubprocessError) as e:
            print(f"key-prompt: {e!r}", file=sys.stderr, flush=True)
        try:
            notification.close()
        except (OSError, subprocess.SubprocessError):
            pass
        time.sleep(2)


if __name__ == "__main__":
    if sys.argv[1:2] == ["watch"]:
        watch()
    else:
        askpass(sys.argv[2:])
