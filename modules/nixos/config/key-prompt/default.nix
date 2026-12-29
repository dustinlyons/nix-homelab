{ pkgs }:

# Shows which command wants the YubiKey PIN or a touch (see key_prompt.py).
pkgs.runCommand "key-prompt" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
  mkdir -p $out/bin $out/share/key-prompt
  cp ${./key_prompt.py} $out/share/key-prompt/key_prompt.py

  makeWrapper ${pkgs.python3}/bin/python3 $out/bin/key-prompt-askpass \
    --add-flags "-I $out/share/key-prompt/key_prompt.py askpass" \
    --set KEY_PROMPT_KSSHASKPASS ${pkgs.kdePackages.ksshaskpass}/bin/ksshaskpass

  makeWrapper ${pkgs.python3}/bin/python3 $out/bin/key-prompt-watch \
    --add-flags "-I $out/share/key-prompt/key_prompt.py watch" \
    --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.libnotify pkgs.glib ]}
''
