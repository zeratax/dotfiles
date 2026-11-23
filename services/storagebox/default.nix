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
# master password sealed once per machine by `keepassxc-seal-password`.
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
  # user-scoped systemd credential, bound to the TPM, the root-only host key
  # (/var/lib/systemd/credential.secret), uid, user name and machine-id.
  # --user refuses --with-key=tpm2 (scoping needs the host key), and the
  # unprivileged path (varlink to systemd-creds.socket) ignores --tpm2-pcrs.
  # Any process running as this user can decrypt it.
  cred = "${config.xdg.configHome}/credstore.encrypted/keepassxc-pws";
  # the host's systemd (TPM2 support, matches its credential service)
  sysbin = ''
    sysbin=/run/current-system/sw/bin
    [ -x "$sysbin/systemd-creds" ] || sysbin=/usr/bin
  '';

  # verifies the password against the database before sealing it, so a typo
  # can't end up as the login unlock
  seal-password = pkgs.writeShellApplication {
    name = "keepassxc-seal-password";
    runtimeInputs = with pkgs; [coreutils keepassxc];
    text = ''
      ${sysbin}
      db=${db}
      [ -s "$db" ] || db=${mirror}
      pw=$("$sysbin/systemd-ask-password" -n --timeout=0 "KeePassXC master password:")
      if ! printf '%s\n' "$pw" | keepassxc-cli db-info -q -k ${keyFile} "$db" >/dev/null; then
        echo "That doesn't unlock $db, nothing sealed." >&2
        exit 1
      fi
      umask 077
      mkdir -p "$(dirname ${cred})"
      printf '%s' "$pw" | "$sysbin/systemd-creds" encrypt --user --with-key=host+tpm2 \
        --name=keepassxc-pws - ${cred}.new
      mv -f ${cred}.new ${cred}
      echo "Sealed. KeePassXC unlocks pws at the next login."
    '';
  };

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
      # anything short of a decrypted password (none sealed, TPM cleared,
      # host key or machine-id changed) opens it locked, as without this.
      # An empty --pw-stdin line would get "retry with empty password?".
      + lib.optionalString autoUnlock ''
        ${sysbin}
        if [ -s ${cred} ] && [ -s ${keyFile} ] &&
          pw=$(timeout 30 "$sysbin/systemd-creds" decrypt --user --no-ask-password ${cred} -) &&
          [ -n "$pw" ]; then
          exec keepassxc --pw-stdin --keyfile ${keyFile} "$path" < <(printf '%s\n' "$pw")
        fi
        echo "keepassxc-start: no sealed password usable, opening $path locked" >&2
      ''
      + ''
        exec keepassxc "$path"
      '';
  };
in {
  home.packages = [pkgs.sshfs] ++ lib.optional autoUnlock seal-password;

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
