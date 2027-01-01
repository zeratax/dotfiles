# Suspend the machine when nobody uses it; Wake-on-LAN brings it back.
#
# kaine logs into Plasma at boot, so "nobody logged in" never happens, and
# KDE doesn't report idle to logind. Instead:
# - idle-suspend-watch runs swayidle, which asks KWin (ext-idle-notify) for
#   input idle and keeps a flag file while there was no input for idleMinutes.
#   Apps that inhibit idle over Wayland (mpv playing) keep that from happening.
# - every 5 minutes idle-suspend checks that flag, KDE's and logind's sleep
#   inhibitors, GPU load, GPU processes of the Roam user `pi`, and the CPU used
#   by `pi` and by nix builds. After 3 quiet checks in a row it suspends.
#
# Keep it awake: touch ~/.config/idle-suspend/disable (rm to re-arm).
# See what a check sees: idle-suspend status. Log: journalctl --user -u idle-suspend
{pkgs, ...}: let
  idleMinutes = 30;

  # Settings live in the command, so `idle-suspend status` sees what the timer sees.
  idleSuspend = pkgs.writeShellScriptBin "idle-suspend" ''
    export IDLE_MINUTES=${toString idleMinutes} IDLE_CHECKS=3 GPU_PERCENT=40
    # pi: Pi Roam's user (uid 1100) and its podman subuids.
    export CPU_UNITS="user-1100.slice nix-daemon.service" GPU_UIDS="1100 165536-231071"
    exec ${pkgs.python3}/bin/python3 ${./idle-suspend.py} "$@"
  '';

  flag = "%t/idle-suspend/desktop-idle";
  coreutils = "${pkgs.coreutils}/bin";
in {
  home.packages = [idleSuspend];

  systemd.user.services.idle-suspend-watch = {
    Unit = {
      Description = "Flag the desktop idle after ${toString idleMinutes} min without input";
      PartOf = ["graphical-session.target"];
      After = ["graphical-session.target"];
    };
    Service = {
      ExecStartPre = "${coreutils}/rm -f ${flag}";
      ExecStart = builtins.concatStringsSep " " [
        "${pkgs.swayidle}/bin/swayidle"
        "timeout ${toString (idleMinutes * 60)}"
        "'${coreutils}/mkdir -p %t/idle-suspend && ${coreutils}/touch ${flag}'"
        "resume '${coreutils}/rm -f ${flag}'"
      ];
      ExecStopPost = "${coreutils}/rm -f ${flag}";
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  systemd.user.services.idle-suspend = {
    Unit.Description = "Suspend when nobody uses this machine";
    Service = {
      Type = "oneshot";
      ExecStart = "${idleSuspend}/bin/idle-suspend";
    };
  };

  systemd.user.timers.idle-suspend = {
    Unit.Description = "Check every 5 minutes whether to suspend";
    Timer = {
      OnBootSec = "10m";
      OnUnitActiveSec = "5m";
    };
    Install.WantedBy = ["timers.target"];
  };
}
