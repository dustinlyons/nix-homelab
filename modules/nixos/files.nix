{ user, ... }:

let
  home           = "/home/${user}";
  xdg_configHome = "${home}/.config";
  xdg_dataHome   = "${home}/.local/share";
  xdg_stateHome  = "${home}/.local/state"; in
{
  "${home}/.npmrc" = {
    text = ''
      prefix=/home/dustin/.npm-packages
    '';
  };

  "${xdg_dataHome}/applications/cheatsheet-viewer.desktop" = {
    text = ''
      [Desktop Entry]
      Name=Cheatsheet Viewer
      Comment=View programming cheatsheets
      Exec=cheatsheet-viewer
      Type=Application
      Icon=accessories-text-editor
      Categories=Utility;Documentation;
    '';
  };
}
