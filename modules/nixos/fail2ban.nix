_:

{
  # Ban addresses that repeatedly fail SSH logins (built-in sshd jail).
  # The nginx jails went away with n8n on 2026-12-22 (ATL-428): nginx on
  # garfield now serves only the LAN AppImage host.
  services.fail2ban = {
    enable = true;
    bantime = "1h";
    bantime-increment = {
      enable = true;
      maxtime = "168h"; # Cap repeat offender bans at 1 week
    };
    jails.sshd.settings = {
      enabled = true;
      maxretry = 5;
      findtime = 300;
      ignoreip = "127.0.0.0/8 ::1 10.0.10.0/24 192.168.0.0/24";
    };
  };
}
