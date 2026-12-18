{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.node-red;
  inherit (self.lib) mkContainer;

  hasAdminHash = cfg.adminPasswordHashFile != null;
  # Fixed path the hash is bind-mounted to inside the container (the host attr
  # holds a sops-nix path, resolved on the deploying host).
  adminHashPath = "/run/secrets/node-red-admin-hash";
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.node-red = {
    enable = lib.mkEnableOption "Node-RED container";
    ip = lib.mkOption { type = lib.types.str; };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-red";
      description = "Host dir bind-mounted to /var/lib/node-red: flows, credentials, installed nodes.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 1880;
      description = "Editor and HTTP nodes port inside the container.";
    };
    adminUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "Editor login name; used once `adminPasswordHashFile` is set.";
    };
    # Host path, bind-mounted; never in the container closure.
    adminPasswordHashFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        File with the bcrypt hash for the editor login (`node-red admin
        hash-pw`). The editor has no login without it and its exec nodes run
        commands, so null keeps the port closed: the service runs, reachable
        only from inside the container.
      '';
    };
    withNpmAndGcc = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Put npm and GCC on Node-RED's PATH so the palette manager can install nodes.";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "1G";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "node-red";
        cfg = cfg // {
          # The inner tmpfiles `Z` rule hands the dir to the container's
          # node-red user, whose uid needn't match a host one.
          dataDirOwner = "root";
          dataDirGroup = "root";
        };
        innerConfig =
          { config, pkgs, ... }:
          {
            services.node-red = {
              enable = true;
              inherit (cfg) port withNpmAndGcc;
              openFirewall = hasAdminHash;
              configFile = pkgs.writeText "node-red-settings.js" ''
                const base = require("${config.services.node-red.package}/lib/node_modules/node-red/packages/node_modules/node-red/settings.js");
                ${lib.optionalString hasAdminHash ''
                  base.adminAuth = {
                    type: "credentials",
                    users: [{
                      username: ${builtins.toJSON cfg.adminUser},
                      password: require("fs").readFileSync(process.env.CREDENTIALS_DIRECTORY + "/admin-hash", "utf8").trim(),
                      permissions: "*",
                    }],
                  };
                ''}
                module.exports = base;
              '';
            };

            systemd = {
              # systemd reads the root-owned hash and hands it to the service,
              # so the file needs no owner the container's node-red uid matches.
              services.node-red.serviceConfig.LoadCredential = lib.mkIf hasAdminHash "admin-hash:${adminHashPath}";
              tmpfiles.rules = [ "Z /var/lib/node-red - node-red node-red - -" ];
            };
          };
        bindMounts = {
          "/var/lib/node-red" = {
            hostPath = cfg.hostDataDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs hasAdminHash {
          ${adminHashPath} = {
            hostPath = cfg.adminPasswordHashFile;
            isReadOnly = true;
          };
        };
      })
      {
        # Flows and the credentials key; installed nodes come back from
        # package.json.
        my.backup.items.node-red = {
          tier = "secure";
          paths = [ cfg.hostDataDir ];
          exclude = [ "${cfg.hostDataDir}/node_modules" ];
        };
      }
    ]
  );
}
