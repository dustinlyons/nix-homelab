self: super: with super; {
  t3code-appimage = appimageTools.wrapType2 rec {
    pname = "t3code";
    version = "0.1.18";

    src = fetchurl {
      url = "https://github.com/pingdotgg/t3code/releases/download/v${version}/T3-Code-x86_64.AppImage";
      hash = "sha256-djVZzTKDLRtku+Kf7s/ayzAKS8UbGieU4XfEWPHB9ow=";
    };

    nativeBuildInputs = [ makeWrapper ];

    extraInstallCommands =
      let
        contents = appimageTools.extract {
          inherit version src;
          pname = "T3-Code";
        };
      in
      ''
        wrapProgram $out/bin/${pname} \
          --add-flags "--ozone-platform=wayland --enable-features=UseOzonePlatform,WaylandWindowDecorations" \
          --add-flags "--no-sandbox --disable-gpu-sandbox"

        # The AppImage's .desktop runs AppRun directly; point it at our wrapper
        # (keeping %U for t3code:// links) and ship its icons for KDE.
        install -m 444 -D ${contents}/t3code.desktop $out/share/applications/${pname}.desktop
        substituteInPlace $out/share/applications/${pname}.desktop \
          --replace-fail 'Exec=AppRun' 'Exec=${pname}'

        mkdir -p $out/share/icons
        cp -r --no-preserve=mode ${contents}/usr/share/icons/hicolor $out/share/icons/
      '';

    meta = with lib; {
      description = "Open-source desktop app for coding agents (Claude Code, Codex, and more)";
      homepage = "https://t3.codes";
      license = licenses.mit;
      mainProgram = "t3code";
      platforms = platforms.linux;
    };
  };
}
