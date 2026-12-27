{
  config,
  lib,
  ...
}:
let
  inherit (lib) types mkOption;

  tiers = [
    "secure"
    "bulk"
  ];

  postgresType = types.submodule {
    options = {
      machine = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "nspawn machine (`machinectl list`) Postgres runs in; null = this host.";
      };
      podman = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Name of the podman container running Postgres (inside `machine`, if set); null = native Postgres.";
      };
      user = mkOption {
        type = types.str;
        default = "postgres";
        description = "Postgres superuser to dump as (system user for native, -U role for podman).";
      };
    };
  };

  itemType = types.submodule {
    options = {
      tier = mkOption {
        type = types.enum tiers;
        description = "secure = small/critical, age-encrypted bundle; bulk = restic.";
      };
      paths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Absolute paths backed up as-is.";
      };
      exclude = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "/var/lib/vaultwarden/db.sqlite3*" ];
        description = "Absolute glob patterns excluded from `paths`.";
      };
      sqlite = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "SQLite DB files copied consistently via `.backup` (exclude the live files from `paths`).";
      };
      postgres = mkOption {
        type = types.listOf postgresType;
        default = [ ];
        description = "Postgres clusters dumped with pg_dumpall.";
      };
      command = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Escape hatch: shell command whose stdout is stored as <item>/command.dump.";
      };
      stopUnits = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "container@music-assistant.service" ];
        description = "Units stopped while this item dumps, for apps that hold their database locked (SQLite `locking_mode=exclusive`). Only the ones that were running are started again.";
      };
    };
  };

  destinationType = types.submodule {
    options = {
      remote = mkOption {
        type = types.str;
        example = "r2:kleinbem-backup";
        description = "rclone remote + base path; tiers land under <remote>/secure/<host> and <remote>/restic/<host>.";
      };
      rcloneConfigFile = mkOption {
        type = types.str;
        description = "Path to the rclone config defining the remote (e.g. a sops secret path).";
      };
      tiers = mkOption {
        type = types.listOf (types.enum tiers);
        default = tiers;
      };
      required = mkOption {
        type = types.bool;
        default = true;
        description = "Secure tier: a failed upload here fails the run (false = warn + notify only).";
      };
      pruneSecureAfterDays = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Delete secure bundles older than this from the destination after each upload. Leave null where the bucket itself expires them (and core-pi-style locked buckets can't delete anyway).";
      };
      resticExtraOptions = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "restic `-o` options for this destination's repo (e.g. rclone.args tuning).";
      };
    };
  };

in
{
  options.my.backup = {
    enable = lib.mkEnableOption "host backups (units for the registered my.backup.items)";

    warnIfDisabled = mkOption {
      type = types.bool;
      default = true;
      description = "Emit an eval warning when services registered backup items but my.backup.enable is false.";
    };

    hostName = mkOption {
      type = types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Per-host path component in every destination.";
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/backup";
    };

    items = mkOption {
      type = types.attrsOf itemType;
      default = { };
      description = "What to back up. Mostly set by presets/modules for their own data.";
    };

    destinations = mkOption {
      type = types.attrsOf destinationType;
      default = { };
    };

    secure = {
      recipients = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "age recipients the secure bundle is encrypted to.";
      };
      agePlugins = mkOption {
        type = types.listOf types.package;
        default = [ ];
        description = ''
          Extra age plugins put on the secure unit's PATH. Plugin recipients
          (`age1<name>1…`) need the plugin binary even just to ENCRYPT — the
          hardware is only needed to decrypt. age-plugin-yubikey is added
          automatically for `age1yubikey1…` recipients; list others here.
        '';
      };
      schedule = mkOption {
        type = types.str;
        default = "*-*-* 02:30:00";
      };
    };

    bulk = {
      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "restic repository password file (shared by all bulk destinations).";
      };
      schedule = mkOption {
        type = types.str;
        default = "*-*-* 03:15:00";
      };
      pruneOpts = mkOption {
        type = types.listOf types.str;
        default = [
          "--keep-daily 7"
          "--keep-weekly 4"
          "--keep-monthly 12"
        ];
      };
      checkOpts = mkOption {
        type = types.listOf types.str;
        default = [ "--read-data-subset=1%" ];
        description = "restic check after each run (empty list disables).";
      };
    };

    notify.command = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Executable called as `<cmd> <high|default> <title> <message>` on failures/staleness. null = syslog only.";
    };

    heartbeat = {
      pingKeyFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File holding a healthchecks.io-style project ping key. When set,
          every job pings <baseUrl>/<key>/<host>-backup on success and
          …/fail on failure, with the job name as the body — an external
          dead-man's switch that still alerts when the host itself (and its
          local notify path) is dead.
        '';
      };
      baseUrl = mkOption {
        type = types.str;
        default = "https://hc-ping.com";
      };
    };

    jobs = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      description = "Backup jobs this host runs (secure, bulk-<dest>) — for external check provisioning; all of them ping the one check <hostName>-backup.";
    };

    freshness = {
      maxAgeHours = mkOption {
        type = types.ints.positive;
        default = 48;
      };
      schedule = mkOption {
        type = types.str;
        default = "*-*-* 08:00:00";
      };
    };
  };

}
