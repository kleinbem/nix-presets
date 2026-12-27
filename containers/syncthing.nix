{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.syncthing;
  inherit (self.lib) mkContainer;
  hasGuiPassword = cfg.guiPasswordFile != null;
in
{
  options.my.containers.syncthing = {
    enable = lib.mkEnableOption "Syncthing Native Container";
    ip = lib.mkOption {
      type = lib.types.str;
      default = "10.85.46.127/24";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "martin";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "512M";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/syncthing/config";
      description = "Host directory for Syncthing configuration persistence.";
    };
    secretsFile = lib.mkOption {
      # str, not path: a path value would copy the secret into the store.
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to a file containing environment secrets for Syncthing (e.g. STGUIADDRESS).";
    };
    guiPasswordFile = lib.mkOption {
      # str, not path: a path value would copy the secret into the store.
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Host path to a file containing the plaintext GUI password for Syncthing.
        Loaded into syncthing-init via systemd LoadCredential. When null, the GUI
        binds to 127.0.0.1:8384 and TCP 8384 stays closed on the firewall.
      '';
    };
    vaults = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Map of container paths to host paths for shared folders.";
    };
  };

  config = lib.mkIf cfg.enable (mkContainer {
    inherit config;
    name = "syncthing";
    cfg = cfg // {
      privateUsers = "no";
    };
    # Bind-mounts to /run/secrets/syncthing.env, matching this preset's
    # own naming — see factory.nix's secretsFile doc comment.
    inherit (cfg) secretsFile;

    innerConfig = _: {
      services.syncthing = {
        enable = true;
        inherit (cfg) user;
        group = "users";
        dataDir = "/home/${cfg.user}"; # Use home as base for dynamic vaults
        configDir = "/home/${cfg.user}/.config/syncthing";
        guiAddress = if hasGuiPassword then "0.0.0.0:8384" else "127.0.0.1:8384";
        guiPasswordFile = lib.mkIf hasGuiPassword "/run/credentials/syncthing-init.service/gui_password";
        overrideDevices = false;
        overrideFolders = false;
        settings.gui = {
          insecureSkipHostcheck = true;
          user = lib.mkIf hasGuiPassword cfg.user;
        };
      };

      # Load secrets if provided
      systemd.services.syncthing.serviceConfig.EnvironmentFile = lib.mkIf (
        cfg.secretsFile != null
      ) "/run/secrets/syncthing.env";

      # Deliver the root-only host secret to syncthing-init (which runs as cfg.user).
      systemd.services.syncthing-init.serviceConfig.LoadCredential = lib.mkIf hasGuiPassword [
        "gui_password:/run/secrets/syncthing-gui-password"
      ];

      # Open firewall for Syncthing (GUI port 8384 only when GUI auth is configured)
      networking.firewall = {
        allowedTCPPorts = lib.optional hasGuiPassword 8384 ++ [ 22000 ];
        allowedUDPPorts = [
          22000
          21027
        ];
      };

      # Ensure the user exists inside the container with the same UID/GID
      users.users.${cfg.user} = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = [ "users" ];
      };
    };

    bindMounts =
      lib.mapAttrs (_name: hostPath: {
        inherit hostPath;
        isReadOnly = false;
      }) cfg.vaults
      // {
        # Persist configuration. mkContainer's tmpfiles rule creates
        # hostDataDir as 1000:100, matching the container's uid=1000 user.
        "/home/${cfg.user}/.config/syncthing" = {
          hostPath = cfg.hostDataDir;
          isReadOnly = false;
        };
      }
      // lib.optionalAttrs hasGuiPassword {
        "/run/secrets/syncthing-gui-password" = {
          hostPath = cfg.guiPasswordFile;
          isReadOnly = true;
        };
      };
  });
}
