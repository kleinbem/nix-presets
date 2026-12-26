{
  pkgs,
  config,
  lib,
  ...
}:

{
  options.modules.mcp = {
    enable = lib.mkEnableOption "MCP Servers for AI Tools";
    projectDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "${config.home.homeDirectory}/Develop/github.com/kleinbem/nix";
      description = "Optional project directory where `.mcp.json` and `.claude/settings.local.json` are synced. Skipped when null or missing.";
    };
    workspaceAtlas = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable the workspace-atlas MCP server.";
      };
      scriptPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "${config.home.homeDirectory}/Develop/github.com/kleinbem/nix/tools/workspace-mcp.py";
        description = "Path to workspace-mcp.py. Set null (or disable workspaceAtlas) on hosts without this checkout.";
      };
    };
    bambu = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable Bambu Lab 3D Printer MCP Server";
      };
      printerIp = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Bambu Lab Printer IP Address";
      };
      serialNumber = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Bambu Lab Printer Serial Number";
      };
      accessCodeFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/bambu_access_code";
        description = "Runtime secret file containing the Bambu Lab Printer LAN Access Code (never embedded in the Nix store).";
      };
    };
    blender = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable Blender MCP Server for organic 3D modeling";
      };
    };
    freecad = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable FreeCAD MCP Server (freecad-mcp) globally for AI-driven CAD";
      };
    };
    gimp = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable GIMP 3 MCP Server (gimp3-mcp) for AI-driven photo editing";
      };
    };
    openscad = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable OpenSCAD MCP Server for code-based CAD";
      };
    };
    svelte = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable official Svelte 5 & SvelteKit documentation MCP server (@sveltejs/mcp)";
      };
    };
    buzz = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable Buzz developer MCP server (buzz-dev-mcp) for workspace AI coding agents";
      };
    };
    agentTaskQueue = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Enable Block's agent-task-queue MCP server (run_task / task_status):
          agents queue their expensive commands (builds, tests) so several
          sessions on one machine run them one at a time per queue.
        '';
      };
    };
    github = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable GitHub MCP server (prefer gh CLI and jj git push)";
      };
    };
    filesystem = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable filesystem MCP server (prefer native agent file tools)";
      };
    };
    memory = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable MCP knowledge graph memory server";
      };
      filePath = lib.mkOption {
        type = lib.types.str;
        default = "${config.xdg.dataHome}/mcp-memory/memory.jsonl";
        description = "Absolute writable path for the MCP memory server's JSONL store (MEMORY_FILE_PATH).";
      };
    };
    sequentialThinking = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable sequential thinking MCP server (superseded by native model thinking)";
      };
    };
    hindsight = {
      enable = lib.mkEnableOption "the fleet's Hindsight memory bank as an MCP server (via mcp-proxy)";
      url = lib.mkOption {
        type = lib.types.str;
        example = "http://10.85.50.10:8888";
        description = "Base URL of the Hindsight API (containers/hindsight.nix).";
      };
      bank = lib.mkOption {
        type = lib.types.str;
        default = "fleet";
        description = "Memory bank every agent shares; its MCP endpoint is <url>/mcp/<bank>/.";
      };
      tokenFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/hindsight_api_key";
        description = "File holding the API key: read at launch by the stdio wrapper, inlined into Antigravity's mode-600 mcp_config.json.";
      };
    };
    homeAssistant = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Bridge the HA-MCP server running inside the Home Assistant
          container (ha_mcp_tools custom component, nix-presets
          containers/home-assistant.nix) into every stdio MCP client here
          via mcp-proxy. The connect URL is the credential (HA-MCP "Secret
          URL" mode): stdio clients read it at launch from `urlFile`;
          Antigravity gets it inlined into its mode-600 mcp_config.json.
        '';
      };
      urlFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/secrets/ha_mcp_url";
        description = ''
          File holding the HA-MCP connect URL (one line). A sops-nix secret
          owned by the desktop user on the host; see nix-config
          hosts/nixos-nvme/secrets.nix.
        '';
      };
    };
    servers = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            command = lib.mkOption {
              type = lib.types.str;
              description = "Program that serves MCP over stdio.";
            };
            args = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Arguments for `command`.";
            };
            env = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Environment for the server process.";
            };
          };
        }
      );
      readOnly = true;
      description = ''
        The stdio MCP servers this module registers, keyed by server name:
        the enabled set above in the `mcpServers` shape every client here
        gets. Read-only; other modules translate it for clients with another
        config format (goose extensions in nix-config's ai-agents.nix).
      '';
    };
  };

  config = lib.mkIf config.modules.mcp.enable (
    let
      # Own file so the updater can bump and build exactly what ships here.
      freecadMcpPkg = pkgs.python3.pkgs.callPackage ./pkgs/freecad-mcp.nix { };

      # Two halves: the MCP server (stdio, started by the AI client) and a
      # GIMP plugin that listens on localhost:9877 once started via
      # Tools > MCP > Start MCP Server.
      # The server is our nix-packages package (held in nix-detour-fleet while it
      # needs mcp 1.x).
      gimp3McpPkg = pkgs.gimp3-mcp;

      # GIMP 3 only loads plugins that are executable and live in a folder of
      # the same name; pull the plugin out of the sdist and mark it executable.
      # nixpkgs GIMP ships no pygimp.interp, so `#!/usr/bin/env python3` would
      # pick up a Python without PyGObject and GIMP silently drops the plugin.
      # Pin the shebang to the same python+pygobject3 env GIMP's bundled
      # plugins use; GIMP's wrapper supplies GI_TYPELIB_PATH for Gimp-3.0.
      gimpPython = pkgs.python3.withPackages (ps: [ ps.pygobject3 ]);
      gimp3McpPlugin = pkgs.runCommand "gimp3-mcp-plugin" { } ''
        mkdir -p $out
        tar -xzf ${gimp3McpPkg.src} --strip-components=1 -C $out gimp3_mcp-${gimp3McpPkg.version}/gimp-mcp-plugin.py
        sed -i '1s|^#!.*|#!${gimpPython.interpreter}|' $out/gimp-mcp-plugin.py
        chmod 755 $out/gimp-mcp-plugin.py
      '';

      pythonWithMcp = pkgs.python3.withPackages (
        ps: with ps; [
          mcp
          pydantic
          pydantic-core
          google-auth
          google-auth-oauthlib
          google-api-python-client
          requests
          psutil
        ]
      );

      # One table for every client: the activation below copies it as
      # mcp_config.json, modules.mcp.servers exposes it for the rest.
      servers =
        (lib.optionalAttrs
          (config.modules.mcp.workspaceAtlas.enable && config.modules.mcp.workspaceAtlas.scriptPath != null)
          {
            workspace-atlas = {
              command = "${pythonWithMcp}/bin/python3";
              args = [
                "-u"
                config.modules.mcp.workspaceAtlas.scriptPath
              ];
            };
          }
        )
        // (lib.optionalAttrs config.modules.mcp.github.enable {
          github = {
            command = "atlas";
            args = [
              "mcp"
              "launch"
              "github"
              (lib.getExe pkgs.github-mcp-server)
              "stdio"
            ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.filesystem.enable {
          filesystem = {
            command = lib.getExe pkgs.mcp-server-filesystem;
            args = [ "${config.home.homeDirectory}/Develop" ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.memory.enable {
          memory = {
            command = lib.getExe pkgs.mcp-server-memory;
            args = [ ];
            env = {
              MEMORY_FILE_PATH = config.modules.mcp.memory.filePath;
            };
          };
        })
        // (lib.optionalAttrs config.modules.mcp.sequentialThinking.enable {
          "sequential-thinking" = {
            command = lib.getExe pkgs.mcp-server-sequential-thinking;
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.freecad.enable {
          freecad = {
            command = lib.getExe freecadMcpPkg;
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.bambu.enable {
          bambu-printer = {
            command = lib.getExe (
              pkgs.writeShellApplication {
                name = "bambu-mcp";
                runtimeInputs = [
                  pkgs.coreutils
                  pkgs.nodejs_22
                ];
                text = with config.modules.mcp.bambu; ''
                  code_file=${lib.escapeShellArg accessCodeFile}
                  if [ ! -r "$code_file" ]; then
                    echo "bambu-mcp: $code_file missing or unreadable" >&2
                    exit 1
                  fi
                  BAMBU_PRINTER_IP=${lib.escapeShellArg printerIp}
                  BAMBU_SERIAL=${lib.escapeShellArg serialNumber}
                  BAMBU_ACCESS_CODE="$(tr -d '\n' < "$code_file")"
                  export BAMBU_PRINTER_IP BAMBU_SERIAL BAMBU_ACCESS_CODE
                  exec npx -y @griches/bambu-mcp
                '';
              }
            );
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.blender.enable {
          blender = {
            command = "${pkgs.nodejs_22}/bin/npx";
            args = [
              "-y"
              "blender-mcp"
            ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.gimp.enable {
          gimp = {
            command = lib.getExe gimp3McpPkg;
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.openscad.enable {
          openscad = {
            command = "${pkgs.nodejs_22}/bin/npx";
            args = [
              "-y"
              "openscad-mcp-server"
            ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.svelte.enable {
          svelte = {
            command = "${pkgs.nodejs_22}/bin/npx";
            args = [
              "-y"
              "@sveltejs/mcp"
            ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.homeAssistant.enable {
          home-assistant = {
            command = lib.getExe (
              pkgs.writeShellApplication {
                name = "home-assistant-mcp";
                runtimeInputs = [ pkgs.mcp-proxy ];
                text = ''
                  url_file=${lib.escapeShellArg config.modules.mcp.homeAssistant.urlFile}
                  if [ ! -r "$url_file" ]; then
                    echo "home-assistant-mcp: $url_file missing or unreadable — add ha_mcp_url to the host's sops file" >&2
                    exit 1
                  fi
                  exec mcp-proxy --transport streamablehttp "$(tr -d '\n' < "$url_file")"
                '';
              }
            );
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.hindsight.enable {
          hindsight = {
            command = lib.getExe (
              pkgs.writeShellApplication {
                name = "hindsight-mcp";
                runtimeInputs = [ pkgs.mcp-proxy ];
                text = with config.modules.mcp.hindsight; ''
                  token_file=${lib.escapeShellArg tokenFile}
                  if [ ! -r "$token_file" ]; then
                    echo "hindsight-mcp: $token_file missing or unreadable — the host needs hindsight_api_key from kleinbem-secrets" >&2
                    exit 1
                  fi
                  # The env var keeps the key out of argv.
                  API_ACCESS_TOKEN="$(tr -d '\n' < "$token_file")"
                  export API_ACCESS_TOKEN
                  exec mcp-proxy --transport streamablehttp ${lib.escapeShellArg "${url}/mcp/${bank}/"}
                '';
              }
            );
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.buzz.enable {
          buzz = {
            command = lib.getExe pkgs.buzz-dev-mcp;
            args = [ ];
          };
        })
        // (lib.optionalAttrs config.modules.mcp.agentTaskQueue.enable {
          agent-task-queue = {
            command = lib.getExe pkgs.agent-task-queue;
            args = [ ];
          };
        });
    in
    {
      modules.mcp.servers = servers;

      home = {
        # Ensure Atlas and Python with MCP are available in the home environment
        packages = [
          (pkgs.callPackage ./atlas/default.nix { })
          pythonWithMcp
        ]
        ++ lib.optional config.modules.mcp.freecad.enable freecadMcpPkg
        ++ lib.optional config.modules.mcp.gimp.enable pkgs.gimp3;

        file =
          lib.optionalAttrs config.modules.mcp.freecad.enable {
            ".local/share/FreeCAD/Mod/FreeCADMCP".source = "${freecadMcpPkg.src}/addon/FreeCADMCP";
          }
          // lib.optionalAttrs config.modules.mcp.gimp.enable {
            # GIMP keeps a settings folder per minor version (e.g. 3.2)
            ".config/GIMP/${lib.versions.majorMinor pkgs.gimp3.version}/plug-ins/gimp-mcp-plugin/gimp-mcp-plugin.py".source =
              "${gimp3McpPlugin}/gimp-mcp-plugin.py";
          };

        # ---------------------------------------------------------
        # Editor & AI Assistant (Claude, Antigravity, Roo-Cline, etc.) Integration
        # ---------------------------------------------------------
        # This automatically registers the MCP servers in your editors and standalone clients
        activation.setupMcpConfigs =
          let
            # The submodule fills in env = { }, which no server here sets;
            # drop it so the JSON stays minimal.
            mcpConfig = {
              mcpServers = lib.mapAttrs (
                _: server: lib.filterAttrs (name: value: !(name == "env" && value == { })) server
              ) config.modules.mcp.servers;
            };

            mcpJson = pkgs.writeText "mcp_config.json" (builtins.toJSON mcpConfig);

            # Registered but off: agents use the CLIs first and a server is
            # switched on per client when needed. Cline/Roo read `disabled`;
            # Claude Code gets it through its project approvals below; Claude
            # Desktop has no such key; Antigravity gets its own list below.
            mcpJsonOff = pkgs.writeText "mcp_config.json" (
              builtins.toJSON {
                mcpServers = lib.mapAttrs (_: server: server // { disabled = true; }) mcpConfig.mcpServers;
              }
            );
            # Antigravity starts every listed server in every session, `disabled`
            # or not (agy 1.5.30; no-link: closed-source CLI, no public tracker),
            # so it gets only the remote servers, as serverUrl: no local process.
            # Add a local one for a while with `agy mcp add`. Secrets are inlined,
            # hence mode 600; a missing or empty secret leaves that server out.
            # jq and mv are separate commands so a failed read stops activation.
            jq = "${pkgs.jq}/bin/jq";
            trim = ''gsub("^\\s+|\\s+$"; "")'';
            antigravityRemote = lib.concatStrings [
              (lib.optionalString config.modules.mcp.hindsight.enable (
                with config.modules.mcp.hindsight;
                ''
                  if [ -r ${lib.escapeShellArg tokenFile} ]; then
                    ${jq} --rawfile tok ${lib.escapeShellArg tokenFile} \
                      --arg url ${lib.escapeShellArg "${lib.removeSuffix "/" url}/mcp/${bank}/"} \
                      '($tok | ${trim}) as $t | if $t == "" then . else .mcpServers.hindsight = {serverUrl: $url, headers: {Authorization: ("Bearer " + $t)}, disabled: true} end' \
                      "$agJson" > "$agJson.new"
                    mv "$agJson.new" "$agJson"
                  fi
                ''
              ))
              (lib.optionalString config.modules.mcp.homeAssistant.enable ''
                if [ -r ${lib.escapeShellArg config.modules.mcp.homeAssistant.urlFile} ]; then
                  ${jq} --rawfile url ${lib.escapeShellArg config.modules.mcp.homeAssistant.urlFile} \
                    '($url | ${trim}) as $u | if $u == "" then . else .mcpServers."home-assistant" = {serverUrl: $u, disabled: true} end' \
                    "$agJson" > "$agJson.new"
                  mv "$agJson.new" "$agJson"
                fi
              '')
            ];
            mcpNames = builtins.toJSON (lib.attrNames config.modules.mcp.servers);
            projectDir = config.modules.mcp.projectDir;
          in
          lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            if [ -n "''${DRY_RUN:-}" ]; then
              verboseEcho "DRY_RUN: skipping MCP client configuration writes"
            else
              ${lib.optionalString config.modules.mcp.memory.enable ''
                mkdir -p "$(dirname ${lib.escapeShellArg config.modules.mcp.memory.filePath})"
              ''}
              mkdir -p "${config.home.homeDirectory}/.gemini/antigravity"
              mkdir -p "${config.home.homeDirectory}/.gemini/antigravity-ide"
              mkdir -p "${config.home.homeDirectory}/.gemini/config"
              mkdir -p "${config.home.homeDirectory}/.config/Claude"
              mkdir -p "${config.home.homeDirectory}/.antigravity-ide/User/globalStorage/rooveterinaryinc.roo-cline/settings"
              mkdir -p "${config.home.homeDirectory}/.config/antigravity/data/User/globalStorage/rooveterinaryinc.roo-cline/settings"
              mkdir -p "${config.home.homeDirectory}/.config/cursor/data/User/globalStorage/rooveterinaryinc.roo-cline/settings"
              mkdir -p "${config.home.homeDirectory}/.config/windsurf/data/User/globalStorage/rooveterinaryinc.roo-cline/settings"

              (
                umask 077
                agJson=$(mktemp)
                trap 'rm -f "$agJson" "$agJson.new"' EXIT
                echo '{"mcpServers":{}}' > "$agJson"
                ${antigravityRemote}
                for dir in antigravity antigravity-ide config; do
                  # Staged next to the target so the mv is atomic for running sessions.
                  target="${config.home.homeDirectory}/.gemini/$dir/mcp_config.json"
                  install -m 600 "$agJson" "$target.tmp"
                  mv -f "$target.tmp" "$target"
                done
              )

              # Remove dangling symlink if sops previously owned it
              rm -f "${config.home.homeDirectory}/.config/Claude/claude_desktop_config.json"
              cp -f "${mcpJson}" "${config.home.homeDirectory}/.config/Claude/claude_desktop_config.json"
              chmod 644 "${config.home.homeDirectory}/.config/Claude/claude_desktop_config.json"

              cp -f "${mcpJsonOff}" "${config.home.homeDirectory}/.antigravity-ide/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"
              chmod 644 "${config.home.homeDirectory}/.antigravity-ide/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"

              cp -f "${mcpJsonOff}" "${config.home.homeDirectory}/.config/antigravity/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"
              chmod 644 "${config.home.homeDirectory}/.config/antigravity/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"

              cp -f "${mcpJsonOff}" "${config.home.homeDirectory}/.config/cursor/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"
              chmod 644 "${config.home.homeDirectory}/.config/cursor/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"

              cp -f "${mcpJsonOff}" "${config.home.homeDirectory}/.config/windsurf/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"
              chmod 644 "${config.home.homeDirectory}/.config/windsurf/data/User/globalStorage/rooveterinaryinc.roo-cline/settings/cline_mcp_settings.json"

              ${lib.optionalString (projectDir != null) ''
                projectDir=${lib.escapeShellArg projectDir}
                if [ -d "$projectDir" ]; then
                  cp -f "${mcpJson}" "$projectDir/.mcp.json"
                  chmod 644 "$projectDir/.mcp.json"

                  # Claude Code: every .mcp.json server not yet approved or refused
                  # starts refused; /mcp turns one on and that choice is kept.
                  claudeLocal="$projectDir/.claude/settings.local.json"
                  current='{}'
                  if [ -s "$claudeLocal" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$claudeLocal" >/dev/null 2>&1; then
                    current=$(cat "$claudeLocal")
                  fi
                  tmp=$(mktemp)
                  echo "$current" | ${pkgs.jq}/bin/jq --argjson names ${lib.escapeShellArg mcpNames} '
                    (.enabledMcpjsonServers // []) as $on
                    | (.disabledMcpjsonServers // []) as $off
                    | .disabledMcpjsonServers = $off + ($names - $on - $off)
                  ' > "$tmp"
                  install -Dm644 "$tmp" "$claudeLocal"
                  rm -f "$tmp"
                fi
              ''}
            fi
          '';
      };
    }
  );
}
