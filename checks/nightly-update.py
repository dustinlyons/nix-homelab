"""Scenarios for felix's nightly update script. Run by nightly-update.nix."""
import os
import subprocess
import sys
import time

SCRIPT, ROOT = sys.argv[1], sys.argv[2]
REPO, ORIGIN, CTL, HOME = (f"{ROOT}/{name}" for name in ("repo", "origin.git", "ctl", "home"))
STATE = f"{HOME}/.local/state/nixos-nightly-update"
NIGHTLY_COMMIT = "chore: nightly flake update"


def sh(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout.rstrip("\n")


def git(*args):
    return sh("git", "-C", REPO, *args)


def write(path, text):
    with open(path, "w") as fh:
        fh.write(text)


def read(path):
    if not os.path.exists(path):
        return ""
    with open(path) as fh:
        return fh.read()


def snapshot():
    return {
        "main": git("rev-parse", "main"),
        "origin": sh("git", "-C", ORIGIN, "rev-parse", "main"),
        "switches": len(read(f"{CTL}/switches").splitlines()),
    }


class Nightly:
    """One run of the script. Keyword arguments set what the stand-ins do:
    new_inputs (the flake.lock that nix flake update writes), update_fails,
    build_fails, broken_hosts (hosts that do not evaluate) and during_build
    (shell commands run while the system is being built) and atlas_down. args
    are the script's arguments."""

    FLAGS = ("new-inputs", "update-fails", "build-fails", "broken-hosts", "during-build", "atlas-down")

    def __init__(self, *args, **flags):
        for name in self.FLAGS + ("notifications", "atlas"):
            if os.path.exists(f"{CTL}/{name}"):
                os.remove(f"{CTL}/{name}")
        for name, text in flags.items():
            write(f"{CTL}/{name.replace('_', '-')}", text)
        before = snapshot()
        run = subprocess.run([SCRIPT, *args], capture_output=True, text=True, cwd=REPO)
        after = snapshot()
        self.ok = run.returncode == 0
        self.status = run.returncode
        # The ticket commands sent to Atlas, without reading the ticket.
        self.atlas = [
            line.split()[1] for line in read(f"{CTL}/atlas").splitlines()
            if line.startswith("ticket ") and not line.startswith("ticket show")
        ]
        self.atlas_text = read(f"{CTL}/atlas")
        self.log = run.stdout + run.stderr
        self.notifications = read(f"{CTL}/notifications")
        self.committed = (
            after["main"] != before["main"]
            and git("log", "-1", "--format=%s", "main").startswith(NIGHTLY_COMMIT)
        )
        self.pushed = after["origin"] != before["origin"]
        self.switched = after["switches"] - before["switches"]
        tmp = os.environ.get("TMPDIR", "/tmp")
        self.leftovers = git("worktree", "list").splitlines()[1:] + [
            entry for entry in os.listdir(tmp) if entry.startswith("nixos-nightly.")
        ]


results = []


def expect(name, run, ok=True, committed=False, pushed=False, switched=0, says=None, checkout=True, atlas=()):
    """says is text the desktop notification must contain; None means that no
    notification is sent. checkout is any further condition on the repository.
    atlas lists the ticket commands sent to Atlas, in order."""
    checks = {
        "exit status": run.ok == ok,
        "lock commit on main": run.committed == committed,
        "push": run.pushed == pushed,
        "switches": run.switched == switched,
        "notification": (says in run.notifications) if says else run.notifications == "",
        "temporary worktree left behind": not run.leftovers,
        "checkout": bool(checkout),
        f"Atlas calls {run.atlas}": run.atlas == list(atlas),
    }
    wrong = [what for what, good in checks.items() if not good]
    print(f"{'FAIL' if wrong else 'ok  '} {name}" + (f": {', '.join(wrong)}" if wrong else ""), flush=True)
    if wrong:
        print(f"--- output\n{run.log}--- notifications\n{run.notifications}---", flush=True)
    results.append(not wrong)


def lock():
    return read(f"{REPO}/flake.lock")


def state(name):
    return read(f"{STATE}/{name}").strip()


def status():
    return git("status", "--porcelain", "--untracked-files=no")


os.makedirs(HOME)
os.makedirs(CTL)
os.environ["HOME"] = HOME
write(
    f"{HOME}/.gitconfig",
    "[user]\n\tname = Nightly Check\n\temail = nightly@example.invalid\n[init]\n\tdefaultBranch = main\n",
)
sh("git", "init", "--quiet", "--bare", ORIGIN)
sh("git", "init", "--quiet", REPO)
for name, text in (
    ("flake.nix", "{ }\n"),
    ("flake.lock", "lock 1\n"),
    ("config.txt", "configuration\n"),
    ("notes.txt", "notes\n"),
):
    write(f"{REPO}/{name}", text)
git("add", "--all")
git("commit", "--quiet", "-m", "initial commit")
git("remote", "add", "origin", ORIGIN)
git("push", "--quiet", "--set-upstream", "origin", "main")

expect("first run, no new inputs", Nightly(), switched=1, says="from local main")
expect("already up to date", Nightly())

run = Nightly(new_inputs="lock 2\n")
expect(
    "new inputs, clean checkout", run,
    committed=True, pushed=True, switched=1, says="switched to the new generation",
    checkout=lock() == "lock 2\n" and status() == ""
    and git("show", "--format=", "--name-only", "main") == "flake.lock",
)

write(f"{REPO}/config.txt", "configuration, being edited\n")
write(f"{REPO}/notes.txt", "notes, staged\n")
git("add", "notes.txt")
run = Nightly(new_inputs="lock 3\n")
expect(
    "new inputs, uncommitted edits in the checkout", run,
    committed=True, pushed=True, switched=0, says="has uncommitted changes",
    checkout=lock() == "lock 3\n" and status() == " M config.txt\nM  notes.txt",
)
git("reset", "--quiet", "--hard")

expect("switches once the checkout is clean again", Nightly(), switched=1, says="from local main")

git("checkout", "--quiet", "-b", "feature")
run = Nightly(new_inputs="lock 4\n")
expect(
    "new inputs, checkout on another branch", run,
    committed=True, pushed=True, switched=0, says="is not on main",
    checkout=git("symbolic-ref", "--short", "HEAD") == "feature" and lock() == "lock 3\n" and status() == "",
)
git("checkout", "--quiet", "main")

write(f"{REPO}/flake.lock", "edited by hand\n")
run = Nightly(new_inputs="lock 5\n")
expect(
    "flake.lock edited in the checkout", run,
    says="flake.lock has uncommitted changes", checkout=lock() == "edited by hand\n",
)
git("checkout", "--", "flake.lock")

expect(
    "nix flake update fails while Atlas is down", Nightly(update_fails="", atlas_down=""),
    ok=False, says="Atlas could not be asked", checkout=not state("ticket"),
)

run = Nightly(new_inputs="lock 5\n", build_fails="")
expect(
    "new lock does not build, Atlas is asked", run,
    ok=False, says="Atlas is working on it in ATL-1", atlas=("create", "update", "start"),
    checkout=lock() == "lock 4\n" and state("ticket") == "ATL-1"
    and "stand-in-broken" in run.atlas_text and "failed at: build" in state("last-run"),
)

expect(
    "still broken the next night, same ticket", Nightly(new_inputs="lock 5\n", build_fails=""),
    ok=False, says="Atlas is working on it in ATL-1", atlas=("note", "start"),
)

write(f"{CTL}/atlas-status", "Backlog\n")
expect(
    "still broken, ticket on hold", Nightly(new_inputs="lock 5\n", build_fails=""),
    ok=False, says="ATL-1, which is Backlog", atlas=("note",),
)

expect("check passes and changes nothing", Nightly("check", new_inputs="lock 5\n"), checkout=lock() == "lock 4\n" and "passed" in state("last-check"))

git("checkout", "--quiet", "-b", "workaround")
write(f"{REPO}/gam.nix", "# WORKAROUND(ATL-1): broken\n{ }\n")
git("add", "gam.nix")
git("commit", "--quiet", "-m", "workaround")
run = Nightly("check", "HEAD", new_inputs="lock 5\n")
expect("check refuses a workaround without an Obligation", run, ok=False, checkout="do not name the Obligation" in run.log)
write(f"{REPO}/gam.nix", "# WORKAROUND(ATL-1, OBL-2): broken\n{ }\n")
git("commit", "--quiet", "--all", "-m", "name the obligation")
expect("check accepts one that names it", Nightly("check", "HEAD", new_inputs="lock 5\n"))
git("checkout", "--quiet", "main")

for _ in range(5):
    run = Nightly("check", new_inputs="lock 5\n", build_fails="")
expect("the fifth failed check stops the work", run, ok=False, checkout="Stopped until" in run.log)
run = Nightly("check", new_inputs="lock 5\n")
expect("a stopped check is refused", run, ok=False, checkout=run.status == 75)
expect("a stopped run does nothing", Nightly(new_inputs="lock 5\n"))
write(f"{STATE}/stopped-until", f"{int(time.time()) - 60}\nold stop\n")

run = Nightly(new_inputs="lock 5\n", broken_hosts="garfield\n")
expect(
    "new lock breaks another host", run,
    committed=True, pushed=False, switched=1, says="does not evaluate for: garfield",
    atlas=("note",), checkout=not state("ticket") and "updated and switched" in state("last-run"),
)

run = Nightly(new_inputs="lock 6\n")
expect(
    "main already ahead of origin", run,
    committed=True, pushed=False, switched=1, says="not on origin",
)
git("push", "--quiet", "origin", "main")

run = Nightly(
    new_inputs="lock 7\n",
    during_build=f'[ -e {CTL}/moved ] || git -C {REPO} commit --quiet --allow-empty -m "made during the build"; touch {CTL}/moved\n',
)
expect(
    "main moves during the build, the new main is tested and gets the lock", run,
    committed=True, pushed=False, switched=1, says="not on origin",
    checkout=lock() == "lock 7\n" and git("log", "-1", "--skip=1", "--format=%s") == "made during the build",
)

run = Nightly(
    new_inputs="lock 8\n",
    during_build=f'git -C {REPO} commit --quiet --allow-empty -m "made during the build"\n',
)
expect(
    "main moves during every build", run,
    ok=False, says="main moved during each of 3 builds", atlas=("create", "update", "start"),
    checkout=lock() == "lock 7\n" and git("log", "-1", "--format=%s") == "made during the build",
)
expect("switches to what main has now", Nightly(), atlas=("note",))

expect("already up to date again", Nightly())

sys.exit(0 if all(results) else 1)
