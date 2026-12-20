{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.photo-frame;
  inherit (self.lib) mkContainer;
  # Where the host's photoDir appears inside the container.
  photoPath = "/var/lib/photos";
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.photo-frame = {
    enable = lib.mkEnableOption "photo-frame container for wall panels";
    ip = lib.mkOption { type = lib.types.str; };
    photoDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/photos";
      description = ''
        Host folder with the photos, mounted read-only. Files must be
        world-readable: the service runs as a DynamicUser.
      '';
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8099;
    };
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.0.0.0/24" ];
      description = ''
        IPv4 addresses or CIDRs allowed to fetch photos, e.g. the LAN the
        panels are on. Empty accepts any client that can reach the container.
      '';
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "640M";
    };
    # The server only answers requests, so it gets no way out but its own
    # bridge, inside (airlock) and on the host (restrictLan).
    tls.airlock = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Drop the container's outbound traffic except to its own /24.";
    };
  }
  # It needs nothing from the host, not even over the bridge.
  // lib.recursiveUpdate (self.inputs.nix-gantry.lib.egressOptions { inherit lib; }) {
    egress.allowGateway.default = false;
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "photo-frame";
        inherit cfg;
        innerConfig = {
          imports = [ ../nixosModules/photo-frame ];
          my.services.photo-frame = {
            enable = true;
            photoDir = photoPath;
            inherit (cfg) port;
            backup = false;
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
        bindMounts.${photoPath} = {
          hostPath = cfg.photoDir;
          isReadOnly = true;
        };
      })
      {
        my.backup.items.photo-frame = {
          tier = "bulk";
          paths = [ cfg.photoDir ];
        };
      }
    ]
  );
}
