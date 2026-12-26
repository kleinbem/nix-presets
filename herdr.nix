{
  pkgs,
  config,
  lib,
  inputs,
  ...
}:

let
  cfg = config.modules.herdr;

  # Markdown picker for agent output (plans, reports, CLAUDE.md): newest files
  # first, rendered preview beside the list, Enter reads one in glow's pager
  # and returns to the list. --no-require-git keeps .gitignore honoured in jj
  # workspaces, which have no .git.
  mdview = pkgs.writeShellApplication {
    name = "herdr-mdview";
    runtimeInputs = [
      pkgs.fd
      pkgs.fzf
      pkgs.glow
    ];
    text = ''
      # fzf expands $FZF_PREVIEW_COLUMNS, not this shell.
      # shellcheck disable=SC2016
      fd --type f --extension md --no-require-git --exec-batch ls -t -- \
        | fzf --prompt 'md> ' \
          --preview 'glow --style dark --width "$FZF_PREVIEW_COLUMNS" {}' \
          --preview-window 'right,65%' \
          --bind 'enter:execute(glow --pager {})'
    '';
  };

  ntfyEnabled = cfg.ntfy.url != null && cfg.ntfy.topicFile != null;

  # New jj workspace for an agent: pick a fleet repo, name it (empty = auto),
  # then open it as its own herdr workspace. jj-ws-new is the same primitive
  # `just jj::ws-new` ends in.
  wsNew = pkgs.writeShellApplication {
    name = "herdr-jj-ws-new";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.fzf
      pkgs.herdr
      pkgs.jujutsu
    ];
    text = ''
      root=${lib.escapeShellArg cfg.fleetRoot}
      repo=$(
        cd "$root"
        for d in */.jj; do printf '%s\n' "''${d%/.jj}"; done \
          | fzf --prompt 'repo> ' --header 'new jj workspace for an agent'
      ) || exit 0
      read -rp "workspace name (empty = auto): " name
      name=''${name:-ws-$(date +%H%M%S)-$RANDOM}
      if ! (cd "$root/$repo" && "$root/jj-toolbox/bin/jj-ws-new" "$name"); then
        read -rp "jj-ws-new failed, press Enter to close" _
        exit 1
      fi
      herdr workspace create --cwd "$root/$repo.ws/$name" --label "$repo/$name" --focus >/dev/null
    '';
  };

  # Phone push when an agent needs you or finishes. herdr's own toasts only
  # reach the desktop the server runs on, not the remote clients.
  agentNotify = pkgs.writeShellApplication {
    name = "herdr-agent-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.herdr
      pkgs.jq
      pkgs.util-linux
    ];
    text = ''
      topic=$(cat ${lib.escapeShellArg (toString cfg.ntfy.topicFile)} 2>/dev/null) || exit 0
      [ -n "$topic" ] || exit 0

      ev=''${HERDR_PLUGIN_EVENT_JSON:-}
      status=$(jq -r '.data.agent_status // empty' <<<"$ev")
      pane=$(jq -r '.data.pane_id // empty' <<<"$ev")
      agent=$(jq -r '.data.agent // "agent"' <<<"$ev")
      [ -n "$pane" ] || exit 0

      # Remember the last status per pane: "idle" only means finished when
      # the agent was working before (not on startup or repeat reports).
      # Serialize per pane so concurrent hook threads cannot interleave reads/writes.
      state_dir=''${HERDR_PLUGIN_STATE_DIR:-''${XDG_STATE_HOME:-$HOME/.local/state}/herdr-agent-notify}
      mkdir -p "$state_dir"
      state_file="$state_dir/''${pane//[^A-Za-z0-9_-]/_}"
      exec 9>"$state_file.lock"
      flock 9
      prev=$(cat "$state_file" 2>/dev/null || true)
      printf '%s\n' "$status" >"$state_file"
      exec 9>&-

      pane_json=$(herdr pane get "$pane" 2>/dev/null || echo '{}')
      case "$status" in
        blocked)
          [ "$prev" != blocked ] || exit 0
          prio=high tags=warning what="needs you"
          ;;
        idle)
          [ "$prev" = working ] || exit 0
          # The pane you're looking at doesn't need a ping for every turn.
          [ "$(jq -r '.result.pane.focused // false' <<<"$pane_json")" != true ] || exit 0
          prio=default tags=white_check_mark what="finished"
          ;;
        *) exit 0 ;;
      esac

      ws=$(jq -r '.result.pane.workspace_id // empty' <<<"$pane_json")
      label=$(herdr workspace get "$ws" 2>/dev/null | jq -r '.result.workspace.label // empty' || true)
      body=$(jq -r '.result.pane.terminal_title_stripped // empty' <<<"$pane_json")

      # The header goes through a file descriptor, not argv (/proc/*/cmdline).
      auth=()
      if [ -r ${lib.escapeShellArg (toString cfg.ntfy.tokenFile)} ]; then
        exec {auth_fd}< <(printf 'Authorization: Bearer %s\n' "$(cat ${lib.escapeShellArg (toString cfg.ntfy.tokenFile)})")
        auth=(-H "@/dev/fd/$auth_fd")
      fi

      curl -fsS --max-time 15 "''${auth[@]}" \
        -H "Title: $agent $what''${label:+ · $label}" \
        -H "Priority: $prio" -H "Tags: $tags" \
        --data-raw "''${body:-$pane}" \
        ${lib.escapeShellArg cfg.ntfy.url}/"$topic" >/dev/null || true
    '';
  };

  pluginToml = (pkgs.formats.toml { }).generate "herdr-plugin.toml" {
    id = "kleinbem.fleet";
    name = "kleinbem fleet";
    version = "0.1.0";
    min_herdr_version = "0.9.0";
    platforms = [ "linux" ];
    events = [
      {
        on = "pane.agent_status_changed";
        command = [ (lib.getExe agentNotify) ];
      }
    ];
  };

  pluginDir = pkgs.runCommand "herdr-plugin" { } ''
    install -Dm644 ${pluginToml} $out/herdr-plugin.toml
  '';

  herdrConfigFile = (pkgs.formats.toml { }).generate "herdr-config" {
    session.resume_agents_on_restore = true;

    # tokyo-night matches the zellij theme in terminal.nix, so every
    # multiplexer in this setup shares one palette.
    theme.name = "tokyo-night";

    ui = {
      # Across ~15 sibling repos, the useful sidebar ordering is "which agent
      # needs me right now", not alphabetical-by-repo.
      agent_panel_sort = "priority";
      show_agent_labels_on_pane_borders = true;

      toast = {
        # Native desktop notification the moment a background agent finishes
        # or needs input — the point of running several agents unattended
        # across the fleet instead of watching one terminal.
        delivery = "system";
      };

      # Third row shows the PRs a space works on, reported with
      # `herdr workspace report-metadata <id> --source <s> --token pr=...`.
      # The row hides until a space reports $pr.
      sidebar.spaces = {
        row_gap = 0;
        rows = [
          [
            "state_icon"
            "workspace"
          ]
          [
            "branch"
            "git_status"
          ]
          [
            {
              token = "$pr";
              fg = "#7aa2f7";
            }
          ]
        ];
      };
    };

    keys = {
      prefix = "ctrl+b";
      command = [
        {
          key = "prefix+g";
          type = "popup";
          command = lib.getExe pkgs.lazygit;
          description = "run lazygit";
          width = "80%";
          height = "80%";
        }
        {
          key = "prefix+j";
          type = "popup";
          command = lib.getExe pkgs.jjui;
          description = "run jjui";
          width = "80%";
          height = "80%";
        }
        {
          key = "prefix+l";
          type = "popup";
          command = "${lib.getExe pkgs.jujutsu} log";
          description = "jj log";
          width = "80%";
          height = "80%";
        }
        {
          key = "prefix+t";
          type = "popup";
          command = lib.getExe pkgs.btop;
          description = "system monitor";
          width = "80%";
          height = "80%";
        }
        {
          key = "prefix+y";
          type = "popup";
          command = lib.getExe pkgs.yazi;
          description = "file browser";
          width = "80%";
          height = "80%";
        }
        {
          key = "prefix+m";
          type = "popup";
          command = lib.getExe mdview;
          description = "markdown viewer";
          width = "90%";
          height = "90%";
        }
        {
          key = "prefix+a";
          type = "popup";
          command = lib.getExe wsNew;
          description = "new jj workspace for an agent";
          width = "60%";
          height = "60%";
        }
        {
          key = "prefix+f";
          type = "popup";
          # Absolute -f/-d so this works from a popup opened inside any
          # sibling repo, not just from the workspace root.
          command = "${lib.getExe pkgs.just} -f ${cfg.fleetRoot}/justfile -d ${cfg.fleetRoot}";
          description = "kleinbem fleet hub";
          width = "80%";
          height = "80%";
        }
      ];
    };
  };
in
{
  options.modules.herdr = {
    enable = lib.mkEnableOption "Herdr terminal workspace manager for AI coding agents";

    fleetRoot = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/Develop/github.com/kleinbem";
      description = "Workspace root holding the fleet repos (fleet hub and jj workspace popups).";
    };

    ntfy = {
      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "https://ntfy.example.org";
        description = "ntfy server for agent blocked/finished pushes. Set on the host that runs the herdr server.";
      };
      topicFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "File holding the ntfy topic (a secret), readable by the herdr user.";
      };
      tokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "File with an ntfy access token that may write the topic, readable by the herdr user. Needed once the server denies anonymous access.";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.ntfy.tokenFile == null || lib.hasPrefix "https://" (toString cfg.ntfy.url);
          message = "modules.herdr.ntfy.tokenFile is set, but ntfy.url is not https://: the bearer token would go out in clear text.";
        }
      ];

      home = {
        # Herdr — terminal-based multiplexer for running/attaching to multiple AI
        # coding agent sessions in real PTYs (persistent, SSH-friendly, no Electron).
        # https://herdr.dev
        packages = [
          pkgs.herdr

          # Antigravity CLI (`agy`) from nix-packages' overlay, so the
          # antigravity-cli integration installed below has something to launch.
          pkgs.google-antigravity-cli

          # Hermes Agent CLI for interactive panes (the gateway is my.containers.hermes).
          inputs.hermes.packages.${pkgs.stdenv.hostPlatform.system}.default

          # Native Zsh completion for Herdr CLI
          (pkgs.runCommand "herdr-zsh-completion" { } ''
            mkdir -p $out/share/zsh/site-functions
            ${pkgs.herdr}/bin/herdr completion zsh > $out/share/zsh/site-functions/_herdr
          '')
        ];

        shellAliases = {
          # Unified alias matching the remote fleet client shortcut
          agents = "herdr";
        };

        activation = {
          # herdr writes runtime UI state (panel sort, onboarding flag) into its
          # only config file, so a store symlink breaks it. Keep a writable copy
          # and merge our declarative keys into it.
          herdrConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            configPath="${config.xdg.configHome}/herdr/config.toml"
            if [ -L "$configPath" ]; then
              run rm -f "$configPath"
              run install -Dm644 ${herdrConfigFile} "$configPath"
            elif [ ! -e "$configPath" ]; then
              run install -Dm644 ${herdrConfigFile} "$configPath"
            else
              tmpConfig=$(mktemp --suffix=.toml)
              ${pkgs.yq-go}/bin/yq eval-all -p toml -o toml 'select(fileIndex == 0) * select(fileIndex == 1)' "$configPath" "${herdrConfigFile}" > "$tmpConfig"
              run install -m644 "$tmpConfig" "$configPath"
              rm -f "$tmpConfig"
            fi
          '';

          # The agent state hooks carry a version stamp that must match the binary,
          # so reinstall them on every activation (idempotent). Also exports
          # herdr's agent skill for Claude Code and Antigravity.
          herdrIntegrations = lib.hm.dag.entryAfter [ "herdrConfig" ] ''
            run ${pkgs.herdr}/bin/herdr integration install claude
            run ${pkgs.herdr}/bin/herdr integration install opencode
            run ${pkgs.herdr}/bin/herdr integration install antigravity-cli
            run ${pkgs.herdr}/bin/herdr integration install hermes || true
            run ${pkgs.herdr}/bin/herdr integration install cursor || true

            # Export to a temp file first, so a failed export keeps the old skills.
            skill=$(${pkgs.coreutils}/bin/mktemp)
            if ${pkgs.herdr}/bin/herdr --skill >"$skill"; then
              run ${pkgs.coreutils}/bin/install -Dm644 "$skill" "${config.home.homeDirectory}/.gemini/config/skills/herdr/SKILL.md"
              run ${pkgs.coreutils}/bin/install -Dm644 "$skill" "${config.home.homeDirectory}/.claude/skills/herdr/SKILL.md"
            else
              warnEcho "herdr --skill failed; keeping the old skill files"
            fi
            rm -f "$skill"
          '';
        };
      };

      xdg.desktopEntries.herdr = {
        name = "Herdr";
        genericName = "AI Coding Agent Multiplexer";
        comment = "Terminal workspace manager for AI coding agents";
        exec = "${lib.getExe pkgs.ghostty} -e ${lib.getExe pkgs.herdr}";
        icon = "utilities-terminal";
        terminal = false;
        categories = [
          "Development"
          "Utility"
        ];
      };
    })

    # Re-linking the same plugin id replaces the registered path, so each
    # generation points herdr at its own store copy. Kept outside cfg.enable so
    # disabling Herdr also unregisters the persistent kleinbem.fleet plugin.
    {
      home.activation.herdrPlugin =
        lib.hm.dag.entryAfter (if cfg.enable then [ "herdrConfig" ] else [ "writeBoundary" ])
          (
            if cfg.enable && ntfyEnabled then
              ''
                run ${pkgs.coreutils}/bin/timeout 15 ${pkgs.herdr}/bin/herdr plugin link ${pluginDir} >/dev/null || true
              ''
            else if cfg.enable then
              ''
                run ${pkgs.coreutils}/bin/timeout 15 ${pkgs.herdr}/bin/herdr plugin unlink kleinbem.fleet >/dev/null 2>&1 || true
              ''
            else
              ''
                pluginsJson="${config.xdg.configHome}/herdr/plugins.json"
                if [ -f "$pluginsJson" ] && ${pkgs.gnugrep}/bin/grep -q '"kleinbem\.fleet"' "$pluginsJson"; then
                  if ! (command -v herdr >/dev/null 2>&1 && run ${pkgs.coreutils}/bin/timeout 15 herdr plugin unlink kleinbem.fleet >/dev/null 2>&1); then
                    if [ -z "''${DRY_RUN:-}" ]; then
                      tmpPlugins=$(${pkgs.coreutils}/bin/mktemp)
                      if ${pkgs.jq}/bin/jq 'if type == "array" then map(select(.id != "kleinbem.fleet")) else del(."kleinbem.fleet") end' "$pluginsJson" > "$tmpPlugins"; then
                        ${pkgs.coreutils}/bin/mv -f "$tmpPlugins" "$pluginsJson"
                      else
                        ${pkgs.coreutils}/bin/rm -f "$tmpPlugins"
                      fi
                    fi
                  fi
                fi
              ''
          );
    }
  ];
}
