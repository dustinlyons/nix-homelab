{ lib, claudeConfig, settingsSource ? "${claudeConfig}/settings.json", ... }:

# Home Manager file entries linking declarative ~/.claude configuration from
# the private dustinlyons/claude-config repository while leaving ~/.claude's
# runtime state (projects/, history.jsonl, .credentials.json, plugins/,
# skills/synced/, external skill symlinks) writable and untouched.
#
# Claude Code writes to settings.json (/effort, /config, /model, saved
# permission answers, plugin toggles), so a host can pass settingsSource as an
# out-of-store symlink to a local claude-config checkout. The default is the
# read-only copy from the flake input.
let
  skillEntries = builtins.readDir "${claudeConfig}/skills";
  skillDirs = lib.filterAttrs (_name: type: type == "directory") skillEntries;
  skillFiles = lib.mapAttrs' (name: _type: {
    name = ".claude/skills/${name}";
    value = {
      source = "${claudeConfig}/skills/${name}";
      recursive = true;
    };
  }) skillDirs;
in
{
  ".claude/CLAUDE.md" = {
    source = "${claudeConfig}/CLAUDE.md";
  };
  ".claude/settings.json" = {
    source = settingsSource;
  };
  ".claude/commands" = {
    source = "${claudeConfig}/commands";
    recursive = true;
  };
  ".claude/hooks" = {
    source = "${claudeConfig}/hooks";
    recursive = true;
  };
} // skillFiles
