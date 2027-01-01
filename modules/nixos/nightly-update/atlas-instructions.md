Find out why the update stopped, and get `nightly-update check` to pass.

1. Run `nightly-update status` before every attempt. If it says the work is stopped, add what you know to this ticket and end the session. Do not lift a stop yourself. The next nightly run adds its result here and starts you again if it still fails.
2. Run `nightly-update check`. It updates the inputs and builds main with the code the service uses. It commits, pushes and switches nothing. If it passes, the cause was temporary (a failed download, for example): record that here and change nothing.
3. Otherwise fix it in your worktree, commit, and run `nightly-update check HEAD` there. Only committed changes are built. After 5 failed checks, checks stop until the next nightly run.
4. If you cannot fix it today, run `nightly-update stop "reason"`.
5. Get approval for the merge to main in the usual way. In the request, list the other commits on main that the next update will install with it. Never run the switch yourself: Dustin runs `nightly-update`, or the next nightly run installs it.

A change that only works around a fault in someone else's package is a workaround. For each one:

- Put it in its own file in `overlays/` when you can, so that removing it means deleting the file.
- Before you commit it, register an Obligation to remove it (see docs/obligations.md in the Atlas checkout). Use yourself as owner, `program_manager` as manager, this ticket as parent, trigger `date`, due in 14 days, and a stable key such as `remove-workaround-<package>`. The proof: remove the workaround on a branch and run `nightly-update check HEAD`. If it passes, get the removal merged. If it fails, ask for a deferral of 14 days and link the upstream issue.
- Start the file with a comment in this form. The check refuses a workaround that names no Obligation: `# WORKAROUND(ATL-1, OBL-2): what is broken and when this can go`
