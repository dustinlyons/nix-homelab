# nix-homelab

Personal NixOS and macOS (`nix-darwin`) homelab and workstation configuration managed with Nix Flakes, Home Manager, `disko`, and `agenix`.

> Looking for a clean, forkable starter framework for your own NixOS / macOS machine (or AI coding agent)? Check out **[dustinlyons/nixos-config](https://github.com/dustinlyons/nixos-config)**.

## Hosts

| Host | Platform | Role |
|---|---|---|
| `felix` | NixOS (`x86_64-linux`, KDE Plasma 6 / Wayland) | Primary desktop workstation, Atlas 3.0 services, Jenkins controller, nightly auto-updates |
| `garfield` | NixOS (`x86_64-linux`) | Homelab server — Home Assistant, GitHub Actions runner, Jenkins worker, restic backup target, LAN services |
| `dell-laptop` | NixOS (`x86_64-linux`, KDE Plasma 6 / Wayland) | Portable Linux workstation (+ `dell-laptop-vm` VM target) |
| `darwin` | macOS (`aarch64-darwin` / `x86_64-darwin`) | MacBook Pro (`nix-darwin` + `nix-homebrew`) |

## Common Commands

`nix run .#build-switch` automatically detects the current machine's hostname (`felix`, `garfield`, `dell-laptop`, or macOS architecture) and prefetches private flake inputs before switching:

```sh
# Build and switch the current host (auto-detects hostname)
nix run .#build-switch

# Build, switch, and restart the Emacs daemon
nix run .#build-switch-emacs

# Target a specific host explicitly
nix run .#build-switch -- --host felix

# Deploy to a remote NixOS host (uses your SSH config/agent, --sudo on target)
nix run .#build-switch -- --host garfield --target-host garfield --sudo

# Clean old generations and optimize the Nix store
nix run .#clean

# Update flake inputs
nix flake update
```

## Secrets

Encrypted `.age` secrets live in a separate private `nix-secrets` repository and are decrypted declaratively via `agenix`.

## License

Released under the [BSD-3-Clause License](LICENSE).
