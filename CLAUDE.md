# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository overview

One Nix flake that builds three machines from shared modules. README.md describes the layout and conventions. This file covers what you need to change the configuration safely.

| Host | Platform | Role | Host configuration |
|---|---|---|---|
| `felix` | NixOS, x86_64-linux | Primary desktop: KDE Plasma 6 on Wayland, always-on development services, Jenkins controller, nightly backups and updates | `hosts/nixos/felix/default.nix` |
| `garfield` | NixOS, x86_64-linux | Home server: Home Assistant, GitHub Actions runners, Jenkins agent, AppImage file host | `hosts/nixos/garfield/default.nix` and `hardware-configuration.nix` |
| MacBook Pro | macOS with nix-darwin | Laptop | `hosts/darwin/default.nix` |

felix imports the workstation baseline in `modules/nixos/workstation.nix`. garfield does not. It declares its own baseline in its host file, so a setting added to `workstation.nix` does not reach garfield.

felix keeps one boot entry (`configurationLimit = 1`, because its EFI partition is 96 MB). A system that does not boot cannot be rolled back from the boot menu, so take care with kernel, bootloader and filesystem changes.

## Desktop environment (felix)

- Display server: Wayland, not X11
- Desktop: KDE Plasma 6 with KWin

Check that a GUI package works on Wayland before adding it. X11-only tools such as screenkey do not work in this session. Some X11 applications run through XWayland.

## Commands

### Build and switch

```bash
# Build and switch the machine you are on
nix run .#build-switch

# The same, then restart the Emacs daemon (NixOS)
nix run .#build-switch-emacs

# Deploy garfield from felix
nix run .#build-switch -- --host garfield --target-host garfield --sudo

# Update the inputs, build, commit flake.lock and switch, as the nightly service does (felix)
nix run .#nightly-update

# macOS only: build without switching, or roll back
nix run .#build
nix run .#rollback

# Delete generations older than 7 days and rebuild the boot entries
nix run .#clean
```

On NixOS these select `nixosConfigurations.<hostname>`. There is no fallback to another host, and `--target-host` is refused without `--host`.

The switch needs sudo. When there is no terminal, sudo opens a KDE password dialog and waits for the user to type the password.

### Check without switching

```bash
# Evaluate felix and garfield and build the checks in checks/
nix flake check

# Build one host without activating it
nixos-rebuild build --flake .#felix

# The lint that CI runs
nix run nixpkgs#statix -- check .
```

The files are not formatted with one formatter. Match the style around your change and do not reformat files you are not changing.

## Nightly update (felix)

`modules/nixos/nightly-update.nix` runs at 04:30. It updates `flake.lock` in a temporary worktree of `main`, test-builds felix, commits the lock to `main` and switches. If a run fails, it opens an Atlas ticket (or adds to the open one) and starts an agent on it. What that means when you work here:

- It switches felix only when `~/src/nix-homelab` is on `main` with no uncommitted changes to tracked files. Otherwise it still commits the new lock, leaves the running system alone and sends a desktop notification. Commit finished work, and do branch work in a separate git worktree so that this checkout stays on `main`.
- It skips the run when `flake.lock` itself has uncommitted changes.
- It pushes its lock commit only when that is the only commit origin lacks, and only if garfield and the MacBook still evaluate against the new lock.
- If `main` moves during a run, it starts again from the new `main`, so the lock that gets committed was built with what `main` has.
- `nightly-update` works in any directory on felix (`nix run .#nightly-update` is the same program). With no arguments it starts the service and follows its log. `nightly-update check [REF]` updates the inputs and builds with the same code, without root, and commits, pushes and switches nothing. `nightly-update status`, `stop`, `resume` and `logs` do what they say. A stop, or five failed checks, lasts until shortly before the next nightly run.
- A change that only works around a fault in someone else's package starts with `# WORKAROUND(ATL-1, OBL-2): reason`, where the Obligation is the dated check to remove it. `nightly-update check REF` refuses one without an Obligation.
- `modules/nixos/nightly-update/atlas-instructions.md` is what the Atlas agent is told.
- `checks/nightly-update.nix` runs the script against a scratch repository. After changing `modules/nixos/nightly-update/script.nix`, run `nix build .#checks.x86_64-linux.nightly-update -L`.

## Working with this repository

### New files must be tracked by git

Nix flakes only see files that git tracks. After creating any file (overlay, module, script), run `git add` on it before building. Otherwise the build fails as if the file did not exist.

### Adding packages

- Every machine: `modules/shared/packages.nix`
- Both NixOS hosts, installed through Home Manager: `modules/nixos/packages.nix`
- garfield only: `modules/nixos/garfield-packages.nix`
- macOS only: `modules/darwin/packages.nix`, and `modules/darwin/casks.nix` for Homebrew casks

### Overlays

`modules/shared/default.nix` loads every `.nix` file in `overlays/`. The same file excludes some overlays on some hosts (`excludeForHost`).

### Shell, git, tmux and terminal

- Cross-platform: `modules/shared/home-manager.nix` (zsh, git, vim, Alacritty, tmux, ssh)
- NixOS only: `modules/nixos/home-manager.nix`, with Plasma shortcuts, panels and window rules in `modules/nixos/kde-config.nix`. A window rule made in System Settings lasts only until the next rebuild; add it to `window-rules` there to keep it.
- macOS only: `modules/darwin/home-manager.nix`

### Secrets

Secrets are encrypted with agenix. The `.age` files live in the private `nix-secrets` repository, which is the `secrets` flake input. This repository only names them:

- `modules/shared/dot-secrets.nix`: the list deployed to `~/.secrets/` on every host
- `modules/nixos/workstation-secrets.nix` (felix), `modules/nixos/garfield-secrets.nix` and `modules/darwin/secrets.nix`: the host-specific ones

A name in `dot-secrets.nix` is deployed only once its `.age` file exists in the locked input, so run `nix flake update secrets` after adding a file to `nix-secrets`.

This repository is public. Never put a secret, a private address or a customer detail in it.

### Claude Code configuration

`modules/shared/claude-config.nix` links `~/.claude/CLAUDE.md`, `settings.json`, `commands`, `hooks` and `skills` from the private `claude-config` flake input. Change them in that repository, not in `~/.claude`.

### Emacs

The configuration is a literate Org file, `modules/shared/config/emacs/config.org`.

- `init.el` loads `config.org` from this checkout when Emacs starts, through `~/.local/share/src/nix-homelab`. Emacs then writes the tangled `config.el` next to it. `config.el` is tracked, so commit it together with `config.org`.
- After editing `config.org`, restart the daemon with `emacsclient -e "(kill-emacs)"`. No rebuild is needed.
- A new package also goes in `modules/shared/emacs.nix`, and then needs `nix run .#build-switch-emacs`.
- `init.el` is installed by Home Manager, so a change to it needs a rebuild.
- When keybindings or features change, update the cheatsheets in `~/cheatsheets/` (`emacs.md` and the others).

### System-specific changes

- felix boot, kernel, filesystems and GPU: `hosts/nixos/felix/default.nix`
- garfield: `hosts/nixos/garfield/default.nix`
- macOS system settings: `hosts/darwin/default.nix`

## CI

GitHub Actions runs `statix check` on pushes and pull requests to `main` (`.github/workflows/lint.yml`). It cannot evaluate the hosts, because the `secrets` and `claude-config` inputs are private. The nightly update on felix is what builds felix and evaluates the other two hosts. Dependabot updates the actions that the workflow uses. Nothing in CI updates `flake.lock`.
