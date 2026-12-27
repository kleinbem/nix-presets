{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.containers.roundcube;
  inherit (self.lib) mkContainer;
  tlsOpts = import ../lib/tls-options.nix { inherit lib; };
in
{
  imports = [ ../nixosModules/backup-engine ];

  options.my.containers.roundcube = {
    enable = lib.mkEnableOption "Roundcube webmail container";
    ip = lib.mkOption {
      type = lib.types.str;
      description = "Container IP on the cbr0 bridge.";
    };
    hostDataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/images/roundcube";
      description = "Host directory holding the Roundcube state and its PostgreSQL database.";
    };
    domain = lib.mkOption {
      type = lib.types.str;
      example = "webmail.example.com";
      description = "Hostname the reverse proxy forwards to the container.";
    };
    mailHost = lib.mkOption {
      type = lib.types.str;
      example = "mail.example.com";
      description = ''
        IMAP (143) and submission (587) server, reached with STARTTLS. With
        verifyMailCert, this must match a name in the server's certificate.
      '';
    };
    mailHostIp = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "10.85.47.14";
      description = ''
        Optional IP address to map `mailHost` to in the container's `/etc/hosts`.
        Use when `mailHost` is a hostname for TLS verification that should stay
        on the local bridge instead of resolving through public DNS.
      '';
    };
    mailDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "example.com";
      description = ''
        Domain for the default identity of a new user (`<login>@<domain>`).
        null lets Roundcube use the IMAP host, which gives an address like
        `login@10.0.0.5` when mailHost is an IP.
      '';
    };
    verifyMailCert = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Verify the mail server's TLS certificate. Set false only for a server with
        a self-signed certificate; user passwords travel on this connection.
      '';
    };
    memoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "512M";
    };
  }
  // tlsOpts;

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (mkContainer {
        inherit config;
        name = "roundcube";
        inherit cfg;
        # Separate subdirectories: systemd chowns StateDirectory recursively, which
        # would take the database over if it lived inside /var/lib/roundcube.
        subDirs = [
          "postgresql"
          "roundcube"
        ];
        innerConfig = {
          services = {
            # Major pinned: an unpinned default changes under a nixpkgs bump
            # and Postgres then refuses to start on the existing datadir.
            postgresql.package = pkgs.postgresql_17;

            roundcube = {
              enable = true;
              hostName = cfg.domain;
              plugins = [
                "archive"
                "zipdownload"
              ];
              extraConfig =
                let
                  phpStr = s: "'${lib.replaceStrings [ "\\" "'" ] [ "\\\\" "\\'" ] s}'";
                  skipVerify = lib.optionalString (!cfg.verifyMailCert) ''
                    $mail_tls = ['ssl' => ['verify_peer' => false, 'verify_peer_name' => false]];
                    $config['imap_conn_options'] = $mail_tls;
                    $config['smtp_conn_options'] = $mail_tls;
                  '';
                in
                ''
                  $config['imap_host'] = ${phpStr "tls://${cfg.mailHost}:143"};
                  $config['smtp_host'] = ${phpStr "tls://${cfg.mailHost}:587"};
                  $config['smtp_user'] = '%u';
                  $config['smtp_pass'] = '%p';
                  ${lib.optionalString (cfg.mailDomain != null) "$config['mail_domain'] = ${phpStr cfg.mailDomain};"}
                  # TLS ends at the reverse proxy; keep generated URLs and cookies on https.
                  $config['use_https'] = true;
                  ${skipVerify}
                '';
            };

            # The reverse proxy terminates TLS, so nginx serves plain HTTP.
            nginx.virtualHosts.${cfg.domain} = {
              forceSSL = false;
              enableACME = false;
            };
          };

          networking.hosts = lib.mkIf (cfg.mailHostIp != null) {
            ${cfg.mailHostIp} = [ cfg.mailHost ];
          };
          networking.firewall.allowedTCPPorts = [ 80 ];
        };

        bindMounts = {
          "/var/lib/postgresql" = {
            hostPath = "${cfg.hostDataDir}/postgresql";
            isReadOnly = false;
          };
          "/var/lib/roundcube" = {
            hostPath = "${cfg.hostDataDir}/roundcube";
            isReadOnly = false;
          };
        };
      })
      {
        my.backup.items = {
          roundcube-db = {
            tier = "secure";
            postgres = [ { machine = "roundcube"; } ];
          };
          roundcube-data = {
            tier = "secure";
            paths = [ "${cfg.hostDataDir}/roundcube" ];
          };
        };
      }
    ]
  );
}
