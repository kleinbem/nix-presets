{
  pkgs,
  config,
  lib,
  ...
}:

{
  programs = {
    bash = {
      enable = true;
      initExtra = ''


        # History Sync
        export HISTCONTROL=ignoreboth:erasedups
        # Never record commands carrying a credential (JWTs, GitHub/Anthropic/
        # AWS/Slack tokens, age keys, token/password args). A leading space
        # also skips a line (ignoreboth).
        export HISTIGNORE='*eyJhbGci*:*ghp_*:*gho_*:*ghs_*:*ghu_*:*github_pat_*:*sk-ant-*:*AKIA*:*xoxb-*:*xoxp-*:*AGE-SECRET-KEY*:*--token=*:*--token *:*PASSWORD=*:*_TOKEN=*'
        export HISTSIZE=100000
        export HISTFILESIZE=100000
        shopt -s histappend
        PROMPT_COMMAND="history -a; history -n; $PROMPT_COMMAND"

        # --- Bluefin-inspired Welcome Banner ---
        if [[ -z "$TERMINAL_MOTD_SHOWN" && ! -f "$HOME/.config/no-show-user-motd" ]]; then
          export TERMINAL_MOTD_SHOWN=1
          echo -e "\n\e[1;37;44m 🚀 Welcome to your Nix Station \e[0m"
          spec=$(cat /etc/specialisation 2>/dev/null || echo "base")
          if [ "$spec" = "base" ]; then
            echo -e "\e[38;5;244m 󱄅  $(hostname) | NixOS $(nixos-version | cut -d' ' -f1) \e[0m\n"
          else
            echo -e "\e[38;5;244m 󱄅  $(hostname) \e[1;33m($spec)\e[0;38;5;244m | NixOS $(nixos-version | cut -d' ' -f1) \e[0m\n"
          fi

          echo -e " \e[1;34m>_ Command\e[0m             | \e[1;34mDescription\e[0m"
          echo -e " -----------------------|---------------------------------------"
          echo -e " \e[31mos\e[0m                     | Show all available system commands"
          echo -e " \e[31mos rebuild\e[0m             | Apply changes to your configuration"
          echo -e " \e[31mos clean\e[0m               | Clean up old generations & free space"
          echo -e " \e[31mopen <file>\e[0m            | Open any file or URL from terminal"
          echo -e " \e[31mdevenv shell\e[0m          | Enter a project-specific dev environment"
          echo ""
          echo -e " • 󰊤 \e[32mRepo\e[0m   \e[4mhttps://github.com/kleinbem/nix\e[0m"
          echo -e " • 󰋖 \e[32mDocs\e[0m   \e[4mhttps://nixos.org/manual/nixos/stable/\e[0m"
          echo ""
        fi

        # --- System Health Check ---
        if [[ $(systemctl is-system-running 2>/dev/null) == degraded ]]; then
          echo -e "\e[1;31m  🚨 SYSTEM DEGRADED: Some services failed to start.\e[0m"
          echo -e "  \e[33mRun 'systemctl --failed' to investigate.\e[0m\n"
        fi
      '';

      shellAliases = {
        ls = "eza --icons";
        ll = "eza -l --icons --git";
        tree = "eza --tree --icons";
        update = "nh os switch";
        cleanup = "nh clean all";
        hm-logs = "journalctl -xeu home-manager-${config.home.username}.service";
        claude = "sudo -v && \\claude";

        # System Control
        os = "just --justfile ~/.justfile";
        open = "xdg-open";
      };
    };

    zsh = {
      enable = true;
      initContent = ''

      '';
    };

    starship = {
      enable = true;
      settings = {
        add_newline = true;
        # 100ms ran out on busy boots (load ~60) and printed scan warnings.
        scan_timeout = 500;
        # Line 1: compact timestamp, host, full path, VCS, env/devshell, duration, exit status.
        # Line 2: prompt character at column 1 so pasted commands never wrap early.
        format = "$time$username$hostname$directory$git_branch\${custom.git_detached}$git_status\${custom.jj}$direnv\${custom.specialisation}\${custom.devshell}$nix_shell$sudo$jobs$cmd_duration$status$line_break$character";
        username = {
          format = "[$user]($style)@";
        };
        hostname = {
          ssh_only = false;
          format = "[$hostname]($style) ";
        };
        gcloud = {
          disabled = true;
        };
        character = {
          success_symbol = "[➜](bold cyan)";
          error_symbol = "[✗](bold red)";
        };
        directory = {
          truncation_length = 0;
          truncate_to_repo = false;
        };
        git_branch = {
          only_attached = true;
          format = "[$symbol$branch(:$remote_branch)]($style) ";
        };
        git_status = {
          disabled = false;
          ignore_submodules = true;
        };
        direnv = {
          disabled = false;
          symbol = "󱄅";
          style = "bold orange";
          format = "[$symbol$loaded$allowed]($style) ";
          loaded_msg = "";
          allowed_msg = "";
          unloaded_msg = " unloaded";
          not_allowed_msg = " unallowed";
          denied_msg = " denied";
        };
        nix_shell = {
          disabled = true;
        };
        custom = {
          git_detached = {
            description = "Show short commit hash on detached HEAD in non-jj Git repos";
            command = "git rev-parse --short HEAD";
            when = "git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git symbolic-ref -q HEAD >/dev/null 2>&1 && ! jj --ignore-working-copy root >/dev/null 2>&1";
            format = "[\\($output\\)]($style) ";
            style = "bold green";
          };
          jj = {
            description = "Show active jj change ID and bookmarks";
            command = "jj --ignore-working-copy --no-pager log -r @ --no-graph -T 'change_id.shortest(8) ++ if(bookmarks, \" (\" ++ bookmarks.join(\", \") ++ \")\") ++ if(empty, \"\", \"*\") ++ if(conflict, \" [conflict]\")'";
            when = "command -v jj >/dev/null && jj --ignore-working-copy root >/dev/null 2>&1";
            format = "jj:[$output]($style) ";
            style = "bold magenta";
          };
          specialisation = {
            description = "Show active NixOS specialisation";
            command = "cat /etc/specialisation";
            when = "test -f /etc/specialisation && test \"$(cat /etc/specialisation)\" != \"base\"";
            format = "[󱄅 $output]($style) ";
            style = "bold yellow";
          };
          devshell = {
            description = "Show active isolated devshell";
            command = "echo -n $STARSHIP_SHELL_SYMBOL$DEV_SHELL_NAME";
            when = "test -n \"$DEV_SHELL_NAME\"";
            format = "[$output]($style) ";
            style = "bold blue";
          };
        };
        cmd_duration = {
          min_time = 1000;
          show_milliseconds = false;
          format = "[$duration]($style) ";
        };
        time = {
          disabled = false;
          time_format = "%m-%d %T %Z";
          format = "[$time]($style) ";
        };
        status = {
          disabled = false;
        };
      };
    };

    direnv = {
      enable = true;
      nix-direnv.enable = true;
      config.global = {
        hide_env_diff = true;
        warn_timeout = "30s";
      };
      stdlib = ''
        use_devenv() {
          # Automatically detect the workspace root (Git toplevel)
          local root=$(git rev-parse --show-toplevel 2>/dev/null || echo ".")
          
          if has devenv && [[ -f "$root/devenv.nix" || -f "$root/devenv.yaml" ]]; then
            # Watch files relative to root
            watch_file "$root/devenv.nix"
            watch_file "$root/devenv.yaml"
            [[ -f "$root/devenv.lock" ]] && watch_file "$root/devenv.lock"
            
            # Load the environment by switching to root (version-agnostic)
            local env_out rc=0
            pushd "$root" > /dev/null || return 1
            if env_out=$(devenv print-dev-env); then
              eval "$env_out" || rc=$?
            else
              rc=$?
            fi
            popd > /dev/null || true
            return "$rc"
          else
            # Fallback to standard flake loading
            use flake "$root"
          fi
        }
      '';
    };

    fzf = {
      enable = true;
      enableBashIntegration = true;
    };

    bat.enable = true;

    zoxide = {
      enable = true;
      enableBashIntegration = true;
    };

    zellij = {
      enable = true;
      enableBashIntegration = false;
      settings = {
        theme = "tokyo-night";
      };
    };

    ghostty = {
      enable = true;
      # No theme set yet — pick one interactively (ghostty +list-themes)
      # and add it here once you've seen how it looks on your setup.
      settings = {
        shell-integration = "bash";
      };
    };

    ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = {
        # Don't set `IdentityAgent = "none"` for github.com: it bypasses the
        # agent, which breaks FIDO2 `sk` keys with a misleading "incorrect
        # passphrase supplied to decrypt private key" on non-interactive pushes.
        "*" = {
          AddKeysToAgent = "yes";
          ControlMaster = "auto";
          ControlPath = "~/.ssh/control-%C";
          ControlPersist = "4h";
          ServerAliveInterval = 60;
        };
      };
    };
  };

  home = {
    # The `os = "just --justfile ~/.justfile"` alias above is generic.
    # The ~/.justfile + ~/.just/ contents themselves are per-user and
    # live under nix-config/users/<name>/files/ — each user's home.nix
    # declares its own home.file entries pointing there.

    # Allow Home Manager to replace ~/.ssh/config after fix-ssh-permissions
    # materializes it into a mode-600 regular file.
    file.".ssh/config".force = lib.mkDefault true;

    sessionVariables = {
      TERMINAL = "ptyxis";
    };

    packages = with pkgs; [
      fastfetch
      yazi
      rclone
      lxqt.lxqt-openssh-askpass
      btop # Essential for monitoring n8n/Ollama resources
      systemctl-tui # Essential for monitoring systemd services
      usbutils # lsusb
      pciutils # lspci
      devenv # Added for advanced direnv integration
    ];

  };

  # Rclone setup
  systemd.user.services.setup-rclone-config = {
    Unit = {
      Description = "Setup Rclone Config from Secrets";
      After = [ "sops-nix.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = toString (
        pkgs.writeShellScript "setup-rclone-config" ''
          set -euo pipefail
          config_dir="$HOME/.config/rclone"
          ${pkgs.coreutils}/bin/mkdir -p "$config_dir"
          tmp=$(${pkgs.coreutils}/bin/mktemp "$config_dir/rclone.conf.XXXXXX")
          trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
          ${pkgs.coreutils}/bin/cp -f /run/secrets/rclone_config "$tmp"
          ${pkgs.coreutils}/bin/chmod 600 "$tmp"
          ${pkgs.coreutils}/bin/mv -f "$tmp" "$config_dir/rclone.conf"
        ''
      );
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  # SSH Config Permission Fix (The NixOS Best Practice)
  # OpenSSH is strict about permissions. Home Manager symlinks to the store are "too open".
  # This service materializes the config as a real file with 600 permissions.
  systemd.user.services.fix-ssh-permissions = {
    Unit = {
      Description = "Fix SSH Config Permissions";
      After = [ "home-manager-generation.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = toString (
        pkgs.writeShellScript "fix-ssh-permissions" ''
          ssh_config="$HOME/.ssh/config"
          if [ -L "$ssh_config" ]; then
            ${pkgs.coreutils}/bin/cp --remove-destination "$ssh_config" "$ssh_config.real"
            ${pkgs.coreutils}/bin/mv "$ssh_config.real" "$ssh_config"
            ${pkgs.coreutils}/bin/chmod 600 "$ssh_config"
            # Cleanup the backup to prevent collisions on next activation
            ${pkgs.coreutils}/bin/rm -f "$ssh_config.backup"
          fi
        ''
      );
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
