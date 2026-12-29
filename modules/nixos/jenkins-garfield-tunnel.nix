{ config, lib, pkgs, ... }:

# Persistent outbound SSH reverse tunnel from felix to garfield's loopback
# interface for saved Jenkins test report links (ATL-520).
#
# Garfield's nginx terminates TLS for jenkins.dlyons.dev:8443, while the active
# Jenkins controller runs on felix (127.0.0.1:8080). Because the router blocks
# new connections initiated from Garfield's VLAN to Felix's VLAN, felix opens
# the connection outbound to garfield and binds only 127.0.0.1:<remotePort> on
# garfield (GatewayPorts no). Tunneling directly to felix's 127.0.0.1:8080 also
# avoids overwriting X-Forwarded-Proto / X-Forwarded-Port on felix's :8081 proxy.
#
# Stays cleanly dormant (ConditionPathExists) until Dustin creates the dedicated
# SSH key at `identityFile` and installs the restricted public key on garfield.
let
  cfg = config.services.jenkinsGarfieldTunnel;
  tunnelUser = "jenkins-tunnel";
  tunnelGroup = "jenkins-tunnel";

  knownHostNames = lib.concatStringsSep "," (lib.unique ([ cfg.remoteHost ] ++ cfg.remoteHostAliases));
  knownHostsFile = pkgs.writeText "jenkins-garfield-tunnel-known-hosts" ''
    ${knownHostNames} ${cfg.remoteHostPublicKey}
  '';

  sshArgs = [
    "-F" "/dev/null"
    "-N"
    "-T"
    "-4"
    "-i" cfg.identityFile
    "-o" "IdentitiesOnly=yes"
    "-o" "BatchMode=yes"
    "-o" "StrictHostKeyChecking=yes"
    "-o" "UserKnownHostsFile=/dev/null"
    "-o" "GlobalKnownHostsFile=${knownHostsFile}"
    "-o" "ExitOnForwardFailure=yes"
    "-o" "ServerAliveInterval=${toString cfg.serverAliveInterval}"
    "-o" "ServerAliveCountMax=${toString cfg.serverAliveCountMax}"
    "-o" "ConnectTimeout=10"
    "-o" "ForwardAgent=no"
    "-o" "ForwardX11=no"
    "-o" "RequestTTY=no"
    "-R" "${cfg.remoteBindAddress}:${toString cfg.remotePort}:${cfg.localHost}:${toString cfg.localPort}"
    "-p" (toString cfg.sshPort)
    "${cfg.remoteUser}@${cfg.remoteHost}"
  ];
in
{
  options.services.jenkinsGarfieldTunnel = {
    enable = lib.mkEnableOption "outbound SSH reverse tunnel from felix Jenkins to garfield loopback";

    localHost = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Local Jenkins controller address on this host to expose through the tunnel.";
    };

    localPort = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Local Jenkins controller HTTP port on this host.";
    };

    remoteHost = lib.mkOption {
      type = lib.types.str;
      default = "garfield";
      description = "SSH target hostname or address for garfield.";
    };

    remoteHostAliases = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "10.0.10.134" ];
      description = "Additional hostnames or IP addresses written alongside remoteHost in the pinned known_hosts file.";
    };

    remoteHostPublicKey = lib.mkOption {
      type = lib.types.str;
      default = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJsWsJX0vAXLYYGhNT6adRRz4iHJahpvMPE+5BLse3Bz";
      description = "Pinned SSH host public key for garfield (matches offsite-backup.nix).";
    };

    sshPort = lib.mkOption {
      type = lib.types.port;
      default = 22;
      description = "SSH port on garfield.";
    };

    remoteUser = lib.mkOption {
      type = lib.types.str;
      default = "dustin";
      description = ''
        SSH account on garfield holding the restricted authorized_keys entry.
        Switch to a dedicated system user (for example `jenkins-tunnel`) once
        garfield's memory replacement lifts the rebuild hold.
      '';
    };

    remoteBindAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Loopback bind address on garfield for the reverse-forwarded port.";
    };

    remotePort = lib.mkOption {
      type = lib.types.port;
      default = 18081;
      description = "Loopback TCP port opened on garfield and proxied by garfield's nginx.";
    };

    identityFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/jenkins-tunnel/id_ed25519";
      description = ''
        Path to the dedicated private SSH key on felix (root:jenkins-tunnel 0640
        or jenkins-tunnel:jenkins-tunnel 0400). The service stays dormant until
        this file exists.
      '';
    };

    serverAliveInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15;
      description = "Seconds between SSH keepalive probes so dead tunnels exit and reconnect quickly.";
    };

    serverAliveCountMax = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Missed SSH keepalive probes before the tunnel exits and systemd restarts it.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${tunnelGroup} = { };
    users.users.${tunnelUser} = {
      isSystemUser = true;
      description = "Reverse SSH tunnel for Jenkins saved report links";
      group = tunnelGroup;
    };

    systemd.tmpfiles.rules = [
      "d /etc/jenkins-tunnel 0750 root ${tunnelGroup} -"
    ];

    systemd.services.jenkins-garfield-tunnel = {
      description = "Reverse SSH tunnel exposing felix Jenkins on garfield loopback";
      after = [ "network-online.target" ] ++ lib.optional config.services.jenkins.enable "jenkins.service";
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      unitConfig = {
        ConditionPathExists = cfg.identityFile;
        # Keep retrying across garfield reboots and fsck runs without hitting a start limit.
        StartLimitIntervalSec = 0;
      };

      serviceConfig = {
        Type = "simple";
        User = tunnelUser;
        Group = tunnelGroup;
        ExecStart = "${pkgs.openssh}/bin/ssh ${lib.escapeShellArgs sshArgs}";
        Restart = "always";
        RestartSec = "10s";

        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
      };
    };
  };
}
