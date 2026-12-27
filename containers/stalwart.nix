{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.stalwart;
  inherit (self.lib) mkContainer;
  tlsOpts = import ../lib/tls-options.nix { inherit lib; };

  # The single domain all personas live on.
  defaultDomain = "kleinbem.dev";

  hasRelay = cfg.relaySecretFile != null;
  hasAdmin = cfg.adminPasswordFile != null;
  hasAcme = cfg.acmeCloudflareTokenFile != null;
  hasAccounts = cfg.accounts != { };

  # Account secrets reach the container as bind mounts, then the service via
  # LoadCredential, since the sops files are root-only.
  # Per-account host files: the password, and optionally the primary address
  # (kept out of the image so it stays private).
  accountFiles =
    a: { secret = a.secretFile; } // lib.optionalAttrs (a.emailFile != null) { email = a.emailFile; };
  accountPath = name: kind: "/run/secrets/stalwart-account-${name}-${kind}";
  accountCredential = name: kind: "account_${name}_${kind}";
  accountMacro =
    name: kind: "%{file:/run/credentials/stalwart.service/${accountCredential name kind}}%";
  forAccountFiles =
    f:
    lib.listToAttrs (
      lib.concatLists (
        lib.mapAttrsToList (
          name: a: lib.mapAttrsToList (kind: hostPath: f name kind hostPath) (accountFiles a)
        ) cfg.accounts
      )
    );
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.stalwart = {
    enable = lib.mkEnableOption "Stalwart Mail Server Container";
    ip = lib.mkOption {
      type = lib.types.str;
      description = "Container IP on the cbr0 bridge.";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      description = "Host directory bind-mounted to /var/lib/stalwart.";
    };
    domain = lib.mkOption {
      type = lib.types.str;
      default = defaultDomain;
      description = "Mail domain (MX target).";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "1G";
    };
    # Outbound relay credentials. HOST path (bind-mounted into the
    # container at /run/secrets/stalwart-relay). Point at a sops-nix
    # template so the host carries no plaintext.
    relaySecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Host path to a file containing SMTP relay credentials for
        outbound mail (KEY=VALUE lines: USERNAME=… / PASSWORD=…).
        null (default) = no relay, Stalwart sends directly (fine for
        mesh-internal persona↔persona mail; external delivery from a
        residential IP will be spam-filtered — see
        nix-config/docs/PHASE1_STALWART_STATUS.md).
      '';
    };
    adminPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Host path to a file holding the fallback-admin secret (a
        `mkpasswd -m sha-512` hash, or plaintext). Bind-mounted in and
        loaded via systemd LoadCredential. null = no fallback admin
        configured (you then rely on an account created out-of-band).
      '';
    };
    acmeCloudflareTokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Host path to a file holding a Cloudflare API token (Zone:Read + DNS:Edit)
        for ACME DNS-01 TLS certificates on `mail.<domain>`. Bind-mounted in and
        loaded via systemd LoadCredential. null keeps Stalwart's self-signed cert.
      '';
    };
    accounts = lib.mkOption {
      default = { };
      description = ''
        Mail accounts, keyed by login name. Non-empty switches Stalwart to a
        `memory` directory built from this set: accounts are read-only in the
        webadmin, and mail data stays keyed by login name across changes.
        Empty keeps the internal directory managed through the API.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            emails = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Addresses written into the config. The first is primary unless
                emailFile is set; the rest are aliases.
              '';
            };
            emailFile = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Host path to a file holding the primary address, without a
                trailing newline. Read at startup, so the address stays out of
                the image and the Nix store.
              '';
            };
            description = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            admin = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Give the account Stalwart's admin role.";
            };
            secretFile = lib.mkOption {
              type = lib.types.str;
              description = ''
                Host path to the account password: a `mkpasswd -m sha-512` hash
                or plaintext, without a trailing newline (read verbatim).
              '';
            };
          };
        }
      );
    };
  }
  // tlsOpts;

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "stalwart";
        inherit cfg;
        innerConfig = {
          services.stalwart = {
            enable = true;

            # Required (no module default). "26.05" ⇒ modern identity: data
            # dir /var/lib/stalwart, journal tracer, user/group `stalwart` —
            # matches the bind mount below. Do NOT lower this after first
            # start (it's a data-compat marker, like system.stateVersion).
            stateVersion = "26.05";

            # Human fallback administrator and optional ACME DNS-01 token, loaded
            # via LoadCredential and referenced by %{file:...}% macros.
            credentials =
              lib.optionalAttrs hasAdmin {
                admin_secret = "/run/secrets/stalwart-admin-secret";
              }
              // lib.optionalAttrs hasAcme {
                acme_cloudflare_token = "/run/secrets/stalwart-acme-cloudflare-token";
              }
              // forAccountFiles (
                name: kind: _:
                lib.nameValuePair (accountCredential name kind) (accountPath name kind)
              );

            settings = {
              server.hostname = "mail.${cfg.domain}";

              # STARTTLS on 25/587/143 plus implicit TLS IMAPS on 993; uses the
              # ACME DNS-01 certificate when acmeCloudflareTokenFile is set, or
              # Stalwart's self-signed fallback otherwise.
              server.listener = {
                smtp = {
                  bind = [ "[::]:25" ];
                  protocol = "smtp";
                };
                submission = {
                  bind = [ "[::]:587" ];
                  protocol = "smtp";
                };
                imap = {
                  bind = [ "[::]:143" ];
                  protocol = "imap";
                };
                imaptls = {
                  bind = [ "[::]:993" ];
                  protocol = "imap";
                  tls.implicit = true;
                };
                # HTTP surface: JMAP + the webadmin UI (module wires
                # webadmin.resource automatically when an http listener
                # exists). Reached directly on the container IP — not
                # Caddy-proxied.
                http = {
                  bind = [ "[::]:8080" ];
                  protocol = "http";
                };
              };

              # Confine SMTP AUTH to PLAIN and only after STARTTLS (is_tls),
              # blocking both plaintext passwords and unencrypted bearer auth.
              session.auth.mechanisms = [
                {
                  "if" = "is_tls";
                  "then" = "'[plain]'";
                }
                { "else" = "'[]'"; }
              ];

              authentication.fallback-admin = lib.mkIf hasAdmin {
                user = "admin";
                secret = "%{file:/run/credentials/stalwart.service/admin_secret}%";
              };
            }
            // lib.optionalAttrs hasAcme {
              acme.letsencrypt = {
                directory = "https://acme-v02.api.letsencrypt.org/directory";
                contact = [ "mailto:postmaster@${cfg.domain}" ];
                challenge = "dns-01";
                provider = "cloudflare";
                secret = "%{file:/run/credentials/stalwart.service/acme_cloudflare_token}%";
                domains = [ "mail.${cfg.domain}" ];
                default = true;
              };
            }
            // lib.optionalAttrs hasAccounts {
              directory.declared = {
                type = "memory";
                principals = lib.mapAttrsToList (
                  name: a:
                  {
                    inherit name;
                    class = if a.admin then "admin" else "individual";
                    email = lib.optional (a.emailFile != null) (accountMacro name "email") ++ a.emails;
                    secret = accountMacro name "secret";
                  }
                  // lib.optionalAttrs (a.description != null) { inherit (a) description; }
                ) cfg.accounts;
              };
              storage.directory = "declared";
            }
            // lib.optionalAttrs hasRelay {
              # Outbound smart host for remote domains; local domains keep
              # Stalwart's default local delivery. Keys as parsed by 0.15's
              # parse_route (`address`, not `host`).
              queue = {
                strategy.route = [
                  {
                    "if" = "is_local_domain('*', rcpt_domain)";
                    "then" = "'local'";
                  }
                  { "else" = "'relay'"; }
                ];
                # Credentials go to the relay, so no plaintext fallback and no
                # retry with invalid certs (the default strategy's 'invalid-tls').
                strategy.tls = "'relay-tls'";
                tls.relay-tls = {
                  starttls = "require";
                  allow-invalid-certs = false;
                };
                route.relay = {
                  type = "relay";
                  address = "email-smtp.eu-central-1.amazonaws.com";
                  port = 587;
                  protocol = "smtp";
                  tls.implicit = false;
                  # USERNAME/PASSWORD come from relaySecretFile via EnvironmentFile.
                  auth.username = "%{env:USERNAME}%";
                  auth.secret = "%{env:PASSWORD}%";
                };
              };
            };
          };

          systemd.services.stalwart.serviceConfig.EnvironmentFile =
            lib.mkIf hasRelay "/run/secrets/stalwart-relay";

          networking.firewall.allowedTCPPorts = [
            25
            143
            587
            993
            8080
          ];
        };

        bindMounts = {
          "/var/lib/stalwart" = {
            hostPath = cfg.hostDataDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs hasAdmin {
          "/run/secrets/stalwart-admin-secret" = {
            hostPath = cfg.adminPasswordFile;
            isReadOnly = true;
          };
        }
        // lib.optionalAttrs hasAcme {
          "/run/secrets/stalwart-acme-cloudflare-token" = {
            hostPath = cfg.acmeCloudflareTokenFile;
            isReadOnly = true;
          };
        }
        // forAccountFiles (
          name: kind: hostPath:
          lib.nameValuePair (accountPath name kind) {
            inherit hostPath;
            isReadOnly = true;
          }
        )
        // lib.optionalAttrs hasRelay {
          "/run/secrets/stalwart-relay" = {
            hostPath = cfg.relaySecretFile;
            isReadOnly = true;
          };
        };
      })
      {
        # Logins go into bind paths, LoadCredential IDs and %{file:}% macros,
        # and Stalwart lowercases them, so keep them to a safe lowercase set.
        assertions =
          lib.mapAttrsToList (name: _: {
            assertion = builtins.match "[a-z0-9._-]+" name != null;
            message = "my.containers.stalwart.accounts: login '${name}' must match [a-z0-9._-]+.";
          }) cfg.accounts
          ++ lib.mapAttrsToList (name: a: {
            assertion = a.emailFile != null || a.emails != [ ];
            message = "my.containers.stalwart.accounts.${name}: set emailFile or emails.";
          }) cfg.accounts
          ++ [
            {
              # Stalwart checks the fallback admin first and never falls through.
              assertion = !(hasAdmin && cfg.accounts ? admin);
              message = "my.containers.stalwart.accounts: login 'admin' collides with the fallback admin; pick another login.";
            }
          ];
      }
      {
        my.backup.items.stalwart = {
          tier = "secure";
          paths = [ cfg.hostDataDir ];
        };
      }
    ]
  );
}
