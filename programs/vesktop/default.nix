{
  config,
  lib,
  pkgs,
  ...
}: let
  waitForKeepassxc = import ../../services/storagebox/wait-for-keepassxc.nix {inherit pkgs;};
in {
  programs.vesktop.enable = true;

  # Chromium opens cameras via V4L2 by default, and on IPU6 laptops (surface)
  # the V4L2 nodes only carry raw Bayer, so no camera shows up. Use the
  # PipeWire camera portal instead. Chromium honours only the last
  # --enable-features, so repeat the one the upstream wrapper already sets.
  # (A plain wrapper can't go in programs.vesktop.package: the HM module calls
  # .override on it, so install it next to it with higher priority.)
  home.packages = [
    (lib.hiPrio (pkgs.symlinkJoin {
      name = "vesktop-pipewire-camera";
      paths = [pkgs.vesktop];
      nativeBuildInputs = [pkgs.makeWrapper];
      postBuild = ''
        wrapProgram $out/bin/vesktop \
          --run "${waitForKeepassxc}/bin/wait-for-keepassxc Vesktop || exit 1" \
          --add-flags "--enable-features=WaylandWindowDecorations,WebRtcPipeWireCamera"
      '';
    }))
  ];

  # Vesktop's "Start with system" writes the unwrapped electron's store path
  # into this file, which stops working after the next update (and makes
  # Plasma's session restore skip Vesktop). Leave that setting alone, it
  # would try to rewrite this.
  xdg.configFile."autostart/vesktop.desktop" = {
    force = true;
    text = ''
      [Desktop Entry]
      Type=Application
      Name=Vesktop
      Exec=vesktop
      Icon=vesktop
      StartupNotify=false
      Terminal=false
    '';
  };

  programs.noctalia.settings.theme.templates.community_ids = lib.mkIf config.programs.noctalia.enable ["discord"];
}
