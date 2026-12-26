{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.containers.forgejo;
  inherit (self.lib) mkContainer;
  tlsOpts = import ../lib/tls-options.nix { inherit lib; };
  oidcOpts = import ../lib/oidc-options.nix {
    inherit lib;
    defaultName = "forgejo";
  };

  hasAdmin = cfg.admin.passwordFile != null;
  hasOidc = cfg.oidc.enable;
  mirrorCfg = cfg.mirrors.github;
  hasMirrors = mirrorCfg.owners != [ ];

  # Fixed paths the secret files are bind-mounted to inside the container.
  adminPasswordPath = "/run/secrets/forgejo-admin-password";
  oidcSecretPath = "/run/secrets/forgejo-oidc-secret";
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.forgejo = {
    enable = lib.mkEnableOption "Forgejo container (self-hosted Git forge)";
    ip = lib.mkOption {
      type = lib.types.str;
      description = "Container IP on the cbr0 bridge.";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/images/forgejo";
      description = "Host directory holding repositories, LFS objects and the PostgreSQL database.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3000;
      description = "Internal HTTP port.";
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = "git.kleinbem.dev";
      description = "Public host (no scheme). Caddy terminates TLS in front.";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "1G";
    };
    ssh = {
      enable = lib.mkEnableOption "Forgejo's built-in SSH server for git over SSH";
      port = lib.mkOption {
        type = lib.types.port;
        default = 2222;
        description = "Port the built-in SSH server listens on and advertises in clone URLs.";
      };
    };
    actions.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forgejo Actions. Runners are registered separately (forgejo-runner on a host).";
    };

    mirrors.github = {
      owners = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "kleinbem" ];
        description = ''
          GitHub users or orgs whose public, non-archived repos are pull-mirrored
          into a Forgejo org of the same name, as private repos. A daily job adds
          new ones; Forgejo syncs each on its interval. Needs admin.passwordFile.
        '';
      };
      includeForks = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Mirror forks too (nixpkgs alone is several GB).";
      };
      interval = lib.mkOption {
        type = lib.types.str;
        default = "8h";
        description = "Sync interval for new mirrors (at least the server's 10m minimum).";
      };
      apiUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://api.github.com";
        description = "GitHub REST API base. Only tests change it.";
      };
      cloneBase = lib.mkOption {
        type = lib.types.str;
        default = "https://github.com";
        description = "Base of the clone URLs (<base>/<owner>/<repo>.git). Only tests change it.";
      };
      allowLocalNetworks = lib.mkOption {
        type = lib.types.bool;
        default = false;
        internal = true;
        description = "Let migrations clone from private addresses. Only for the VM test.";
      };
    };

    admin = {
      name = lib.mkOption {
        type = lib.types.str;
        default = "martin";
        description = "Local admin account, created once if missing.";
      };
      email = lib.mkOption {
        type = lib.types.str;
        default = "martin@kleinbem.dev";
      };
      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Host path to the admin password. null ⇒ no admin is created (first OIDC user is not admin).";
      };
    };
  }
  // tlsOpts
  // {
    oidc = oidcOpts.oidc // {
      clientSecretFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Host path to the Authentik client secret. Required when oidc.enable.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = !hasOidc || cfg.oidc.clientSecretFile != null;
            message = "my.containers.forgejo.oidc.enable needs oidc.clientSecretFile.";
          }
          {
            assertion = !hasMirrors || hasAdmin;
            message = "my.containers.forgejo.mirrors.github needs admin.passwordFile (the mirror job uses the admin API).";
          }
        ];
      }
      (mkContainer {
        inherit config;
        name = "forgejo";
        inherit cfg;
        subDirs = [ "postgresql" ];
        innerConfig =
          { config, ... }:
          {
            # Major pinned: an unpinned default changes under a nixpkgs bump
            # and Postgres then refuses to start on the existing datadir.
            services.postgresql.package = pkgs.postgresql_17;

            # Pinned: a dynamic id can shift when the container's user list
            # changes, and only the top-level dirs get re-chowned, not the
            # repositories inside (same trap as buzz.nix).
            users.users.forgejo.uid = 990;
            users.groups.forgejo.gid = 990;

            services.forgejo = {
              enable = true;
              database = {
                type = "postgres";
                createDatabase = true;
              };
              lfs.enable = true;
              settings = {
                server = {
                  DOMAIN = cfg.domain;
                  ROOT_URL = "https://${cfg.domain}/";
                  HTTP_ADDR = "0.0.0.0";
                  HTTP_PORT = cfg.port;
                  DISABLE_SSH = !cfg.ssh.enable;
                  START_SSH_SERVER = cfg.ssh.enable;
                  SSH_PORT = cfg.ssh.port;
                  SSH_LISTEN_PORT = cfg.ssh.port;
                };
                session.COOKIE_SECURE = true;
                # No open sign-up. With OIDC, accounts come only from Authentik.
                service = {
                  DISABLE_REGISTRATION = !hasOidc;
                  ALLOW_ONLY_EXTERNAL_REGISTRATION = hasOidc;
                  SHOW_REGISTRATION_BUTTON = false;
                };
                # A new Authentik login gets its own account (derived from the
                # email prefix so email-formatted usernames like Google logins
                # don't fail Forgejo's character validation). One whose name
                # matches a local account must log in locally once to link.
                oauth2_client = {
                  ENABLE_AUTO_REGISTRATION = true;
                  USERNAME = "email";
                  ACCOUNT_LINKING = "login";
                  OPENID_CONNECT_SCOPES = lib.concatStringsSep " " cfg.oidc.scopes;
                };
                repository.DEFAULT_PRIVATE = "private";
                mirror = {
                  ENABLED = true;
                  DEFAULT_INTERVAL = "8h";
                  MIN_INTERVAL = "10m";
                };
                actions.ENABLED = cfg.actions.enable;
                mailer.ENABLED = false;
              }
              // lib.optionalAttrs mirrorCfg.allowLocalNetworks {
                migrations.ALLOW_LOCALNETWORKS = true;
              };
            };

            # The CLI for admin work: run it as the forgejo user, e.g.
            # `runuser -u forgejo -- forgejo --work-path /var/lib/forgejo admin user list`.
            environment.systemPackages = [ config.services.forgejo.package ];

            systemd = {
              # Creates the admin and the Authentik login source the NixOS module
              # leaves to the CLI. Idempotent: reruns update, never duplicate.
              services.forgejo-bootstrap = lib.mkIf (hasAdmin || hasOidc) {
                description = "Forgejo admin user and Authentik login source";
                after = [ "forgejo.service" ];
                requires = [ "forgejo.service" ];
                wantedBy = [ "multi-user.target" ];
                path = [
                  config.services.forgejo.package
                  pkgs.gawk
                  pkgs.gnugrep
                ];
                environment = {
                  USER = "forgejo";
                  HOME = "/var/lib/forgejo";
                  FORGEJO_WORK_DIR = "/var/lib/forgejo";
                  FORGEJO_CUSTOM = "/var/lib/forgejo/custom";
                };
                serviceConfig = {
                  Type = "oneshot";
                  # Stays active, so the mirror job's requires doesn't rerun it daily.
                  RemainAfterExit = true;
                  # add-oauth fetches Authentik's discovery document, so keep
                  # trying while Authentik is down or still starting.
                  Restart = "on-failure";
                  RestartSec = "30s";
                  User = "forgejo";
                  Group = "forgejo";
                  WorkingDirectory = "/var/lib/forgejo";
                };
                script =
                  lib.optionalString hasAdmin ''
                    if ! forgejo admin user list --admin | awk 'NR>1 {print $2}' | grep -qx ${lib.escapeShellArg cfg.admin.name}; then
                      forgejo admin user create --admin \
                        --username ${lib.escapeShellArg cfg.admin.name} \
                        --email ${lib.escapeShellArg cfg.admin.email} \
                        --password "$(cat ${adminPasswordPath})" \
                        --must-change-password=false
                    fi
                  ''
                  + lib.optionalString hasOidc ''
                    args=(
                      --name authentik
                      --provider openidConnect
                      --key ${lib.escapeShellArg cfg.oidc.clientId}
                      --secret "$(cat ${oidcSecretPath})"
                      --auto-discover-url ${lib.escapeShellArg cfg.oidc.issuerUrl}
                      --skip-local-2fa
                    )
                    for s in ${lib.escapeShellArgs cfg.oidc.scopes}; do args+=(--scopes "$s"); done
                    id=$(forgejo admin auth list | awk '$2 == "authentik" {print $1}')
                    if [ -n "$id" ]; then
                      forgejo admin auth update-oauth --id "$id" "''${args[@]}"
                    else
                      forgejo admin auth add-oauth "''${args[@]}"
                    fi
                  '';
              };

              # Adds a pull mirror for every repo of the owners that has none yet.
              # Existing mirrors are left alone: Forgejo syncs them itself.
              services.forgejo-github-mirrors = lib.mkIf hasMirrors {
                description = "Add Forgejo pull mirrors for new GitHub repos";
                after = [
                  "forgejo.service"
                  "forgejo-bootstrap.service"
                ];
                # wants, not requires: a failing Authentik step must not block
                # mirroring; a missing admin still shows up as a 401.
                requires = [ "forgejo.service" ];
                wants = [ "forgejo-bootstrap.service" ];
                path = [
                  pkgs.curl
                  pkgs.gnused
                  pkgs.jq
                ];
                serviceConfig = {
                  Type = "oneshot";
                  DynamicUser = true;
                  LoadCredential = "admin-password:${adminPasswordPath}";
                };
                script = ''
                  set -euo pipefail
                  api=http://127.0.0.1:${toString cfg.port}/api/v1
                  # Credentials go through curl's stdin config, never argv.
                  # curl's config parser unescapes \ and " inside quoted values.
                  pw=$(cat "$CREDENTIALS_DIRECTORY/admin-password")
                  # A line break would end the curl config line early.
                  case $pw in *$'\n'* | *$'\r'*)
                    echo "admin password contains a line break" >&2
                    exit 1
                    ;;
                  esac
                  cred=$(printf '%s:%s' ${lib.escapeShellArg cfg.admin.name} "$pw" | sed 's/[\\"]/\\&/g')
                  fj() {
                    printf 'user = "%s"\n' "$cred" |
                      curl -sS --connect-timeout 15 --max-time 60 -K - -H 'Content-Type: application/json' "$@"
                  }
                  status() { fj -o /dev/null -w '%{http_code}' "$@" || true; }
                  # 200 means it exists, 404 that it doesn't; anything else is an error (rc=2).
                  exists() {
                    local code
                    code=$(status "$1")
                    case $code in
                      200) return 0 ;;
                      404) return 1 ;;
                      *) echo "$1: HTTP $code" >&2; return 2 ;;
                    esac
                  }
                  for _ in $(seq 60); do
                    curl -sf -o /dev/null --max-time 5 "http://127.0.0.1:${toString cfg.port}/api/healthz" && break
                    sleep 2
                  done
                  failed=0
                  err=$(mktemp)
                  repo_body=$(mktemp)
                  trap 'rm -f "$err" "$repo_body"' EXIT
                  forks=${lib.boolToString mirrorCfg.includeForks}
                  for owner in ${lib.escapeShellArgs mirrorCfg.owners}; do
                    # A failing owner is reported at the end, not fatal for the others.
                    # Users and orgs share one namespace: an existing user owns the mirrors.
                    rc=0
                    exists "$api/users/$owner" || rc=$?
                    if [ "$rc" -eq 2 ]; then
                      failed=1
                      continue
                    elif [ "$rc" -eq 1 ]; then
                      if ! fj --fail-with-body -X POST "$api/orgs" \
                        -d "$(jq -n --arg o "$owner" '{username: $o, visibility: "private"}')" >"$err" 2>&1; then
                        echo "failed to create org $owner: $(cat "$err")" >&2
                        failed=1
                        continue
                      fi
                      echo "created org $owner"
                    fi
                    page=1
                    while :; do
                      if ! repos=$(curl -fsS --connect-timeout 15 --max-time 60 \
                        -H 'Accept: application/vnd.github+json' \
                        "${mirrorCfg.apiUrl}/users/$owner/repos?per_page=100&type=owner&page=$page"); then
                        echo "failed to list GitHub repos of $owner (page $page)" >&2
                        failed=1
                        break
                      fi
                      if ! names=$(jq -r --argjson forks "$forks" \
                        '.[] | select((.archived | not) and (.private | not) and ($forks or (.fork | not))) | .name' \
                        <<<"$repos"); then
                        echo "unexpected GitHub listing for $owner (page $page)" >&2
                        failed=1
                        break
                      fi
                      while IFS= read -r name; do
                        [ -n "$name" ] || continue
                        url="${mirrorCfg.cloneBase}/$owner/$name.git"
                        curl_rc=0
                        code=$(fj -o "$repo_body" -w '%{http_code}' "$api/repos/$owner/$name") || curl_rc=$?
                        if [ "$curl_rc" -ne 0 ]; then
                          echo "$api/repos/$owner/$name: curl failed (exit $curl_rc, HTTP $code)" >&2
                          failed=1
                          continue
                        fi
                        case $code in
                          200)
                            if ! jq -e 'type == "object"' "$repo_body" >/dev/null; then
                              echo "$api/repos/$owner/$name: invalid JSON response" >&2
                              failed=1
                              continue
                            fi
                            if ! jq -e --arg url "$url" '(.mirror == true) and (.original_url == $url)' "$repo_body" >/dev/null; then
                              echo "skipping $owner/$name: existing repo is not a pull mirror of $url" >&2
                              continue
                            fi
                            ;;
                          404)
                            # The migrate call clones synchronously, so it gets a longer cap.
                            if ! fj --fail-with-body --max-time 1800 -X POST "$api/repos/migrate" -d "$(jq -n \
                              --arg url "$url" \
                              --arg owner "$owner" --arg name "$name" --arg every ${lib.escapeShellArg mirrorCfg.interval} \
                              '{clone_addr: $url, repo_owner: $owner, repo_name: $name, mirror: true,
                                mirror_interval: $every, lfs: true, private: true, service: "git"}')" >"$err" 2>&1; then
                              echo "failed to mirror $owner/$name: $(cat "$err")" >&2
                              failed=1
                              continue
                            fi
                            echo "mirroring $owner/$name"
                            ;;
                          *)
                            echo "$api/repos/$owner/$name: HTTP $code" >&2
                            failed=1
                            continue
                            ;;
                        esac
                        # Every run, so a failed earlier attempt gets repaired: backups only,
                        # a runner must never execute a mirror's workflows.
                        if ! fj --fail-with-body -X PATCH "$api/repos/$owner/$name" \
                          -d '{"has_actions": false}' >"$err" 2>&1; then
                          echo "failed to disable Actions on $owner/$name: $(cat "$err")" >&2
                          failed=1
                        fi
                      done <<<"$names"
                      # A short page is the last one.
                      [ "$(jq length <<<"$repos")" -eq 100 ] || break
                      page=$((page + 1))
                    done
                  done
                  exit "$failed"
                '';
              };

              timers.forgejo-github-mirrors = lib.mkIf hasMirrors {
                wantedBy = [ "timers.target" ];
                timerConfig = {
                  OnBootSec = "5min";
                  OnCalendar = "daily";
                  RandomizedDelaySec = "1h";
                };
              };
            };

            networking.firewall.allowedTCPPorts = [ cfg.port ] ++ lib.optional cfg.ssh.enable cfg.ssh.port;
          };

        bindMounts = {
          "/var/lib/postgresql" = {
            hostPath = "${cfg.hostDataDir}/postgresql";
            isReadOnly = false;
          };
          "/var/lib/forgejo" = {
            hostPath = cfg.hostDataDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs hasAdmin {
          ${adminPasswordPath} = {
            hostPath = cfg.admin.passwordFile;
            isReadOnly = true;
          };
        }
        // lib.optionalAttrs hasOidc {
          ${oidcSecretPath} = {
            hostPath = cfg.oidc.clientSecretFile;
            isReadOnly = true;
          };
        };
      })
      {
        my.backup.items = {
          forgejo-db = {
            tier = "secure";
            postgres = [ { machine = "forgejo"; } ];
          };
          forgejo-data = {
            tier = "secure";
            paths = [ cfg.hostDataDir ];
            exclude = [
              "${cfg.hostDataDir}/postgresql"
              "${cfg.hostDataDir}/log"
              "${cfg.hostDataDir}/data/tmp"
            ];
          };
        };
      }
    ]
  );
}
