{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.attic-push;
in
{
  options.my.attic-push = {
    enable = lib.mkEnableOption "Automatically push locally built derivations to Attic (post-build-hook)";

    tokenFile = lib.mkOption {
      type = lib.types.str;
      description = "Path to the secret file containing the Attic push token";
    };
  };

  config = lib.mkIf cfg.enable {
    # Systemd oneshot to ensure the root user is authenticated with Attic
    # since the post-build-hook runs as root.
    systemd.services.attic-login = {
      description = "Authenticate Attic client for root (for post-build-hook)";
      wantedBy = [ "multi-user.target" ];
      # Run after sops-nix has decrypted the secrets
      after = [ "sops-nix.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        umask 077
        ${pkgs.coreutils}/bin/mkdir -p /root/.config/attic
        # Write config.toml directly so the push token never appears in process argv.
        token=$(${pkgs.coreutils}/bin/tr -d '[:space:]' < ${lib.escapeShellArg cfg.tokenFile})
        if [ -z "$token" ]; then
          printf 'attic-login: empty token in %s\n' ${lib.escapeShellArg cfg.tokenFile} >&2
          exit 1
        fi
        token=''${token//\\/\\\\}
        token=''${token//\"/\\\"}
        tmp=$(${pkgs.coreutils}/bin/mktemp /root/.config/attic/config.toml.XXXXXX)
        trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
        printf 'default-server = "kleinbem"\n\n[servers.kleinbem]\nendpoint = "https://cache.kleinbem.dev/"\ntoken = "%s"\n' "$token" > "$tmp"
        ${pkgs.coreutils}/bin/chmod 600 "$tmp"
        ${pkgs.coreutils}/bin/mv -f "$tmp" /root/.config/attic/config.toml
      '';
    };

    # The actual hook script
    environment.etc."nix/upload-to-cache.sh" = {
      mode = "0755";
      text = ''
        #!/bin/sh
        set -eu
        set -f # disable globbing
        export IFS=' '

        # Output is sent to the nix-daemon log (journalctl -u nix-daemon)
        echo "Pushing paths to Attic: $OUT_PATHS"

        # --no-closure: push only what this build produced. Otherwise attic pushes
        # the deps too, and its filter only skips cache.nixos.org, so cachix paths
        # leak in. Locally built deps were pushed at their own build step.
        export HOME=/root
        # Best effort: Nix fails the build when this hook fails, and a cache
        # problem (a rotated token, the cache being down) must not stop builds.
        ${pkgs.attic-client}/bin/attic push --no-closure system $OUT_PATHS \
          || echo "Attic push failed; the build continues without caching these paths" >&2
      '';
    };

    # Configure the Nix daemon to use the hook
    nix.settings.post-build-hook = "/etc/nix/upload-to-cache.sh";
  };
}
