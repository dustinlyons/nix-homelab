{ config, lib, pkgs, modulesPath, user, agenix, ... }:

# Shared NixOS workstation baseline imported by `hosts/nixos/felix`.
# Host-specific hardware (filesystems, GPU/EDID, disk layout, always-on
# servers, gaming) lives in the host's own directory.
let
  myEmacs = import ../shared/emacs.nix { inherit pkgs; };
  key-prompt = import ./config/key-prompt { inherit pkgs; };
in
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")

    # Cross-platform overlays, packages, home-manager defaults
    ../shared

    # Agenix secrets management (decrypts with host SSH key at boot)
    agenix.nixosModules.default
    ./workstation-secrets.nix

    # Kills dev servers left in deleted worktrees and orphaned demo Postgres
    ./dev-reaper.nix
  ];

  # Hardware platform & unfree packages
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  nixpkgs.config.allowUnfree = true;

  # Bootloader baseline (configurationLimit & kernelParams set per host)
  boot = {
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
    kernelPackages = lib.mkDefault pkgs.linuxPackages_latest;

    kernel.sysctl = {
      "fs.inotify.max_user_watches" = 1048576;
      # zram tuning: swapping to RAM is cheap, so prefer it over dropping page
      # cache, and don't read ahead (no seek cost to amortize).
      "vm.swappiness" = 180;
      "vm.page-cluster" = 0;
    };
  };

  # Compressed swap in RAM so memory pressure degrades gracefully instead of
  # invoking the OOM killer immediately. Priority 100 keeps zram ahead of any
  # host-level disk swapfile backstop.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = lib.mkDefault 50;
    priority = lib.mkDefault 100;
  };

  # Act on runaway user scopes (e.g., an agent shell or scratchpad DB eating
  # 30+ GiB) before the whole machine stalls into a global kernel OOM kill.
  systemd.oomd = {
    enable = true;
    enableUserSlices = true;
    settings.OOM = {
      DefaultMemoryPressureLimit = "80%";
      DefaultMemoryPressureDurationSec = "20s";
    };
  };

  hardware = {
    enableRedistributableFirmware = true;

    bluetooth = {
      enable = true;
      powerOnBoot = true;
    };

    graphics = {
      enable = true;
      enable32Bit = true;
    };
  };

  # Networking & firewall baseline
  networking = {
    useDHCP = lib.mkDefault true;
    networkmanager.enable = true;

    # Default-deny inbound firewall. Dev servers (MariaDB, PHP, Vite, Storybook)
    # remain unreachable from the client VLAN. Hosts may append extra rules via
    # networking.firewall.extraCommands / extraStopCommands.
    firewall = {
      enable = true;
      allowedTCPPorts = [ ];
      extraCommands = lib.mkBefore ''
        # SSH from the two LAN VLANs and the UDM's remote-access VPN.
        iptables -A nixos-fw -p tcp --dport 22 -s 10.0.10.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp --dport 22 -s 192.168.0.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp --dport 22 -s 192.168.1.0/24 -j nixos-fw-accept

        # mDNS from the client VLAN (Chrome casting, LAN discovery).
        iptables -A nixos-fw -p udp --dport 5353 -s 192.168.0.0/24 -j nixos-fw-accept

        # KDE Connect from the client VLAN, where the phone is.
        iptables -A nixos-fw -p tcp --dport 1714:1764 -s 192.168.0.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p udp --dport 1714:1764 -s 192.168.0.0/24 -j nixos-fw-accept
      '';
      extraStopCommands = lib.mkBefore ''
        iptables -D nixos-fw -p tcp --dport 22 -s 10.0.10.0/24 -j nixos-fw-accept 2>/dev/null || true
        iptables -D nixos-fw -p tcp --dport 22 -s 192.168.0.0/24 -j nixos-fw-accept 2>/dev/null || true
        iptables -D nixos-fw -p tcp --dport 22 -s 192.168.1.0/24 -j nixos-fw-accept 2>/dev/null || true
        iptables -D nixos-fw -p udp --dport 5353 -s 192.168.0.0/24 -j nixos-fw-accept 2>/dev/null || true
        iptables -D nixos-fw -p tcp --dport 1714:1764 -s 192.168.0.0/24 -j nixos-fw-accept 2>/dev/null || true
        iptables -D nixos-fw -p udp --dport 1714:1764 -s 192.168.0.0/24 -j nixos-fw-accept 2>/dev/null || true
      '';

      # KDE Connect over Tailscale. Discovery does not cross the tailnet, so
      # the phone is added there by its Tailscale address.
      interfaces.tailscale0 = {
        allowedTCPPortRanges = [ { from = 1714; to = 1764; } ];
        allowedUDPPortRanges = [ { from = 1714; to = 1764; } ];
      };
    };

    extraHosts = ''
      10.0.10.2 lab-1
      10.0.10.3 lab-2
    '';
  };

  # Time zone & locale
  time.timeZone = "America/Kentucky/Louisville";

  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  programs = {
    zsh.enable = true;

    # KDE Connect: phone notifications, shared clipboard and file transfer.
    # Its own firewall rule opens 1714-1764 to every network, so that is off
    # and the ports are opened above for the client VLAN and Tailscale only.
    kdeconnect = {
      enable = true;
      openFirewall = false;
    };

    # Reports when a YubiKey waits for a touch. key-prompt-watch below shows the
    # notification, because the detector cannot say which command is asking.
    yubikey-touch-detector = {
      enable = true;
      libnotify = false;
    };

    # The PIN window, with the command that is asking above the prompt.
    ssh.askPassword = "${key-prompt}/bin/key-prompt-askpass";
  };
  console.useXkbConfig = true;

  systemd.user.services.key-prompt-watch = {
    description = "Show which command is waiting for a YubiKey touch";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" "yubikey-touch-detector.socket" ];
    serviceConfig = {
      ExecStart = "${key-prompt}/bin/key-prompt-watch";
      Restart = "always";
      RestartSec = 2;
    };
  };

  # Desktop, audio, printing, SSH & input services
  services = {
    emacs = {
      enable = true;
      package = myEmacs;
    };

    xserver = {
      enable = true;
      xkb = {
        layout = "us";
        options = "ctrl:nocaps";
      };
    };

    displayManager.sddm.enable = true;
    desktopManager.plasma6.enable = true;

    printing.enable = true;
    pulseaudio.enable = false;

    pipewire = {
      enable = true;
      alsa = {
        enable = true;
        support32Bit = true;
      };
      pulse.enable = true;
    };

    openssh = {
      enable = true;
      openFirewall = false;
      settings = {
        PermitRootLogin = "prohibit-password";
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };

    blueman.enable = true;

    keyd = {
      enable = true;
      keyboards.default.settings.main = {
        end = "sysrq"; # Map End key to Print Screen
      };
    };
  };

  # Authorized SSH public keys for first-boot access on fresh nixos-anywhere
  # installs (where dustin has no password yet and SDDM autoLogin is off).
  # SSH remains restricted to LAN/VPN subnets by the iptables rules above.
  users.users =
    let
      dustinSshKeys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAMa1s9TGyJktClvNLvvC1OHQwwXmS81Pr/qFyTiMzbi dustin@dlyons.dev"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO/RZ2j8AcRxzlkW0C4A/nABQbR/7ie5nrBXm/aZ6PpS dustin@dlyons.dev"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOk8iAnIaa1deoc7jw8YACPNVka1ZFJxhnU4G74TmS+p dustin@Dustins-MBP.localdomain"
      ];
    in
    {
      root.openssh.authorizedKeys.keys = dustinSshKeys;
      ${user} = {
        isNormalUser = true;
        description = "Dustin Lyons";
        extraGroups = [ "networkmanager" "wheel" "docker" ];
        shell = pkgs.zsh;
        openssh.authorizedKeys.keys = dustinSshKeys;
      };
    };

  environment.systemPackages = with pkgs; [
    vim
    git
    restic
    myEmacs
    wl-clipboard
    wayland-utils
    lm_sensors
    btop
    bun
    bubblewrap
    libreoffice-qt6-fresh # Office suite, opens Excel files
    agenix.packages.${pkgs.stdenv.hostPlatform.system}.default

    # Tiling KWin script with a three-column layout. Installed but off: turn it
    # on under System Settings > Window Management > KWin Scripts.
    kdePackages.krohnkite

    # Encrypted folders, unlocked from the system tray. Includes gocryptfs.
    # offsite-backup.nix leaves out ~/Vaults, where they are mounted.
    kdePackages.plasma-vault

    # BitTorrent client. The router sends felix's traffic through Mullvad by the
    # MAC address of eno1, so keep qBittorrent bound to eno1 (Options > Advanced).
    # Downloads, settings and history live in the Plasma Vault. The launcher
    # refuses to start while it is closed, when writes would go to the
    # unencrypted folder underneath.
    (symlinkJoin {
      name = "qbittorrent-vault";
      paths = [ qbittorrent ];
      postBuild = ''
        rm $out/bin/qbittorrent
        ln -s ${writeShellScript "qbittorrent-vault" ''
          vault="$HOME/Vaults/Vault"
          if ! ${util-linux}/bin/mountpoint -q "$vault"; then
            ${kdePackages.kdialog}/bin/kdialog --title qBittorrent \
              --sorry "Open the vault first, then start qBittorrent again."
            exit 1
          fi
          exec ${qbittorrent}/bin/qbittorrent --profile="$vault/.qbittorrent" "$@"
        ''} $out/bin/qbittorrent
      '';
    })
  ];

  # Passwordless reboot only; `nixos-rebuild` prompts for sudo password.
  security.sudo = {
    enable = true;
    extraRules = [
      {
        commands = [
          {
            command = "${pkgs.systemd}/bin/reboot";
            options = [ "NOPASSWD" ];
          }
        ];
        groups = [ "wheel" ];
      }
    ];
  };

  fonts.packages = import ../shared/fonts.nix { inherit pkgs; };

  nix = {
    nixPath = [
      "nixos-config=/home/${user}/.local/share/src/nix-homelab:/etc/nixos"
    ];
    settings = {
      allowed-users = [ "${user}" ];
      trusted-users = [ "@admin" "${user}" "root" ];
      substituters = [
        "https://nix-community.cachix.org"
        "https://cache.nixos.org"
      ];
      trusted-public-keys = [
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      ];
      experimental-features = [ "nix-command" "flakes" ];
    };
    package = pkgs.nix;
    extraOptions = ''
      experimental-features = nix-command flakes
    '';

    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };

    optimise = {
      automatic = true;
      dates = [ "03:45" ];
    };
  };

  virtualisation.docker.enable = true;

  system.stateVersion = "25.05";
}
