{ pkgs }:

# launch-or-focus <window class> <desktop file name>
#
# Focuses the application's most recently used window, or starts it when it has
# none. When the application already has focus, each press moves on to its next
# window.
pkgs.writeShellScriptBin "launch-or-focus" ''
  if [ $# -ne 2 ]; then
    echo "usage: launch-or-focus <window class> <desktop file name>" >&2
    exit 2
  fi

  # Runs inside KWin. stackingOrder lists windows from bottom to top.
  result=$(${pkgs.kdotool}/bin/kdotool kwinscript --inline "
    const wanted = '$1'.toLowerCase();
    const matches = workspace.stackingOrder.filter((w) =>
      w.normalWindow && String(w.resourceClass).toLowerCase() === wanted);
    if (matches.length === 0) {
      output_result('none');
    } else {
      const focused = matches.includes(workspace.activeWindow);
      workspace.activeWindow = focused ? matches[0] : matches[matches.length - 1];
      output_result('focused');
    }
  ") || exit 1

  # Launch only on a definite "none", so a KWin error never opens a duplicate.
  case "$result" in
    focused) ;;
    none) exec ${pkgs.kdePackages.kde-cli-tools}/bin/kstart --application "$2" ;;
    *) echo "launch-or-focus: unexpected reply from KWin: $result" >&2; exit 1 ;;
  esac
''
