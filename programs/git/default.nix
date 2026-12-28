{
  lib,
  pkgs,
  userConfig,
  ...
}: {
  programs.git = {
    enable = true;

    signing = {
      signByDefault = userConfig.gpgSignByDefault;
      key = userConfig.gpgSigningKey;
      format = "openpgp";
    };

    # Large File Storage
    lfs.enable = true;

    settings =
      {
        user = {
          name = userConfig.gitUserName;
          email = userConfig.gitUserEmail;
        };
        core.editor = "vim";
        diff.tool = "vimdiff";
        merge.tool = "vimdiff";
        merge.conflictstyle = "diff3";
      }
      # ssh remotes too: agent sandboxes and user units can't use ssh, gh is logged in
      // lib.optionalAttrs (userConfig.githubHttps or false) {
        url."https://github.com/".insteadOf = ["git@github.com:" "ssh://git@github.com/"];
        credential."https://github.com".helper = "!${lib.getExe pkgs.gh} auth git-credential";
      };
  };
}
