{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.n8n;
  inherit (self.lib) mkContainer;
  tlsOpts = import ../lib/tls-options.nix { inherit lib; };
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.n8n = {
    enable = lib.mkEnableOption "n8n Container";
    ip = lib.mkOption { type = lib.types.str; };
    hostDataDir = lib.mkOption { type = lib.types.str; };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "4G";
    };
    secretsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path on the host to a .env file containing N8N_ENCRYPTION_KEY and other secrets";
    };
    standaloneRunner = lib.mkOption {
      type = lib.types.bool;
      default = config.my.containers.standaloneRunner or false;
      description = "If true, the host does not evaluate the container's closure and expects it at /var/lib/machines/<name>/current";
    };
    noteDirs = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
    };
  }
  // tlsOpts;

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "n8n";
        inherit cfg;
        # Bind-mounts to /run/secrets/n8n.env — see factory.nix's secretsFile
        # doc comment.
        inherit (cfg) secretsFile;
        innerConfig = {
          services.n8n = {
            enable = true;
            openFirewall = true;
            environment = {
              N8N_LISTEN_ADDRESS = "0.0.0.0";
              N8N_PORT = "5678";
              N8N_PROTOCOL = "http";
              N8N_SECURE_COOKIE = "false";
              N8N_CORS_ALLOWED_ORIGINS = "*";
              OLLAMA_HOST = "http://localhost:11434";
              QDRANT_HOST = "http://localhost:6333";
            };
          };
          # Root instead of DynamicUser: systemd would move the bind-mounted
          # /var/lib/n8n to /var/lib/private and fail. The rest loosens the
          # module's sandbox to match. no-link: our bind-mount layout, not a bug.
          systemd.services.n8n.serviceConfig = {
            DynamicUser = lib.mkForce false;
            User = lib.mkForce "root";
            Group = lib.mkForce "root";
            CapabilityBoundingSet = lib.mkForce [
              "CAP_CHOWN"
              "CAP_FOWNER"
              "CAP_DAC_OVERRIDE"
              "CAP_SETUID"
              "CAP_SETGID"
            ];
            SystemCallFilter = lib.mkForce [
              "@system-service"
              "@privileged"
            ];
            NoNewPrivileges = lib.mkForce false;
            PrivateUsers = lib.mkForce false;
            ReadWritePaths = [ "/var/lib/n8n" ];
            EnvironmentFile = lib.optional (cfg.secretsFile != null) "/run/secrets/n8n.env";
          };
        };
        bindMounts = {
          "/var/lib/n8n" = {
            hostPath = cfg.hostDataDir;
            isReadOnly = false;
          };
        }
        // (lib.mapAttrs' (
          name: path:
          lib.nameValuePair "/mnt/ingest/${name}" {
            hostPath = path;
            isReadOnly = true;
          }
        ) cfg.noteDirs);
      })
      {
        my.backup.items.n8n = {
          tier = "secure";
          paths = [ cfg.hostDataDir ];
        };
      }
    ]
  );
}
