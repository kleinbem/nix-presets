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
  # revue's own data directory (REVUE_DATA_DIR in its module).
  dataDir = "${home}/.local/share/revue";
  skillsPath = "/var/lib/revue-skills";
  secretsPath = "/run/secrets/revue.env";
  hasSecrets = cfg.secretsFile != null;
  # The SQLite file on the host: the default, or one under dataDir named by databaseUrl.
  sqliteFile =
    if cfg.databaseFromSecrets then
      null
    else if cfg.databaseUrl == null then
      "revue.db"
    else if lib.hasPrefix "sqlite://${dataDir}/" cfg.databaseUrl then
      lib.head (lib.splitString "?" (lib.removePrefix "sqlite://${dataDir}/" cfg.databaseUrl))
    else
      null;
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
      # Spliced into an nftables rule: IPv4 addresses or CIDRs only.
      type = lib.types.listOf (
        let
          octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
        in
        lib.types.strMatching "(${octet}\\.){3}${octet}(/([0-9]|[12][0-9]|3[0-2]))?"
      );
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
      description = ''
        Host path of the environment file (REVUE_WEBHOOK_SECRET, REVUE_API_KEY,
        CLAUDE_CODE_OAUTH_TOKEN, ...). Set `databaseFromSecrets = true` whenever
        this file defines `DATABASE_URL`, otherwise the backup job still targets
        SQLite because the module cannot inspect the secret file.
      '';
    };
    secretFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "/run/secrets/github-app.pem" = "/run/secrets/revue_github_app_private_key";
      };
      description = ''
        Files the environment file points at (e.g. GITHUB_APP_PRIVATE_KEY_FILE),
        as container path = host path, mounted read-only. The daemon reads
        them as uid 8383, so they must be readable by it on the host, and so
        can its provider CLIs (tracking: kleinbem-dev/revue#121). Rotating a
        sops secret replaces the host symlink/inode; restart `container@revue`
        on the host so the bind mount picks up the new file.
      '';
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
      # owner/name, without .git: the clone URL and revue's lookup add nothing.
      type = lib.types.listOf (
        lib.types.addCheck (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*") (
          s: !(lib.hasSuffix ".git" s)
        )
      );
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
      example = "sqlite:///var/lib/revue/.local/share/revue/reviews.db?mode=rwc";
      description = "A SQLite URL under revue's data directory; null keeps the default one there. It ends up in the Nix store: for PostgreSQL use databaseFromSecrets (and see egress options below for LAN/host databases).";
    };
    databaseFromSecrets = lib.mkEnableOption ''
      taking DATABASE_URL (e.g. PostgreSQL with credentials) from secretsFile
      instead of a SQLite file in revue's home. With egress.restrictLan on
      (default) and egress.allowGateway off, add a LAN database's address to
      egress.lanAllowlist (or enable egress.allowGateway for a host-side DB)
    '';
  }
  # It reaches only the forges and model APIs on the internet.
  // lib.recursiveUpdate (self.inputs.nix-gantry.lib.egressOptions { inherit lib; }) {
    egress = {
      restrictLan.default = true;
      allowGateway.default = false;
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # revue's sandbox lets it write only there; elsewhere it would fall
        # back to an in-memory store without saying so.
        # tracking: kleinbem-dev/revue#120
        assertions = [
          {
            # One plain file each under /run/secrets: nothing can shadow revue's
            # own mounts or widen revue-mirror's InaccessiblePaths. Host files
            # stay out of the world-readable store.
            assertion =
              lib.all (
                path: builtins.match "/run/secrets/[A-Za-z0-9_][A-Za-z0-9_.-]*" path != null && path != secretsPath
              ) (lib.attrNames cfg.secretFiles)
              && lib.all (
                hostPath:
                let
                  segments = lib.tail (lib.splitString "/" hostPath);
                in
                lib.hasPrefix "/" hostPath
                && segments != [ ]
                && lib.all (seg: builtins.match "[A-Za-z0-9_.-]+" seg != null && seg != "." && seg != "..") segments
                && !(lib.hasPrefix "${builtins.storeDir}/" hostPath)
              ) (lib.attrValues cfg.secretFiles);
            message = "my.containers.revue.secretFiles: container paths are /run/secrets/<name> (not ${secretsPath}), host paths absolute, without empty, . or .. segments, and outside ${builtins.storeDir}.";
          }
          {
            assertion = !cfg.databaseFromSecrets || hasSecrets;
            message = "my.containers.revue.databaseFromSecrets needs secretsFile, which holds DATABASE_URL.";
          }
          {
            assertion =
              cfg.databaseUrl == null
              || (
                !cfg.databaseFromSecrets
                && sqliteFile != null
                && builtins.match "[A-Za-z0-9_][A-Za-z0-9_.-]*" sqliteFile != null
              );
            message = "my.containers.revue.databaseUrl: only a SQLite file directly under ${dataDir} (PostgreSQL goes in secretsFile with databaseFromSecrets).";
          }
        ];
      }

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
        }
        // lib.mapAttrs (_: hostPath: {
          inherit hostPath;
          isReadOnly = true;
        }) cfg.secretFiles;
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

            # Sign agy in once: `machinectl shell revue /run/current-system/sw/bin/revue-agy-login`.
            environment.systemPackages = [
              pkgs.google-antigravity-cli
              # Clean environment: not root's working directory, runtime dir or D-Bus.
              (pkgs.writeShellScriptBin "revue-agy-login" ''
                set -euo pipefail
                cd ${home}
                exec ${pkgs.util-linux}/bin/runuser -u revue -- \
                  env -i HOME=${home} XDG_CACHE_HOME=${home}/.cache USER=revue LOGNAME=revue PATH=/run/current-system/sw/bin TERM="''${TERM:-xterm}" \
                  SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
                  ${lib.getExe pkgs.google-antigravity-cli} login --no-browser
              '')
            ];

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
                "${home}/.cache".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0700";
                };
                "${home}/.semgrep".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0700";
                };
                "${home}/.claude".d = {
                  user = "revue";
                  group = "revue";
                  mode = "0700";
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

              # The module lets the daemon write ~/.gemini. claude keeps all of
              # its state, .claude.json too, in CLAUDE_CONFIG_DIR, a folder it
              # can write and rename files in; semgrep writes ~/.semgrep, the
              # caches go to ~/.cache.
              services.revue = {
                environment = {
                  CLAUDE_CONFIG_DIR = "${home}/.claude";
                  XDG_CACHE_HOME = "${home}/.cache";
                };
                serviceConfig.ReadWritePaths = [
                  "${home}/.cache"
                  "${home}/.claude"
                  "${home}/.semgrep"
                ];
              };

              services.revue-mirror = lib.mkIf (cfg.trustedRepos != [ ]) {
                description = "Mirror revue's trusted repositories at their default branch";
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                path = [ pkgs.git ];
                environment = {
                  GIT_TERMINAL_PROMPT = "0";
                  SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
                };
                serviceConfig = {
                  Type = "oneshot";
                  User = "revue";
                  Group = "revue";
                  ProtectSystem = "strict";
                  ReadWritePaths = [ reposDir ];
                  # It talks to the network as revue: keep the logins and the
                  # database out of its reach.
                  InaccessiblePaths = [
                    "-${home}/.gemini"
                    "-${home}/.claude"
                    "-${home}/.semgrep"
                    "-${home}/.cache"
                    "-${home}/.local"
                    # The env file and secretFiles (the GitHub App key): all of
                    # /run/secrets, so the closure needn't know the host's mounts.
                    "-/run/secrets"
                  ];
                  PrivateTmp = true;
                  NoNewPrivileges = true;
                  TimeoutStartSec = "10min";
                };
                # One failing repo doesn't stop the others; a clone that broke
                # off halfway is started again.
                script = ''
                  rc=0
                  # Hidden, so the owner/name glob below never sees it.
                  staging=${reposDir}/.staging
                  rm -rf "$staging"
                  ${lib.concatMapStrings (repo: ''
                    dir=${lib.escapeShellArg "${reposDir}/${repo}"}
                    url=${lib.escapeShellArg "https://github.com/${repo}.git"}
                    if ! { git -C "$dir" fetch --depth 1 origin HEAD \
                      && git -C "$dir" reset --hard FETCH_HEAD \
                      && git -C "$dir" clean -fdx; } >/dev/null 2>&1; then
                      # Missing, or broken (a clone cut off midway): clone afresh
                      # into the hidden staging dir and swap it in atomically.
                      rm -rf "$staging"
                      mkdir -p "$(dirname "$dir")"
                      if git clone --depth 1 "$url" "$staging"; then
                        if [ -e "$dir" ]; then
                          # Atomic swap (renameat2 RENAME_EXCHANGE): never a window
                          # without a checkout, and an interruption cannot lose $dir.
                          mv -T --exchange "$staging" "$dir"
                          rm -rf "$staging" || rc=1
                        else
                          mv "$staging" "$dir"
                        fi
                      else
                        rm -rf "$staging"
                        rc=1
                      fi
                    fi
                  '') cfg.trustedRepos}
                  # A repo no longer listed stops supplying trusted rules.
                  for d in ${reposDir}/*/*; do
                    [ -d "$d" ] || continue
                    case "''${d#${reposDir}/}" in
                      ${lib.concatStringsSep "|" (map lib.escapeShellArg cfg.trustedRepos)}) ;;
                      *) rm -rf "$d" || rc=1 ;;
                    esac
                  done
                  rmdir --ignore-fail-on-non-empty ${reposDir}/*/ 2>/dev/null || true
                  exit "$rc"
                '';
              };
              timers.revue-mirror = lib.mkIf (cfg.trustedRepos != [ ]) {
                wantedBy = [ "timers.target" ];
                timerConfig = {
                  OnBootSec = "0s";
                  # Also counts from a failed run, e.g. at boot before the network.
                  OnUnitInactiveSec = "1h";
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
          sqlite = lib.optional (sqliteFile != null) "${cfg.hostDataDir}/.local/share/revue/${sqliteFile}";
          paths = [ "${cfg.hostDataDir}/.local/share/revue" ];
          exclude = lib.optional (sqliteFile != null) "${cfg.hostDataDir}/.local/share/revue/${sqliteFile}*";
        };
      }
    ]
  );
}
