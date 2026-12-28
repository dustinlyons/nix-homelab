{ pkgs, lib, plasma }:

# Searchable list of the desktop shortcuts, built from the evaluated
# programs.plasma options, so it always matches the configuration. It does not
# include Plasma's own defaults that this repository leaves alone.
let
  groupNames = {
    kwin = "Windows";
    plasmashell = "Desktop";
    kmix = "Volume";
    ksmserver = "Session";
    mediacontrol = "Media";
    org_kde_powerdevil = "Power";
  };

  appNames = {
    "org.kde.dolphin" = "Dolphin";
    "org.kde.krunner" = "KRunner";
    "org.kde.spectacle" = "Spectacle";
    cider = "Cider";
    emacsclient = "Emacs";
  };

  actionNames = {
    _launch = "Open";
    New = "New window";
    new-window = "New window";
    PlayPause = "Play or pause";
    show-on-mouse-pos = "Show clipboard history";
  };

  hasKey = keys: lib.filter (key: key != "" && key != "none") (lib.toList keys);
  pad = width: text:
    text + lib.concatStrings (lib.replicate (lib.max 1 (width - lib.stringLength text)) " ");
  row = group: action: keys:
    lib.optional (hasKey keys != [ ])
      "${pad 12 group}${pad 60 action}${lib.concatStringsSep "  or  " (hasKey keys)}";

  commandRows = lib.concatLists (lib.mapAttrsToList
    (_: command: row "Commands" command.name (command.keys ++ [ command.key ]))
    plasma.hotkeys.commands);

  shortcutRows = lib.concatLists (lib.mapAttrsToList
    (group: actions:
      let
        app = lib.removeSuffix ".desktop" (lib.removePrefix "services/" group);
        isApp = lib.hasPrefix "services/" group;
        label = action: actionNames.${action} or (lib.replaceStrings [ "_" ] [ " " ] action);
      in
      lib.concatLists (lib.mapAttrsToList
        (action: row
          (if isApp then "Apps" else groupNames.${group} or group)
          (if isApp then "${appNames.${app} or app}: ${label action}" else label action))
        actions))
    # The commands above are repeated in this group.
    (removeAttrs plasma.shortcuts [ "services/plasma-manager-commands.desktop" ]));

  list = pkgs.writeText "shortcut-list.txt"
    (lib.concatStringsSep "\n" (commandRows ++ lib.sort (a: b: a < b) shortcutRows) + "\n");
in
pkgs.writeShellScriptBin "shortcut-list" ''
  if [ "''${1:-}" = --print ]; then
    exec cat ${list}
  fi
  ${pkgs.rofi}/bin/rofi -dmenu -i -no-custom -matching normal -p Shortcuts \
    -theme-str 'window { width: 1000px; } listview { lines: 16; spacing: 0px; } element-text { font: "MesloLGS NF 10"; }' \
    < ${list} > /dev/null || true
''
