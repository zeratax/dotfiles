# Keep the Obsidian vault open and syncing, and say so when it isn't.
#
# Obsidian Sync only runs while the vault is open in the app. The app can
# autostart into the vault picker with no vault loaded and stay that way
# unnoticed, while scripts and agents keep writing into a copy that no longer
# syncs. Every 15 minutes this asks the running app for the vault (a CLI call
# opens it, which starts Sync), then checks that Sync reports `synced` and
# that the home-check log another machine writes daily has arrived. If not,
# it pushes a notification through Home Assistant.
#
# The Home Assistant token is read from ~/.config/ha-notify/token (not in the
# repo); without it the alert falls back to a desktop notification.
{
  config,
  pkgs,
  ...
}: let
  vault = "${config.home.homeDirectory}/Documents/Obsidian/atlas";
  tokenFile = "${config.xdg.configHome}/ha-notify/token";
  stateDir = "${config.xdg.stateHome}/obsidian-vault-watch";
  obsidian = "${config.home.profileDirectory}/bin/obsidian";

  watch = pkgs.writeShellApplication {
    name = "obsidian-vault-watch";
    runtimeInputs = with pkgs; [coreutils curl gnugrep jq libnotify systemd];
    text = ''
      unset CDPATH
      app='app-obsidian@autostart.service'
      state=${stateDir}/alert
      mkdir -p ${stateDir}

      # Without a desktop session there's no Obsidian to keep open.
      systemctl --user -q is-active graphical-session.target || exit 0

      # stdin from /dev/null: the CLI reads it and would swallow a caller's.
      # timeout: it waits forever if the app hangs.
      cli() { (cd ${vault} && timeout 60 ${obsidian} "$@" </dev/null 2>/dev/null); }

      obsidian_running() {
        for cmd in /proc/[0-9]*/cmdline; do
          tr '\0' ' ' <"$cmd" 2>/dev/null | grep -q -- '-obsidian-[^ ]*/.*app\.asar' && return 0
        done
        return 1
      }

      check() {
        # A CLI call with no app running would start one inside this unit,
        # which systemd kills when the unit finishes. Start the autostart unit.
        if ! systemctl --user -q is-active "$app" && ! obsidian_running; then
          systemctl --user start "$app" || { echo "Obsidian isn't running and $app didn't start"; return; }
          sleep 20
        fi

        if ! cli vault | grep -qx "path"$'\t'"${vault}"; then
          echo "the Obsidian CLI couldn't open the vault"
          return
        fi

        # Right after the vault opens, Sync catches up for a while.
        status=
        for _ in {1..10}; do
          status=$(cli sync:status | sed -n 's/^status: //p')
          [ "$status" = synced ] && break
          sleep 30
        done
        if [ "$status" != synced ]; then
          echo "Obsidian Sync status is '$status' after 5 minutes"
          return
        fi

        # The home-check log is written on the HA box several times a day;
        # neither today's nor yesterday's being here means nothing arrives.
        logs=${vault}/projects/home-check/logs
        today=$(TZ=Europe/Berlin date +%F)
        yesterday=$(TZ=Europe/Berlin date -d yesterday +%F)
        if [ ! -e "$logs/$today.md" ] && [ ! -e "$logs/$yesterday.md" ]; then
          newest=$(find "$logs" -maxdepth 1 -name '20*.md' -printf '%f\n' | sort | tail -n1)
          echo "Sync says synced, but the newest home-check log is ''${newest%.md}"
        fi
      }

      push() {
        local title=$1 message=$2
        if [ -r ${tokenFile} ] &&
          jq -n --arg t "$title" --arg m "$message" '{title: $t, message: $m}' |
          curl -fsS -m 20 -o /dev/null \
            -H "Authorization: Bearer $(cat ${tokenFile})" -H 'Content-Type: application/json' \
            --data @- http://192.168.178.181:8123/api/services/notify/mobile_app_jona_s_iphone; then
          return 0
        fi
        echo "Home Assistant push failed, using a desktop notification" >&2
        notify-send -a obsidian-vault-watch -u critical "$title" "$message" || true
        return 1
      }

      problem=$(check)

      if [ -z "$problem" ]; then
        echo "vault open, synced, home-check log present"
        if [ -e "$state" ]; then
          rm -f "$state"
          push "kaine vault syncing again" "Obsidian Sync on kaine is back to synced."
        fi
        exit 0
      fi

      echo "problem: $problem" >&2
      # Alert when the problem is new or changed, then every 6 hours.
      if [ -e "$state" ] && [ "$(cat "$state")" = "$problem" ] &&
        [ "$(find "$state" -mmin -360)" ]; then
        exit 1
      fi
      echo "$problem" >|"$state"
      push "kaine vault not syncing" "$problem. Agents on kaine are writing into a stale copy. journalctl --user -u obsidian-vault-watch"
      exit 1
    '';
  };
in {
  systemd.user.services.obsidian-vault-watch = {
    Unit.Description = "Keep the Obsidian vault open and syncing";
    Service = {
      Type = "oneshot";
      ExecStart = "${watch}/bin/obsidian-vault-watch";
    };
  };

  systemd.user.timers.obsidian-vault-watch = {
    Unit.Description = "Check the Obsidian vault is open and syncing";
    Timer = {
      OnBootSec = "5m";
      OnUnitActiveSec = "15m";
    };
    Install.WantedBy = ["timers.target"];
  };
}
