# tls-options.nix — Reusable TLS option submodule for container presets.
# Import this in any container module that supports mTLS sidecar.
{ lib }:
{
  tls = {
    enable = lib.mkEnableOption "mTLS sidecar proxy for this container";
    # Where nix-config's pki.nix issues the certificates.
    pkiDir = lib.mkOption {
      type = lib.types.str;
      default = "/nix/persist/pki/internal";
      description = "Host directory holding ca.crt and certs/<name>.{crt,key}, bind-mounted read-only into the container.";
    };
    serverPort = lib.mkOption {
      type = lib.types.int;
      default = 0;
      description = "The plain-HTTP service port to wrap with TLS (0 = no inbound sidecar).";
    };
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "agent-team" ];
      description = ''
        Containers allowed to call the inbound listener, matched on the client
        certificate's first DNS SAN. A valid internal-CA certificate with another
        name gets a 403; no or an untrusted certificate fails the TLS handshake.
        Empty accepts any certificate from the internal CA. Needs serverPort > 0.
      '';
    };
    upstreams = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Logical name of the upstream service (e.g., 'ollama').";
            };
            target = lib.mkOption {
              type = lib.types.str;
              description = "IP of the upstream container.";
            };
            port = lib.mkOption {
              type = lib.types.int;
              default = 443;
              description = "Port on the upstream (usually 443 for mTLS).";
            };
          };
        }
      );
      default = [ ];
      description = "List of upstream containers to connect to via mTLS.";
    };
    airlock = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Strictly block all internet egress from this container.";
    };
    whitelistDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "List of domains to dynamically whitelist for this container's airlock.";
    };
  };
}
