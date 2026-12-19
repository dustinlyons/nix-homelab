# nix-homelab

A personal NixOS and macOS configuration, managed as a single Nix flake. It describes one desktop workstation, one home server and one MacBook, and builds each of them from shared modules.

It is published as a working example of how a multi-machine flake can be organized. It is not a framework, and it is tied to my hardware, accounts and private secrets, so expect to adapt it rather than use it as is. If you want a clean, forkable starting point for your own NixOS or macOS machine (or AI coding agent), use **[dustinlyons/nixos-config](https://github.com/dustinlyons/nixos-config)** instead.

## What's in it

- **NixOS** hosts built with `nixosSystem`, partitioned declaratively with [`disko`](https://github.com/nix-community/disko).
- **macOS** via [`nix-darwin`](https://github.com/LnL7/nix-darwin) and `nix-homebrew` (casks are pinned and managed from Nix).
- **User environment** (shell, git, tmux, terminal, editor) through [Home Manager](https://github.com/nix-community/home-manager), shared across Linux and macOS.
- **Secrets** encrypted with [`agenix`](https://github.com/ryantm/agenix). The encrypted `.age` files live in a separate private repository and are pulled in as a flake input, so none are committed here.
- **Emacs** configured as a literate Org file that is tangled at build time.
- **Custom overlays** for software that is missing or out of date in nixpkgs, mostly AppImage wrappers and small CLIs.

## Hosts

| Host | Platform | Role |
|---|---|---|
| `felix` | NixOS (`x86_64-linux`, KDE Plasma 6 on Wayland) | Primary desktop workstation. Also runs always-on development services, a Jenkins controller, nightly restic backups and unattended nightly updates. |
| `garfield` | NixOS (`x86_64-linux`) | Home server: Home Assistant, n8n, a GitHub Actions runner, a Jenkins build agent and the restic backup target for felix. |
| `darwin` | macOS (`aarch64-darwin` and `x86_64-darwin`) | MacBook Pro. |

## Layout

```
.
├── flake.nix        # Inputs, host definitions, and the `nix run` apps
├── hosts/
│   ├── darwin/      # macOS system configuration
│   └── nixos/
│       ├── felix/   # Desktop workstation
│       └── garfield/# Home server
├── modules/
│   ├── shared/      # Used by every platform: packages, Home Manager, fonts, Emacs, agenix
│   ├── nixos/       # Linux-only: services, backups, CI, workstation baseline
│   └── darwin/      # macOS-only: Homebrew casks, dock, secrets
├── overlays/        # Every .nix file here is loaded automatically
├── apps/            # Shell scripts behind `nix run .#<name>`, one directory per system
└── tests/           # Tests for helper scripts
```

A few conventions hold the pieces together:

- **Shared first, then platform-specific.** Cross-platform configuration goes in `modules/shared`. The `nixos` and `darwin` modules import it and add to it. Package lists work the same way: each platform's list is extended with the shared list.
- **Hosts are thin.** A host directory lists which modules it imports and holds only what is unique to that machine, such as hardware, filesystems and the services it runs. Felix and garfield each import the shared NixOS pieces they need.
- **Overlays load themselves.** `modules/shared/default.nix` imports everything in `overlays/`, so adding a package means adding one file.
- **Secrets are optional at build time.** Secret modules check that the encrypted file exists before declaring it, so a checkout without access to the private secrets repository can still evaluate most of the configuration.
- **Flakes only see tracked files.** A new file must be `git add`ed before it can be built.

## Usage

The `build-switch` app detects the current machine's hostname (`felix`, `garfield`, or the macOS architecture) and prefetches the private flake inputs before switching:

```sh
# Build and switch the current host
nix run .#build-switch

# Build, switch, and restart the Emacs daemon
nix run .#build-switch-emacs

# Target a specific host explicitly
nix run .#build-switch -- --host felix

# Deploy to a remote NixOS host (uses your SSH config and agent, sudo on the target)
nix run .#build-switch -- --host garfield --target-host garfield --sudo

# macOS: build without switching, or roll back
nix run .#build
nix run .#rollback

# Remove old generations and optimize the Nix store
nix run .#clean

# Update flake inputs
nix flake update
```

To validate changes without switching, run `nix flake check`. CI lints the Nix code with `statix`.

## Secrets

Encrypted `.age` files live in a separate private `nix-secrets` repository and are decrypted at activation time by `agenix` using each host's SSH key. This repository only references them by name. Without access to that repository, the hosts that need secrets will not fully build, which is expected.

## License

Released under the [BSD-3-Clause License](LICENSE).
