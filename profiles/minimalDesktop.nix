{
  pkgs,
  llm-agents,
  ...
}: let
  waitForKeepassxc = import ../services/storagebox/wait-for-keepassxc.nix {inherit pkgs;};
in {
  imports = [
    ./minimal.nix
    ../programs/claude-desktop
    ../programs/ghostty
    ../programs/mpv
    ../programs/zed
    ../services/dotfiles-update
  ];
  nixpkgs.overlays = [
    (final: prev: {keepassxc = import ../patches/keepassxc.nix prev.keepassxc;})
  ];
  home = {
    packages = with pkgs; [
      keepassxc
      obsidian
      llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.opencode2-desktop
      # Electron only auto-detects kwallet when XDG_CURRENT_DESKTOP=KDE; under niri it falls back and errors.
      # Started before KeePassXC is unlocked, it gets no key and can't open its database.
      (symlinkJoin {
        name = "signal-desktop";
        paths = [signal-desktop];
        nativeBuildInputs = [makeWrapper];
        postBuild = ''
          wrapProgram $out/bin/signal-desktop \
            --run "${waitForKeepassxc}/bin/wait-for-keepassxc Signal || exit 1" \
            --add-flags "--password-store=kwallet6"
        '';
      })

      wl-clipboard

      # media
      spotify
      transmission_4-qt
      syncplay
    ];
  };
}
