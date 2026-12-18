{
  self,
  inputs ? { },
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.containers.revue;
  inherit (self.lib) mkContainer;

  # revue runs as this user; its home is the host's hostDataDir, so the
  # database, agy's login and the repo mirror persist with it.
  uid = 8383;
  home = "/var/lib/revue";
  reposDir = "${home}/repos";
  skillsPath = "/var/lib/revue-skills";
  secretsPath = "/run/secrets/revue.env";
  hasSecrets = cfg.secretsFile != null;
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.revue = {
    enable = lib.mkEnableOption "revue, the AI pull request reviewer, in a container";
    ip = lib.mkOption {
      type = lib.types.str;
      description = "Container IP on the bridge.";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/images/revue";
      description = "Host directory that becomes revue's home: database, agy login, repo mirror.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8383;
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "revue.kleinbem.dev";
      description = "Public domain (terminated by the Caddy reverse proxy).";
    };
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.0.0.20" ];
      description = ''
        IPv4 addresses or CIDRs allowed to reach the dashboard and webhook
        port, e.g. the reverse proxy's. Empty accepts any client that can
        reach the container.
      '';
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "2G";
      description = "Memory ceiling for the container; the provider CLIs run inside it.";
    };
    secretsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Host path of the environment file (REVUE_WEBHOOK_SECRET, REVUE_API_KEY, CLAUDE_CODE_OAUTH_TOKEN, ...).";
    };
    settings = lib.mkOption {
      type = lib.types.nullOr (pkgs.formats.yaml { }).type;
      default = null;
      description = "revue's `.revue.yaml` settings (`services.revue.settings`). World-readable: no secrets.";
    };
    claudeModel = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Model for the Claude CLI provider; null follows the subscription's default.";
    };
    skillsDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Host directory of review skills (SKILL.md), mounted read-only.";
    };
    trustedRepos = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+");
      default = [ ];
      example = [ "kleinbem/nix-config" ];
      description = ''
        Public GitHub repositories mirrored at their default branch, so revue
        runs Semgrep Pass 0 with the repository's own rules (.semgrep/) from a
        trusted checkout, never from the pull request.
      '';
    };
    databaseUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "SQLite or PostgreSQL URL; null keeps the SQLite database in revue's home.";
    };
  }
  # It reaches only the forges and model APIs on the internet.
  // lib.recursiveUpdate (self.inputs.nix-gantry.lib.egressOptions { inherit lib; }) {
    egress.allowGateway.default = false;
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "revue";
        cfg = cfg // {
          dataDirOwner = uid;
          dataDirGroup = uid;
        };
        inherit (cfg) secretsFile;
        secretsFilePath = secretsPath;
        bindMounts = {
          ${home} = {
            hostPath = cfg.hostDataDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs (cfg.skillsDir != null) {
          ${skillsPath} = {
            hostPath = cfg.skillsDir;
            isReadOnly = true;
          };
        };
        innerConfig =
          { pkgs, ... }:
          {
            imports = [ inputs.revue.nixosModules.default ];
            nixpkgs.overlays = [ inputs.nix-packages.overlays.default ];

            users = {
              users.revue = {
                inherit uid home;
                isSystemUser = true;
                group = "revue";
              };
              groups.revue.gid = uid;
            };

            services.revue = {
              enable = true;
              user = "revue";
              listen = "0.0.0.0:${toString cfg.port}";
              inherit (cfg) settings claudeModel databaseUrl;
              environmentFile = lib.mkIf hasSecrets secretsPath;
              skillsDir = lib.mkIf (cfg.skillsDir != null) skillsPath;
              workspaceRoot = lib.mkIf (cfg.trustedRepos != [ ]) reposDir;
              extraPackages = [
                pkgs.semgrep
                pkgs.google-antigravity-cli
                pkgs.claude-code
              ];
            };

            systemd = {
              # agy keeps its login in ~/.gemini (sign in once with
              # `antigravity-cli login --no-browser` as revue).
              # Every level owned by revue: tmpfiles won't create root-owned
              # directories inside a home owned by someone else.
              tmpfiles.settings."10-revue-home" = {
                "${home}/.local".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0755";
                };
                "${home}/.local/share".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0755";
                };
                "${home}/.gemini".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0700";
                };
                ${reposDir}.d = {
                  user = "revue";
                  group = "revue";
                  mode = "0755";
                };
              };

              services.revue-mirror = lib.mkIf (cfg.trustedRepos != [ ]) {
                description = "Mirror revue's trusted repositories at their default branch";
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                path = [ pkgs.git ];
                serviceConfig = {
                  Type = "oneshot";
                  User = "revue";
                  Group = "revue";
                  ProtectSystem = "strict";
                  ReadWritePaths = [ reposDir ];
                  PrivateTmp = true;
                  NoNewPrivileges = true;
                };
                script = lib.concatMapStrings (repo: ''
                  dir=${reposDir}/${repo}
                  if [ -d "$dir/.git" ]; then
                    git -C "$dir" fetch --depth 1 origin HEAD
                    git -C "$dir" reset --hard FETCH_HEAD
                  else
                    mkdir -p "$(dirname "$dir")"
                    git clone --depth 1 https://github.com/${repo}.git "$dir"
                  fi
                '') cfg.trustedRepos;
              };
              timers.revue-mirror = lib.mkIf (cfg.trustedRepos != [ ]) {
                wantedBy = [ "timers.target" ];
                timerConfig = {
                  OnBootSec = "1min";
                  OnUnitActiveSec = "1h";
                };
              };
            };

            networking.firewall =
              if cfg.allowedClients == [ ] then
                { allowedTCPPorts = [ cfg.port ]; }
              else
                {
                  extraInputRules = ''
                    ip saddr { ${lib.concatStringsSep ", " cfg.allowedClients} } tcp dport ${toString cfg.port} accept
                  '';
                };
          };
      })

      {
        my.backup.items.revue = {
          tier = "secure";
          sqlite = lib.optional (cfg.databaseUrl == null) "${cfg.hostDataDir}/.local/share/revue/revue.db";
          paths = [ "${cfg.hostDataDir}/.local/share/revue" ];
          exclude = lib.optional (cfg.databaseUrl == null) "${cfg.hostDataDir}/.local/share/revue/revue.db*";
        };
      }
    ]
  );
}
