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

```sh
# Build and switch current host
nix run .#build-switch

# Build, switch, and restart Emacs daemon
nix run .#build-switch-emacs

# Switch a specific NixOS host
sudo nixos-rebuild switch --flake .#felix
nixos-rebuild switch --flake .#garfield --target-host garfield --sudo

# Update flake inputs
nix flake update
```

## Secrets

Encrypted `.age` secrets live in a separate private `nix-secrets` repository and are decrypted declaratively via `agenix`.

## License

Released under the [BSD-3-Clause License](LICENSE).
