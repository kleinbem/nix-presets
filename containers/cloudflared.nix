{ self }:
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.containers.cloudflared;
  inherit (self.lib) mkContainer;
  # Fixed path the credentials are bind-mounted to inside the container (the
  # host attr holds a sops-nix path, resolved on the deploying host).
  credentialsPath = "/run/secrets/cloudflared-credentials.json";
  containerIp = lib.head (lib.splitString "/" cfg.ip);
in
{
  options.my.containers.cloudflared = {
    enable = lib.mkEnableOption "Cloudflare tunnel container";
    ip = lib.mkOption { type = lib.types.str; };
    tunnel = lib.mkOption {
      type = lib.types.str;
      example = "core-pi";
      description = "Tunnel name or UUID, as in the credentials file.";
    };
    # Host path, bind-mounted; never in the container closure.
    credentialsFile = lib.mkOption {
      type = lib.types.str;
      description = "The tunnel's credentials JSON on the host.";
    };
    ingress = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "app.example.com" = "https://10.85.48.3:443";
      };
      description = "Hostname to origin service URL.";
    };
    default = lib.mkOption {
      type = lib.types.str;
      default = "http_status:404";
      description = "Answer for a hostname not in `ingress`.";
    };
    noTLSVerify = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Skip the origin's certificate check, e.g. for an internal CA cloudflared doesn't trust.";
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "256M";
    };
  }
  # Internet-facing: with restrictLan (the default) it may reach the internet
  # and the containers on its bridge, not the LAN, the mesh or the host itself.
  // self.inputs.nix-gantry.lib.egressOptions { inherit lib; };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # nix-gantry's egress table filters routed traffic only; connections to
      # the host's own addresses go through input, so drop those here.
      (lib.mkIf cfg.egress.restrictLan {
        networking.nftables.tables.zt-cloudflared-host = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter; policy accept;
              ip saddr ${containerIp} ct state { established, related } accept
              ip saddr ${containerIp} limit rate 6/minute log prefix "zt-cloudflared-host drop: "
              ip saddr ${containerIp} drop
            }
          '';
        };
      })
      (mkContainer {
        inherit config;
        name = "cloudflared";
        inherit cfg;
        innerConfig = {
          services.cloudflared = {
            enable = true;
            tunnels.${cfg.tunnel} = {
              credentialsFile = credentialsPath;
              originRequest.noTLSVerify = cfg.noTLSVerify;
              inherit (cfg) ingress default;
            };
          };

          systemd.services."cloudflared-tunnel-${cfg.tunnel}".serviceConfig = {
            CapabilityBoundingSet = "";
            DevicePolicy = "closed";
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            NoNewPrivileges = true;
            PrivateDevices = true;
            PrivateTmp = true;
            ProtectClock = true;
            ProtectControlGroups = true;
            ProtectHome = true;
            ProtectHostname = true;
            ProtectKernelLogs = true;
            ProtectKernelModules = true;
            ProtectKernelTunables = true;
            ProtectProc = "invisible";
            ProtectSystem = "strict";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [
              "@system-service"
              "~@privileged"
            ];
          };
        };
        bindMounts.${credentialsPath} = {
          hostPath = cfg.credentialsFile;
          isReadOnly = true;
        };
      })
    ]
  );
}
