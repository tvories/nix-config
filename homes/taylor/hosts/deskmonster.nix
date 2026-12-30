{
  config,
  osConfig,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  # GPU temperature and VRAM for the ashell bar, which can't read NVIDIA
  # itself: the proprietary driver exposes no hwmon sensor. The driver's own
  # nvidia-smi, so it always matches the loaded kernel module.
  ashellGpu = pkgs.writeShellApplication {
    name = "ashell-gpu";
    runtimeInputs = [
      osConfig.hardware.nvidia.package.bin
      pkgs.gawk
    ];
    text = ''
      nvidia-smi --query-gpu=temperature.gpu,memory.used,memory.total,utilization.gpu \
        --format=csv,noheader,nounits -l 5 |
        awk -F', *' '{
          printf "{\"text\": \"󰢮 %.0f°C %.1f/%.0fG\", \"alt\": \"\", \"tooltip\": \"GPU %d%% busy\\nVRAM %d / %d MiB\"}\n",
            $1, $2/1024, $3/1024, $4, $2, $3
          fflush()
        }'
    '';
  };

  # The GPU voice stack (the containers wow-gpu-yield stops) for the ashell
  # bar icon and settings button: `listen` streams its state, `status` exits
  # 0 while any of it runs, `toggle` stops it all or starts it all.
  gpuVoice = pkgs.writeShellApplication {
    name = "gpu-voice";
    runtimeInputs = [ pkgs.docker ];
    text = ''
      # Stop order: the bridge first, so HAProxy's health check fails over
      # before kokoro goes. Start order is the reverse.
      containers=(wyoming-kokoro-bridge kokoro-gpu wyoming-whisper-gpu)

      running() {
        [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]
      }

      count() {
        local n=0 c
        for c in "''${containers[@]}"; do
          if running "$c"; then n=$((n + 1)); fi
        done
        echo "$n"
      }

      emit() {
        local n=0 tip="" c s alt
        for c in "''${containers[@]}"; do
          if running "$c"; then n=$((n + 1)); s=up; else s=down; fi
          tip+="$c: $s\\n"
        done
        if ((n == ''${#containers[@]})); then alt=on; elif ((n > 0)); then alt=partial; else alt=off; fi
        printf '{"text": "", "alt": "%s", "tooltip": "%s"}\n' "$alt" "''${tip%\\n}"
      }

      case "''${1:-}" in
        status) (($(count) > 0)) ;;
        toggle)
          if (($(count) > 0)); then
            docker stop "''${containers[@]}" >/dev/null
          else
            for ((i = ''${#containers[@]} - 1; i >= 0; i--)); do
              docker start "''${containers[i]}" >/dev/null
            done
          fi
          ;;
        listen)
          # Re-emit on every start/stop instead of polling. If docker goes
          # away the events stream ends; retry rather than exit, since ashell
          # doesn't restart a listen_cmd.
          while true; do
            emit
            args=()
            for c in "''${containers[@]}"; do args+=(--filter "container=$c"); done
            docker events "''${args[@]}" --filter event=start --filter event=die \
              --format '{{.Action}}' | while read -r _; do emit; done || true
            sleep 5
          done
          ;;
        *)
          echo "usage: gpu-voice listen|status|toggle" >&2
          exit 2
          ;;
      esac
    '';
  };

  # Night Light state for the ashell bar. The bar's toggle invokes KWin's own
  # "Toggle Night Color" shortcut, which inhibits or resumes the schedule.
  nightLight = pkgs.writeShellApplication {
    name = "ashell-nightlight";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      prop() {
        busctl --user get-property org.kde.KWin /org/kde/KWin/NightLight \
          org.kde.KWin.NightLight "$1" 2>/dev/null | cut -d' ' -f2-
      }
      while true; do
        if [[ "$(prop enabled)" != true ]]; then
          echo '{"text": "", "alt": "disabled", "tooltip": "Night Light is disabled in System Settings"}'
        elif [[ "$(prop inhibited)" == true ]]; then
          echo '{"text": "", "alt": "off", "tooltip": "Night Light paused (click to resume)"}'
        elif [[ "$(prop running)" == true ]]; then
          echo "{\"text\": \"\", \"alt\": \"night\", \"tooltip\": \"Night Light on: $(prop currentTemperature)K (click to pause)\"}"
        else
          echo '{"text": "", "alt": "day", "tooltip": "Night Light on, waiting for sunset (click to pause)"}'
        fi
        sleep 2
      done
    '';
  };

  # Whether this generation is behind GitHub: compares main's flake.lock with
  # the one this config was built from, and reports an open flake.lock update
  # PR (auto-merge normally lands it once CI passes; failing CI stalls it).
  flakeStatus = pkgs.writeShellApplication {
    name = "ashell-flake-status";
    runtimeInputs = with pkgs; [
      coreutils
      gh
    ];
    text = ''
      repo=tvories/nix-config
      deployed=${builtins.hashFile "sha256" ../../../flake.lock}
      while true; do
        if main=$(gh api -H "Accept: application/vnd.github.raw" \
              "repos/$repo/contents/flake.lock?ref=main" | sha256sum | cut -d' ' -f1) &&
           pr=$(gh pr list -R "$repo" --head update_flake_lock_action --state open \
              --json number,statusCheckRollup --jq '.[0] // empty | [.number,
                ([.statusCheckRollup[] | {s: (.status // "COMPLETED"), c: (.conclusion // .state // "")}]
                 | if any(.c | test("FAILURE|ERROR|TIMED_OUT|CANCELLED|ACTION_REQUIRED")) then "failing"
                   elif any(.s != "COMPLETED") then "pending" else "passing" end)] | @tsv'); then
          read -r num checks <<<"$pr" || true
          if [[ "''${checks:-}" == failing ]]; then
            alt=failing tip="flake.lock PR #$num is failing CI"
          elif [[ "$main" != "$deployed" ]]; then
            alt=behind tip="main has a newer flake.lock: pull and switch"
          elif [[ -n "''${num:-}" ]]; then
            alt=pending tip="flake.lock PR #$num is running CI"
          else
            alt=ok tip="Up to date with main"
          fi
        else
          alt=error tip="Couldn't reach GitHub"
        fi
        echo "{\"text\": \"\", \"alt\": \"$alt\", \"tooltip\": \"$tip\"}"
        sleep 900
      done
    '';
  };

  # Home Assistant reachability. /manifest.json needs no token, so this shows
  # whether HA is up without holding any credential.
  haStatus = pkgs.writeShellApplication {
    name = "ashell-ha-status";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      while true; do
        if code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 https://ha.t-vo.us/manifest.json) &&
           [[ "$code" == 200 ]]; then
          echo '{"text": "", "alt": "up", "tooltip": "Home Assistant is up (click to open)"}'
        else
          echo "{\"text\": \"\", \"alt\": \"down\", \"tooltip\": \"Home Assistant unreachable (HTTP ''${code:-none})\"}"
        fi
        sleep 60
      done
    '';
  };

  # Idle timer (see the idle-tracker service). swayidle calls `idle` after
  # 60s without input, so idle began 60s before; `active` on the next input.
  # The marker lives in the runtime dir, so a new session starts active.
  idleMark = pkgs.writeShellApplication {
    name = "idle-mark";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      f="$XDG_RUNTIME_DIR/idle-since"
      case "$1" in
        idle) echo $(($(date +%s) - 60)) >"$f" ;;
        active) rm -f "$f" ;;
      esac
    '';
  };

  # go-hass-agent script sensor: minutes since the last input (0 while in
  # use), and an "Idle" binary sensor after 5 minutes.
  idleSensor = pkgs.writeShellApplication {
    name = "idle-sensor";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      f="$XDG_RUNTIME_DIR/idle-since"
      minutes=0
      if [[ -r "$f" ]]; then
        minutes=$((($(date +%s) - $(cat "$f")) / 60))
      fi
      idle=false
      if ((minutes >= 5)); then idle=true; fi
      cat <<EOF
      {
        "schedule": "@every 30s",
        "sensors": [
          {
            "sensor_name": "Idle Time",
            "sensor_icon": "mdi:timer-sand",
            "sensor_state": $minutes,
            "sensor_units": "min",
            "sensor_device_class": "duration",
            "sensor_state_class": "measurement"
          },
          {
            "sensor_name": "Idle",
            "sensor_type": "binary",
            "sensor_icon": "mdi:sleep",
            "sensor_state": $idle
          }
        ]
      }
      EOF
    '';
  };
in
{
  imports = [
    ./_workstation.nix
    # Imported here rather than in sharedModules: only deskmonster runs Plasma.
    inputs.plasma-manager.homeModules.plasma-manager
  ];

  modules = {
    editor.vscode = {
      enable = true;
      # The shared settings, with deskmonster's differences on top. recursiveUpdate
      # rather than //, so a nested group like "window" is merged, not replaced.
      userSettings =
        lib.recursiveUpdate
          # Drop the work Vertex AI config so Claude uses the personal login here.
          (removeAttrs (lib.importJSON ../config/editor/vscode/settings.json) [
            "claudeCode.environmentVariables"
          ])
          {
            # No Copilot sign-in or "Open in Agents" buttons in the title bar.
            "chat.commandCenter.enabled" = false;
            "chat.titleBar.openInAgentsWindow.enabled" = false;
          };
      # keyd's Cmd+C/V (hosts/deskmonster) send Ctrl/Shift+Insert, which the
      # editor treats as copy and paste but the terminal hands to the shell.
      keybindings = [
        {
          key = "ctrl+insert";
          command = "workbench.action.terminal.copySelection";
          when = "terminalFocus && terminalTextSelected";
        }
        {
          key = "shift+insert";
          command = "workbench.action.terminal.paste";
          when = "terminalFocus";
        }
      ];
    };
    terminal.ghostty = {
      enable = true;
      fontSize = 12;
      # keyd's Cmd+C/V (hosts/deskmonster) send these.
      extraSettings = {
        keybind = [
          "ctrl+insert=copy_to_clipboard"
          "shift+insert=paste_from_clipboard"
          # Cmd+T: keyd sends Ctrl+T. Takes Ctrl+T from fish (transpose chars).
          "ctrl+t=new_tab"
          # Cmd+W, likewise. Takes Ctrl+W (delete word) from the shell too, and
          # closes without asking; Alt+Backspace still deletes a word.
          "ctrl+w=close_surface"
        ];
        # Show the tab bar even with one tab, as macOS Terminal can.
        window-show-tab-bar = "always";
        # Forced over the shared module's Rose Pine. Kanagawabones has no
        # light variant, so it stays dark in light mode too.
        theme = lib.mkForce "Kanagawabones";
      };
    };
    # The 1Password desktop app serves the SSH keys (Settings > Developer >
    # Use the SSH agent).
    security.ssh.settings."*".IdentityAgent = "~/.1password/agent.sock";
  };
  # The same agent for tools that read SSH_AUTH_SOCK rather than ssh_config
  # (git signing, ssh-add).
  # Without this file the agent offers only Personal-vault keys; with it, only
  # what is listed. The work key is named by item so its vault's name doesn't
  # matter here.
  xdg.configFile."1Password/ssh/agent.toml".text = ''
    [[ssh-keys]]
    vault = "k8s"

    [[ssh-keys]]
    item = "DaVita Bitbucket"
  '';
  home.sessionVariables.SSH_AUTH_SOCK = "$HOME/.1password/agent.sock";
  # Shells only see the line above; this gives it to the whole desktop session,
  # so apps launched from the menu (VS Code) get it too.
  systemd.user.sessionVariables.SSH_AUTH_SOCK = "$HOME/.1password/agent.sock";

  home.packages = with pkgs; [
    discord
    # KDE's calculator, so it matches Plasma (and the Darkly style).
    kdePackages.kcalc
    plex-desktop
    # Kubernetes IDE; stable nixpkgs' build is from 2024
    unstable.lens
    # wl-copy/wl-paste: Plasma runs Wayland, and CLIs (gh auth login, nvim's
    # "+ register) need one of these to reach the desktop clipboard.
    wl-clipboard
    # Top bar (configured below). Unstable: stable's 0.8.0 predates the
    # config format (Tempo, Notifications) this setup is written for.
    unstable.ashell
  ];

  # Nextcloud desktop sync (the Macs get it from a Homebrew cask). The
  # home-manager service starts it with the session, minimized to the tray;
  # its login is kept in KDE Wallet.
  services.nextcloud-client = {
    enable = true;
    startInBackground = true;
  };

  # Obsidian (a Homebrew cask on the Macs). The module merges its settings
  # into obsidian.json, keeping vaults opened in the app, and turns off the
  # in-app updater, which can't update a Nix store install.
  programs.obsidian.enable = true;

  # Video player. hwdec auto-safe decodes on the 3080 (NVDEC) where that's
  # known to work and falls back to the CPU otherwise.
  programs.mpv = {
    enable = true;
    config = {
      profile = "high-quality";
      hwdec = "auto-safe";
      save-position-on-quit = true;
    };
  };

  # ashell replaces Plasma's top menu bar. KWin offers layer-shell but not the
  # workspace (ext-workspace-v1) or toplevel (wlr-foreign-toplevel) protocols,
  # so Workspaces and WindowTitle would stay empty here and are left out.
  # Notifications makes ashell the notification server: with the Plasma
  # system tray gone, nothing else shows notify-send toasts (wow-gpu-yield).
  # ashell watches this file and applies changes live, except font changes.
  xdg.configFile."ashell/config.toml".text = ''
    position = "Top"
    outputs = "All"
    layer = "Bottom"

    [logging]
    level = "warn"

    [modules]
    left = [ "launcher", "MediaPlayer" ]
    center = [ "Tempo" ]
    right = [
      "SystemInfo",
      "gpu",
      [ "voice", "ha", "flake" ],
      [ "screenshot", "nightlight" ],
      [ "Tray", "Notifications", "Privacy", "Settings" ],
    ]

    # Weather from Open-Meteo; clicking the clock opens a calendar and forecast.
    # Scrolling cycles the timezones.
    [tempo]
    clock_format = "%a %d %b %-I:%M %p"
    weather_location = { City = "Denver" }
    weather_indicator = "IconAndTemperature"
    wind_speed_unit = "Mph"
    timezones = [ "America/Denver", "UTC" ]

    # /mnt/f is left out: polling it would trigger its automount every 5s.
    [system_info]
    indicators = [ "Cpu", "Memory", "Temperature", { Disk = "/", Name = "root" }, "DownloadSpeed" ]

    # Pinned to the 5600X's die sensor. Celsius overrides the en_US locale's
    # Fahrenheit; the default 60/80 °C thresholds would show the CPU's normal
    # ~60 °C as a warning, and it's rated to 90 °C.
    [system_info.temperature]
    sensor = "k10temp Tctl"
    units = "Celsius"
    warn_threshold = 75
    alert_threshold = 85

    [settings]
    lock_cmd = "loginctl lock-session"
    audio_sinks_more_cmd = "systemsettings kcm_pulseaudio"
    audio_sources_more_cmd = "systemsettings kcm_pulseaudio"
    bluetooth_more_cmd = "systemsettings kcm_bluetooth"
    wifi_more_cmd = "systemsettings kcm_networkmanagement"
    vpn_more_cmd = "systemsettings kcm_networkmanagement"

    [[settings.CustomButton]]
    name = "GPU voice"
    icon = "󰍬"
    command = "${lib.getExe gpuVoice} toggle"
    status_command = "${lib.getExe gpuVoice} status"
    tooltip = "Whisper and Kokoro on the GPU"

    # Start button: opens the dock's Kickoff menu (Plasma shows it at the
    # dock, as it belongs to that panel); right-click opens KRunner.
    [[CustomModule]]
    name = "launcher"
    type = "Button"
    icon = "" # Nerd Font NixOS snowflake
    command = "${pkgs.dbus}/bin/dbus-send --session --type=method_call --dest=org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.activateLauncherMenu"
    on_right_click = "${pkgs.dbus}/bin/dbus-send --session --type=method_call --dest=org.kde.krunner /App org.kde.krunner.App.display"

    [[CustomModule]]
    name = "gpu"
    type = "Text"
    listen_cmd = "${lib.getExe ashellGpu}"

    # Voice stack state; a red dot when only part of it is up. Click toggles.
    [[CustomModule]]
    name = "voice"
    type = "Button"
    icon = "󰍬"
    command = "${lib.getExe gpuVoice} toggle"
    listen_cmd = "${lib.getExe gpuVoice} listen"
    icons.'^on$' = "󰍬"
    icons.'^partial$' = "󰍮"
    icons.'^off$' = "󰍭"
    alert = '^partial$'

    # Icons below are TOML escapes of Nerd Font code points (ashell bundles
    # the font), so they survive editors that drop private-use characters.

    # Click: pick a region. Right-click: save the whole monitor in the
    # background. Middle-click: open Spectacle.
    [[CustomModule]]
    name = "screenshot"
    type = "Button"
    icon = "\U000F0E51"
    command = "spectacle -r"
    on_right_click = "spectacle -m -b"
    on_middle_click = "spectacle"

    [[CustomModule]]
    name = "nightlight"
    type = "Button"
    icon = "\U000F0594"
    command = "${pkgs.dbus}/bin/dbus-send --session --type=method_call --dest=org.kde.kglobalaccel /component/kwin org.kde.kglobalaccel.Component.invokeShortcut string:'Toggle Night Color'"
    listen_cmd = "${lib.getExe nightLight}"
    icons.'^(night|day)$' = "\U000F0594"
    icons.'^(off|disabled)$' = "\U000F0599"

    # Red dot when HA is unreachable. Click opens it.
    [[CustomModule]]
    name = "ha"
    type = "Button"
    icon = "\U000F07D0"
    command = "xdg-open https://ha.t-vo.us"
    listen_cmd = "${lib.getExe haStatus}"
    alert = '^down$'

    # Checks every 15 minutes. Red dot when this generation is behind main or
    # the flake.lock PR is failing. Click opens the update PRs.
    [[CustomModule]]
    name = "flake"
    type = "Button"
    icon = ""
    command = "xdg-open 'https://github.com/tvories/nix-config/pulls?q=is%3Apr+head%3Aupdate_flake_lock_action'"
    listen_cmd = "${lib.getExe flakeStatus}"
    icons.'^ok$' = ""
    icons.'^behind$' = "\U000F06B0"
    icons.'^pending$' = "\U000F0996"
    icons.'^failing$' = "\U000F0026"
    icons.'^error$' = "\U000F0164"
    alert = '^(behind|failing)$'

    # Catppuccin Macchiato.
    [appearance]
    background_color = "#24273a"
    text_color = "#cad3f5"
    primary_color = "#c6a0f6"
    success_color = "#a6da95"
    warning_color = "#eed49f"
    danger_color = "#ed8796"

    [appearance.bar]
    surface = "transparent"
  '';

  systemd.user.services.ashell = {
    Unit = {
      Description = "ashell status bar";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      # ashell's live reload misses home-manager swapping the config symlink
      # to a new store path, so restart it on switch when the config changes.
      X-Restart-Triggers = [ "${config.xdg.configFile."ashell/config.toml".source}" ];
    };
    Service = {
      ExecStart = "${pkgs.unstable.ashell}/bin/ashell";
      Restart = "on-failure";
      RestartSec = 3;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  # Home Assistant companion (Linux has no official one): reports this PC's
  # sensors to HA and takes notifications and controls back. Until it's
  # registered it serves a registration page at http://localhost:8223 and
  # waits; the server, token and MQTT settings it stores stay in
  # ~/.config/go-hass-agent, out of this repo. Logs go to the journal only,
  # at info: the quietest level it accepts (no warn or error).
  systemd.user.services.go-hass-agent = {
    Unit = {
      Description = "Go Hass Agent (Home Assistant companion)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      # It loads its scripts at startup, so restart it when the idle one changes.
      X-Restart-Triggers = [ "${idleSensor}" ];
    };
    Service = {
      ExecStart = "${lib.getExe pkgs.go-hass-agent} run --no-log-file";
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  # Idle timer for Home Assistant, from KWin's idle notifications
  # (ext-idle-notify) rather than go-hass-agent's User Activity sensor, which
  # needs the input group and setuid/setgid capabilities to read raw input.
  # swayidle records when input stopped; the agent runs the sensor script.
  # Fullscreen video inhibits idle in Plasma, so watching counts as in use.
  systemd.user.services.idle-tracker = {
    Unit = {
      Description = "Record when keyboard and mouse input stops";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = "${lib.getExe pkgs.swayidle} timeout 60 '${lib.getExe idleMark} idle' resume '${lib.getExe idleMark} active'";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
  xdg.configFile."go-hass-agent/scripts/idle".source = lib.getExe idleSensor;

  # KRdp streams the whole 5120x1440 desktop by default, wider than many H.264
  # decoders accept (macOS FreeRDP shows a white screen); share the main
  # monitor only.
  xdg.configFile."systemd/user/app-org.kde.krdpserver.service.d/monitor.conf".text = ''
    [Service]
    ExecStart=
    ExecStart=${pkgs.kdePackages.krdp}/bin/krdpserver --monitor 0
  '';

  # CurseForge is a self-updating AppImage (programs.appimage, hosts/deskmonster)
  # kept in ~/Applications. Its login finishes by opening a cfauth:// link in
  # the app, which only works with an app menu entry claiming that scheme.
  xdg.desktopEntries.curseforge = {
    name = "CurseForge";
    exec = "${config.home.homeDirectory}/Applications/curseforge-latest-linux.AppImage %U";
    icon = "applications-games";
    categories = [ "Game" ];
    mimeType = [ "x-scheme-handler/cfauth" ];
  };

  # Apps started with the (auto-login) session after every boot. Entries are
  # desktop files: an app's own (e.g. "${pkgs.foo}/share/applications/foo.desktop"),
  # or one built with makeDesktopItem when it needs extra arguments.
  xdg.autostart = {
    enable = true;
    entries = [
      # In the tray rather than as an open window.
      "${
        pkgs.makeDesktopItem {
          name = "signal-autostart";
          desktopName = "Signal";
          exec = "${lib.getExe pkgs.signal-desktop} --start-in-tray";
          icon = "signal-desktop";
        }
      }/share/applications/signal-autostart.desktop"
      "${
        pkgs.makeDesktopItem {
          name = "discord-autostart";
          desktopName = "Discord";
          exec = "${lib.getExe pkgs.discord} --start-minimized";
          icon = "discord";
        }
      }/share/applications/discord-autostart.desktop"
    ];
  };

  # Frees the GPU for World of Warcraft: stops the GPU voice containers (from
  # k8s-gitops home/gpu-deployment) while WoW runs and starts them again once
  # the game has been closed for 30s. HAProxy fails voice over to the
  # cluster's CPU whisper and kokoro in the meantime.
  # All of them, not just whisper: with whisper alone stopped, kokoro's ~1 GB
  # plus the desktop left WoW short of the 3080's 10 GB, and VRAM exhaustion
  # hangs the nvidia driver (hard freezes on 2026-12-03 and 12-06).
  # The kokoro bridge goes too, and first: HAProxy health-checks the bridge,
  # so with only kokoro-gpu down it would keep routing TTS to a dead backend.
  # Restarts run in name order, so kokoro-gpu is back before its bridge.
  # Watches the WoW process itself, not the launch: Lutris exits right after
  # handing off to Battle.net, and Battle.net stays open after the game closes,
  # so neither marks when the game starts or stops. Only containers this
  # stopped are restarted (tracked in ~/.local/state, so a reboot mid-game
  # still brings them back), never one stopped by hand.
  systemd.user.services.wow-gpu-yield = {
    Unit.Description = "Stop GPU voice containers while World of Warcraft runs";
    Service = {
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "wow-gpu-yield";
          runtimeInputs = with pkgs; [
            coreutils
            docker
            libnotify
            procps
          ];
          text = ''
            containers=(wyoming-kokoro-bridge kokoro-gpu wyoming-whisper-gpu)
            # Wow.exe, WowClassic.exe and the like, from the Wine command line.
            pattern='wow[^/\\ ]*\.exe'
            state_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/wow-gpu-yield"
            # Polls (5s apart) WoW must stay closed before restarting, so a
            # relog or a crash and relaunch doesn't bounce whisper.
            grace=6
            absent=0
            mkdir -p "$state_dir"

            # Desktop toast; a missing notification daemon (e.g. before the
            # Plasma session is up) must not stop the watcher.
            notify() {
              notify-send --app-name="GPU voice" --icon="$1" "$2" "$3" || true
            }

            while true; do
              if pgrep -f -i -- "$pattern" >/dev/null; then
                absent=0
                for c in "''${containers[@]}"; do
                  if [[ ! -e "$state_dir/$c" ]] &&
                    [[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" == true ]]; then
                    echo "WoW running: stopping $c"
                    if docker stop "$c" >/dev/null; then
                      touch "$state_dir/$c"
                      notify media-playback-pause "Stopped $c" "World of Warcraft is running; voice falls back to the cluster."
                    fi
                  fi
                done
              else
                absent=$((absent + 1))
                if ((absent >= grace)); then
                  for f in "$state_dir"/*; do
                    [[ -e "$f" ]] || continue
                    c=$(basename "$f")
                    echo "WoW closed: starting $c"
                    if docker start "$c" >/dev/null; then
                      rm -f "$f"
                      notify media-playback-start "Started $c" "World of Warcraft has closed; voice is back on the GPU."
                    fi
                  done
                fi
              fi
              sleep 5
            done
          '';
        }
      );
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "default.target" ];
  };

  programs.plasma = {
    enable = true;

    # Darkly (installed in hosts/deskmonster) for app widgets and window title
    # bars. The colour scheme is left as is.
    workspace = {
      widgetStyle = "Darkly";
      windowDecorations = {
        library = "org.kde.darkly";
        theme = "Darkly";
      };
    };

    # Stays awake for RDP, SSH and downloads; only the monitors switch off.
    powerdevil.AC = {
      autoSuspend.action = "nothing";
      turnOffDisplay = {
        idleTimeout = 900;
        idleTimeoutWhenLocked = 60;
      };
      dimDisplay.enable = false;
    };

    # Windows minimise into the dock with KWin's version of the Mac genie effect.
    kwin.effects.minimization.animation = "magiclamp";

    # Warmer screen from sunset to sunrise in Denver; the ashell bar's moon
    # button pauses and resumes it.
    kwin.nightLight = {
      enable = true;
      mode = "location";
      location = {
        latitude = "39.74";
        longitude = "-104.99";
      };
      temperature.night = 4000;
    };

    # Screen-edge timing, which also drives the auto-hidden dock and the hot
    # corners; plasma-manager has no typed options for these.
    # ElectricBorderDelay: how long the mouse rests on the edge before it
    # fires (KDE default 150 ms). ElectricBorderCooldown: how soon the same
    # edge can fire again, e.g. re-showing the dock just after it hid (KDE
    # default 350 ms; KWin keeps it at least 50 ms above the delay).
    configFile.kwinrc.Windows = {
      ElectricBorderDelay = 0;
      ElectricBorderCooldown = 100;
    };

    # macOS's Mission Control keys, on top of KDE's defaults. These use the
    # physical Ctrl key, as on a Mac; keyd's Cmd layer (hosts/deskmonster)
    # covers the Cmd shortcuts.
    shortcuts.kwin = {
      "Overview" = [
        "Meta+W"
        "Ctrl+Up"
      ]; # Mission Control
      "ExposeClass" = [
        "Meta+F7"
        "Ctrl+Down"
      ]; # App Exposé
      "Switch One Desktop to the Left" = [
        "Meta+Ctrl+Left"
        "Ctrl+Left"
      ];
      "Switch One Desktop to the Right" = [
        "Meta+Ctrl+Right"
        "Ctrl+Right"
      ];
    };

    input.keyboard = {
      repeatDelay = 250; # ms before a held key starts repeating
      repeatRate = 40; # repeats per second
      # Plasma leaves it as found, and it's always off after boot: keyd's
      # virtual keyboard doesn't inherit the BIOS state.
      numlockOnStartup = "on";
    };

    # Mac-style layout: a floating dock at the bottom of every screen, with
    # ashell (above) as the top bar in place of a Plasma menu-bar panel; the
    # global menu went with it, so apps show their menus in-window again.
    # At the first login after this block changes, plasma-manager
    # deletes and rebuilds the whole panel layout, wiping panel edits made in
    # the GUI (pinned and unpinned icons included); change them here instead.
    # Plasma panels can't magnify icons on hover. Crystal Dock 2.16 can, but
    # crashes on Plasma 6.6 when it auto-hides (KWin rejects its screen-edge
    # request with a protocol error).
    panels = [
      # Dock
      {
        location = "bottom";
        screen = "all";
        alignment = "center";
        lengthMode = "fit";
        # Hidden until the mouse reaches the bottom edge, like the Mac dock's
        # "Automatically hide and show the Dock".
        hiding = "autohide";
        floating = true;
        height = 56;
        widgets = [
          # The app launcher, moved here from the old top panel: ashell has
          # no launcher.
          {
            kickoff.icon = "nix-snowflake-white";
          }
          {
            iconTasks.launchers = [
              "applications:org.kde.dolphin.desktop"
              "applications:firefox.desktop"
              "applications:chromium-browser.desktop"
              "applications:com.mitchellh.ghostty.desktop"
              "applications:code.desktop"
              "applications:1password.desktop"
              "applications:steam.desktop"
              "applications:systemsettings.desktop"
            ];
          }
        ];
      }
    ];
  };
}
