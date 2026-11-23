# `wait-for-keepassxc NAME`: returns once the Secret Service's default
# collection is unlocked, for apps whose keys go through kwalletd6 to
# KeePassXC (Electron safeStorage with --password-store=kwallet6).
#
# kwalletd6 answers isEnabled=false while no Secret Service is on the bus,
# and blocks on KeePassXC's unlock and access prompts, while Electron gives
# up on kwalletd6 after 25 s. Either way the app silently runs without its
# key: Signal can't open its database, Claude desktop loses its tokens.
#
# Only waits where kwalletd6 fronts an external Secret Service
# (kwalletrc [KSecretD] Enabled=false); elsewhere it returns at once. Gives
# up after an hour (exit 1), so the app isn't started without its key.
{pkgs}:
pkgs.writeShellApplication {
  name = "wait-for-keepassxc";
  runtimeInputs = with pkgs; [coreutils gawk glib libnotify];
  text = ''
    name=''${1:-The app}
    kwalletrc=''${XDG_CONFIG_HOME:-$HOME/.config}/kwalletrc
    ksecretd=$(awk -F= '/^\[/ { s = ($0 == "[KSecretD]") } s && $1 == "Enabled" { print $2 }' \
      "$kwalletrc" 2>/dev/null || true)
    [ "$ksecretd" = false ] || exit 0

    unlocked() {
      [ "$(gdbus call --session --timeout 5 --dest org.freedesktop.secrets \
        --object-path /org/freedesktop/secrets/aliases/default \
        --method org.freedesktop.DBus.Properties.Get \
        org.freedesktop.Secret.Collection Locked 2>/dev/null)" = "(<false>,)" ]
    }

    id=
    for i in $(seq 3600); do
      if unlocked; then
        if [ -n "$id" ]; then
          gdbus call --session --timeout 5 --dest org.freedesktop.Notifications \
            --object-path /org/freedesktop/Notifications \
            --method org.freedesktop.Notifications.CloseNotification "uint32 $id" \
            >/dev/null 2>&1 || true
        fi
        exit 0
      fi
      # only when it takes a while; an unlock at login is usually done by then
      if [ "$i" = 5 ]; then
        id=$(notify-send --print-id --app-name="$name" --icon=keepassxc --transient \
          "$name waits for KeePassXC" "It starts once the database is unlocked." \
          2>/dev/null || true)
      fi
      sleep 1
    done
    notify-send --app-name="$name" --icon=keepassxc \
      "$name not started" "KeePassXC stayed locked for an hour." 2>/dev/null || true
    exit 1
  '';
}
