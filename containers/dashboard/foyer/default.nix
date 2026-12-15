{ self, inputs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.containers.dashboard;

  foyerPkg = inputs.foyer.packages.${pkgs.system}.default;

  hasConfigFile = cfg.configFile != null;
  hasFeedDir = cfg.feedDir != null;
  configDir = "/run/foyer";
  feedDir = "/run/foyer-feed";
in
{
  imports = [ (import ../options.nix { inherit lib; }) ];

  # A bind mount, not baked in: container-factory builds the container once
  # for all hosts (ADR-002), so the fleet's service list must come from the host.
  options.my.containers.dashboard = {
    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path (on the deploying host) to Foyer's `config.json` (hosts, services,
        Gatus URL; see the Foyer README), bind-mounted read-only and served as
        `/config.json`. null serves the package's empty default.
      '';
    };
    feedDir = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/foyer-feed";
      description = ''
        Directory (on the deploying host) of JSON files that something on the
        host regenerates, bind-mounted read-only and served under `/feed/`.
        With an `attention.json` in it, `"attentionUrl": "/feed/attention.json"`
        in `config.json` fills Foyer's "Needs attention" panel. The directory
        must exist before the container starts.
      '';
    };
    # Same-origin, because Gatus sends no CORS headers and the browser would
    # block a direct call. Baked into the closure: set it where it is built.
    gatusUrl = lib.mkOption {
      # Caddy rejects an upstream with a path, a trailing slash included.
      type = lib.types.nullOr (lib.types.strMatching "https?://[^/]+");
      default = null;
      example = "http://10.85.48.140:8080";
      description = ''
        Gatus base URL (scheme, host and port, no path). Its endpoint statuses are proxied at
        `/api/v1/endpoints/statuses`, so `"gatusUrl": "/"` in `config.json`
        gives Foyer live health.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    self.lib.mkContainer {
      inherit config;
      name = "dashboard-foyer";
      inherit cfg;
      innerConfig = {
        # Caddy recipe (SPA fallback, /config.json, /feed/, Gatus proxy): Foyer's own module.
        imports = [ inputs.foyer.nixosModules.default ];

        services.foyer = {
          enable = true;
          package = foyerPkg;
          virtualHost = ":8082";
          configFile = if hasConfigFile then "${configDir}/config.json" else null;
          feedDir = if hasFeedDir then feedDir else null;
          inherit (cfg) gatusUrl;
        };

        networking.firewall.allowedTCPPorts = [ 8082 ];
      };

      bindMounts =
        lib.optionalAttrs hasConfigFile {
          "${configDir}/config.json" = {
            hostPath = "${cfg.configFile}";
            isReadOnly = true;
          };
        }
        // lib.optionalAttrs hasFeedDir {
          ${feedDir} = {
            hostPath = "${cfg.feedDir}";
            isReadOnly = true;
          };
        };
    }
  );
}
