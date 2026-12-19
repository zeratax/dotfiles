{
  programs.nushell = {
    enable = true;
    # Home Manager's own loader runs hm-session-vars.sh through a shell, so
    # values with shell syntax ($XDG_RUNTIME_DIR, nix.sh, ...) work too
    loadSessionVariables = true;
  };
}
