# Hetzner storage box: sshfs mount of the keepass share at ~/mnt/keepass.
#
# One-time setup per machine (prompts for the subaccount password):
#   ssh-copy-id -p 23 -s u628131-sub1@u628131.your-storagebox.de
#
# The subaccount is chrooted to its basedir (/keepass on the box), which its
# SFTP session exposes as "/home" ("/" itself is not readable). KeePassXC
# opens ~/mnt/keepass/pws.kdbx directly; the keyfile stays local-only in
# ~/Keys (second factor — never on the box).
#
# With hostConfig.keepassAutoUnlock, keepassxc-start also unlocks it with the
# master password that nixos-config's keepassxc-unlock service (root) hands
# out once per login; `sudo keepassxc-seal` stores it there.
{
  config,
  lib,
  pkgs,
  hostConfig ? {},
  ...
}: let
  remote = "u628131-sub1@u628131.your-storagebox.de";
  mountDir = "${config.home.homeDirectory}/mnt/keepass";
  db = "${mountDir}/pws.kdbx";
  # read-only copy for logins without the mount: KeePassXC must always have
  # a database open, or Secret Service clients (Zed, KWallet) find no
  # collection and KeePassXC answers with its "create database" wizard
  mirror = "${config.home.homeDirectory}/.local/share/keepassxc-mirror/pws.kdbx";

  autoUnlock = hostConfig.keepassAutoUnlock or false;
  keyFile = "${config.home.homeDirectory}/Keys/keykeepxc.key";
  unlockSocket = "/run/keepassxc-unlock.sock";
  keepassxc = lib.getExe pkgs.keepassxc;
  # keepassxc-unlock only sends the password to the KeePassXC binary its own
  # system config pins (nixos-config: modules/keepassxc-unlock)
  systemKeepassxc = "/run/current-system/sw/bin/keepassxc";

  # keepassxc-start's last step with keepassxc-unlock (nixos-config, root):
  # reads its one status line and on "ok" execs KeePassXC with the
  # connection as stdin. Root sends the password only once this process is
  # KeePassXC and non-dumpable, so the password never passes through here.
  # Anything else opens the database locked.
  exec-keepassxc = pkgs.writers.writePython3 "exec-keepassxc" {flakeIgnore = ["E501"];} ''
    import os
    import socket
    import sys

    keepassxc, keyfile, path, sock = sys.argv[1:]
    status = b""
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(60)
        conn.connect(sock)
        while not status.endswith(b"\n") and len(status) < 512:
            byte = conn.recv(1)
            if not byte:
                break
            status += byte
        if status == b"ok\n":
            conn.setblocking(True)  # KeePassXC reads stdin with plain read()
            os.dup2(conn.fileno(), 0)
            os.execv(keepassxc, [keepassxc, "--pw-stdin", "--keyfile", keyfile, path])
    except OSError as e:
        status = str(e).encode()
    said = status.decode(errors="replace").strip() or "nothing"
    print(f"keepassxc-start: keepassxc-unlock said {said}, opening {path} locked", file=sys.stderr)
    os.execv(keepassxc, [keepassxc, path])
  '';

  mirror-update = pkgs.writeShellApplication {
    name = "keepass-mirror-update";
    runtimeInputs = with pkgs; [coreutils util-linux];
    text = ''
      mountpoint -q ${mountDir} && [ -s ${db} ] || exit 0
      mkdir -p "$(dirname ${mirror})"
      tmp=$(mktemp "${mirror}.XXXXXX")
      trap 'rm -f "$tmp"' EXIT
      cp ${db} "$tmp"
      # only a KeePass 2 file (magic 03 d9 a2 9a) replaces the mirror
      [ "$(head -c4 "$tmp" | od -An -tx1 | tr -d ' ')" = 03d9a29a ] || exit 1
      chmod 0444 "$tmp"
      mv -f "$tmp" ${mirror}
    '';
  };

  # waits up to 30 s for the mount (DNS is often late at login), then opens
  # the real database, else the mirror (read-only, so nothing diverges)
  keepassxc-start = pkgs.writeShellApplication {
    name = "keepassxc-start";
    runtimeInputs = with pkgs; [coreutils util-linux gnused];
    text =
      ''
        path=${mirror}
        for _ in $(seq 30); do
          if mountpoint -q ${mountDir} && [ -s ${db} ]; then path=${db}; break; fi
          sleep 1
        done
        # KeePassXC reopens every previously open database that still exists;
        # make that exactly this one, so the mirror never opens next to it
        ini=''${XDG_CACHE_HOME:-$HOME/.cache}/keepassxc/keepassxc.ini
        if [ -f "$ini" ]; then
          sed -i -e "s|^LastOpenedDatabases=.*|LastOpenedDatabases=$path|" \
            -e "s|^LastActiveDatabase=.*|LastActiveDatabase=$path|" "$ini"
        fi
      ''
      # last, so the login window is used by the real start (see exec-keepassxc)
      + lib.optionalString autoUnlock ''
        if [ -S ${unlockSocket} ] && [ -x ${systemKeepassxc} ] && [ -s ${keyFile} ]; then
          exec ${exec-keepassxc} ${systemKeepassxc} ${keyFile} "$path" ${unlockSocket}
        fi
        echo "keepassxc-start: no ${unlockSocket}, ${systemKeepassxc} or keyfile, opening $path locked" >&2
      ''
      + ''
        exec ${keepassxc} "$path"
      '';
  };
in {
  home.packages = [pkgs.sshfs];

  # replaces the autostart file KeePassXC writes for "Launch at system
  # startup" (leave that setting alone, it would try to rewrite this)
  xdg.configFile."autostart/org.keepassxc.KeePassXC.desktop" = {
    force = true;
    text = ''
      [Desktop Entry]
      Name=KeePassXC
      Exec=${keepassxc-start}/bin/keepassxc-start
      Icon=keepassxc
      Type=Application
      StartupNotify=false
      Terminal=false
      X-GNOME-Autostart-enabled=true
      X-KDE-autostart-after=panel
    '';
  };

  systemd.user.services.keepass-mirror = {
    Unit.Description = "Refresh the read-only local KeePass mirror";
    Service = {
      Type = "oneshot";
      ExecStart = "${mirror-update}/bin/keepass-mirror-update";
    };
  };
  systemd.user.timers.keepass-mirror = {
    Unit.Description = "Refresh the read-only local KeePass mirror";
    Timer = {
      OnStartupSec = "1min";
      OnUnitActiveSec = "10min";
    };
    Install.WantedBy = ["timers.target"];
  };
  # local saves go through the FUSE mount, so inotify sees them
  systemd.user.paths.keepass-mirror = {
    Unit.Description = "Refresh the KeePass mirror when the database is saved";
    Path.PathChanged = db;
    Install.WantedBy = ["paths.target"];
  };

  systemd.user.services.storagebox-keepass = {
    Unit = {
      Description = "sshfs mount of the Hetzner storage box (keepass sync)";
      # retries without end (see Restart*), so no start limit
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "exec";
      # sshfs needs the host's setuid fusermount3: /run/wrappers/bin on
      # NixOS (surface), /usr/bin on CachyOS (kaine, fuse3 package).
      Environment = "PATH=/run/wrappers/bin:/run/current-system/sw/bin:/usr/bin:/bin";
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${mountDir}";
      ExecStart = "${pkgs.sshfs}/bin/sshfs -f -p 23 -o reconnect,ServerAliveInterval=15,ServerAliveCountMax=3,idmap=user,StrictHostKeyChecking=accept-new ${remote}:/home ${mountDir}";
      ExecStop = "/bin/sh -c 'fusermount3 -u ${mountDir} 2>/dev/null || fusermount -u ${mountDir}'";
      # no network-online.target in the user manager; just retry until the
      # network is up. At login DNS usually works a few seconds after the
      # first attempt, and keepassxc-start waits for this mount, so retry
      # fast first, then back off to 30 s for longer outages.
      Restart = "on-failure";
      RestartSec = 1;
      RestartSteps = 5;
      RestartMaxDelaySec = 30;
    };
    Install.WantedBy = ["default.target"];
  };
}
