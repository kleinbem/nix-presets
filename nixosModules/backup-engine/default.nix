# Host-level backup. Presets declare what via `my.backup.items.<name>` (import
# this file by path so it dedups); where and with which keys is wired in
# nix-config/modules/nixos/backup.nix. `secure` = age-encrypted tarball per run,
# restorable with just age + tar; `bulk` = one restic repo per destination.
# Layout: <remote>/secure/<host>/ and <remote>/restic/<host>.
# Databases are dumped, never copied live: a datadir read is not a snapshot.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.backup;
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

  host = cfg.hostName;
  agePluginPkgs =
    lib.optional (lib.any (lib.hasPrefix "age1yubikey1") cfg.secure.recipients) pkgs.age-plugin-yubikey
    ++ cfg.secure.agePlugins;
  itemsOf = tier: lib.filterAttrs (_: i: i.tier == tier) cfg.items;
  secureItems = itemsOf "secure";
  bulkItems = itemsOf "bulk";
  destsFor = tier: lib.filterAttrs (_: d: builtins.elem tier d.tiers) cfg.destinations;
  secureDests = destsFor "secure";
  bulkDests = destsFor "bulk";
  hasSecure = secureItems != { } && secureDests != { };
  hasBulk = bulkItems != { } && bulkDests != { };

  allOf = attr: items: lib.concatLists (lib.mapAttrsToList (_: i: i.${attr}) items);
  esc = lib.escapeShellArg;

  notifyCmd =
    if cfg.notify.command != null then
      cfg.notify.command
    else
      toString (
        pkgs.writeShellScript "backup-notify-log" ''
          prio="$1"; title="$2"; shift 2
          ${pkgs.util-linux}/bin/logger -t backup -p "user.$([ "$prio" = high ] && echo err || echo notice)" "$title: $*"
        ''
      );

  pgCmd =
    pg:
    let
      run = "${pkgs.systemd}/bin/systemd-run --machine=${pg.machine} --pipe --wait --quiet --collect";
      podmanDump = "podman exec ${esc pg.podman} pg_dumpall -U ${esc pg.user}";
    in
    if pg.machine == null && pg.podman == null then
      "${pkgs.util-linux}/bin/runuser -u ${esc pg.user} -- ${config.services.postgresql.package}/bin/pg_dumpall"
    else if pg.machine == null then
      "/run/current-system/sw/bin/${podmanDump}"
    else if pg.podman == null then
      "${run} --uid=${esc pg.user} /run/current-system/sw/bin/pg_dumpall"
    else
      "${run} /run/current-system/sw/bin/${podmanDump}";

  pgLabel =
    pg:
    lib.concatStringsSep "-" (
      [ (if pg.machine == null then "host" else pg.machine) ]
      ++ lib.optional (pg.podman != null) pg.podman
    );

  # `<script> <outdir> [tag]` → <outdir>/<item>/{<sqlite basename>,postgres-*.sql,command.dump}
  # Each item dumps on its own: a failed one (a stopped container, a missing
  # mount) is left out and the script exits 1 after dumping all the others.
  systemctl = "${config.systemd.package}/bin/systemctl";

  dumpOutputs =
    item:
    map baseNameOf item.sqlite
    ++ map (pg: "postgres-${pgLabel pg}.sql") item.postgres
    ++ lib.optional (item.command != null) "command.dump";

  isPrivateTmpPath =
    p: p == "/tmp" || lib.hasPrefix "/tmp/" p || p == "/var/tmp" || lib.hasPrefix "/var/tmp/" p;

  globToRegex =
    pat:
    let
      escapeChar =
        c:
        if c == "*" then
          ".*"
        else if c == "?" then
          "."
        else if
          builtins.elem c [
            "."
            "+"
            "("
            ")"
            "["
            "]"
            "{"
            "}"
            "^"
            "$"
            "|"
            "\\"
          ]
        then
          "\\${c}"
        else
          c;
    in
    lib.concatStrings (map escapeChar (lib.stringToCharacters pat));

  excludeMatchesPath =
    pat: p: builtins.match "${globToRegex pat}(/.*)?" p != null || lib.hasPrefix "${p}/" pat;

  tierExcludeConflicts =
    tierItems:
    lib.concatLists (
      lib.mapAttrsToList (
        nameA: itemA:
        lib.concatLists (
          lib.mapAttrsToList (
            nameB: itemB:
            if nameA == nameB then
              [ ]
            else
              lib.concatLists (
                map (
                  p:
                  lib.concatMap (
                    e:
                    lib.optional (excludeMatchesPath e p) "${nameB} excludes '${e}' which hides ${nameA}'s path '${p}'"
                  ) itemB.exclude
                ) itemA.paths
              )
          ) tierItems
        )
      ) tierItems
    );

  recoverStoppedUnits =
    tag:
    pkgs.writeShellScript "backup-recover-stopped-${tag}" ''
      set -euo pipefail
      exec 9>/run/backup-dump.lock
      ${pkgs.util-linux}/bin/flock 9
      dir=${esc stateDir}/stopped/${esc tag}
      [ -d "$dir" ] || exit 0
      rc=0
      for f in "$dir"/*; do
        [ -f "$f" ] || continue
        case "$f" in
          *.tmp) continue ;;
        esac
        mapfile -t units < "$f"
        if [ "''${#units[@]}" -eq 0 ] || ${systemctl} start "''${units[@]}"; then
          ${pkgs.coreutils}/bin/rm -f "$f"
        else
          rc=1
        fi
      done
      exit "$rc"
    '';

  mkDumpScript =
    tier: items:
    pkgs.writeShellScript "backup-dump-${tier}" ''
      set -euo pipefail
      umask 077
      out="$1"
      tag="''${2:-${tier}}"
      rm -rf "$out"
      mkdir -p "$out"
      failed=0
      ${lib.concatStrings (
        lib.mapAttrsToList (name: item: ''
          set +e
          (
          set -e
          ${lib.optionalString (item.stopUnits != [ ]) ''
            # Every bulk destination dumps on its own timer: without the lock,
            # one job's restart retakes the app's lock while another dumps.
            exec 9>/run/backup-dump.lock
            ${pkgs.util-linux}/bin/flock 9
            state_dir=${esc stateDir}/stopped/"$tag"
            state_file="$state_dir"/${esc name}
            stopped=()
            # Preserve any units left stopped by a previously failed recovery.
            if [ -f "$state_file" ]; then
              mapfile -t stopped < "$state_file"
            fi
            to_stop=()
            for u in ${lib.escapeShellArgs item.stopUnits}; do
              if ${systemctl} is-active -q "$u"; then
                to_stop+=("$u")
                seen=0
                for s in "''${stopped[@]}"; do
                  if [ "$s" = "$u" ]; then
                    seen=1
                    break
                  fi
                done
                [ "$seen" -eq 1 ] || stopped+=("$u")
              fi
            done
            restart_stopped() {
              local trap_rc=$?
              if [ "''${#stopped[@]}" -gt 0 ]; then
                if ${systemctl} start "''${stopped[@]}"; then
                  ${pkgs.coreutils}/bin/rm -f "$state_file"
                else
                  [ "$trap_rc" -ne 0 ] || trap_rc=1
                fi
              fi
              exit "$trap_rc"
            }
            trap restart_stopped EXIT
            if [ "''${#to_stop[@]}" -gt 0 ]; then
              ${pkgs.coreutils}/bin/mkdir -p "$state_dir"
              printf '%s\n' "''${stopped[@]}" > "$state_file.tmp"
              ${pkgs.coreutils}/bin/mv -f "$state_file.tmp" "$state_file"
              ${systemctl} stop "''${to_stop[@]}"
            fi
          ''}
          mkdir -p "$out"/${esc name}
          ${lib.concatMapStrings (p: ''
            [ -f ${esc p} ] || { echo ${esc "ERROR: SQLite source ${p} is missing"} >&2; exit 1; }
            ${pkgs.sqlite}/bin/sqlite3 ${esc p} ".backup '$out/${name}/${baseNameOf p}'"
          '') item.sqlite}
          ${lib.concatMapStrings (pg: ''
            ${pgCmd pg} > "$out"/${esc name}/postgres-${pgLabel pg}.sql
            test -s "$out"/${esc name}/postgres-${pgLabel pg}.sql
          '') item.postgres}
          ${lib.optionalString (item.command != null) ''
            ( ${item.command} ) > "$out"/${esc name}/command.dump
            test -s "$out"/${esc name}/command.dump
          ''}
          )
          rc=$?
          set -e
          if [ "$rc" -ne 0 ]; then
            echo "ERROR: dump of ${name} failed (exit $rc); left out" >&2
            rm -rf "$out"/${esc name}
            failed=1
          fi
        '') items
      )}
      exit "$failed"
    '';

  inherit (cfg) stateDir;
  marker = job: "${stateDir}/${job}.last-success";
  touchMarker = job: "${pkgs.coreutils}/bin/touch ${marker job}";
  jobs =
    lib.optional hasSecure "secure"
    ++ lib.optionals hasBulk (map (d: "bulk-${d}") (lib.attrNames bulkDests));

  # Dead-man's switch: every job pings one check, <baseUrl>/<key>/<host>-backup,
  # on success and .../fail from the OnFailure unit; the body names the job for
  # the check's log. A success while another job is still failed sends nothing,
  # so one job can't report the host recovered. A failed ping never fails the backup.
  hb = cfg.heartbeat;
  heartbeat = pkgs.writeShellScript "backup-heartbeat" ''
    set -u
    # Jobs share the 03:15 schedule: serialize marker check and ping.
    exec 9>${stateDir}/.heartbeat.lock
    ${pkgs.util-linux}/bin/flock 9
    boot_id=$(${pkgs.coreutils}/bin/cat /proc/sys/kernel/random/boot_id)
    mono_cs=$(${pkgs.gawk}/bin/awk '{printf "%d", $1 * 100}' /proc/uptime)
    if [ "''${2:-}" = fail ]; then
      fail_cs="''${3:-$mono_cs}"
      if [ -f "${stateDir}/$1.hb-ok" ]; then
        ok_boot=""
        ok_cs=0
        read -r ok_boot ok_cs < "${stateDir}/$1.hb-ok" || true
        if [ "$ok_boot" = "$boot_id" ] && [ -n "$ok_cs" ] && [ "$fail_cs" -lt "$ok_cs" ]; then
          echo "heartbeat: ignoring stale failure for $1 (fail=$fail_cs < ok=$ok_cs)" >&2
          exit 0
        fi
      fi
      ${pkgs.coreutils}/bin/touch "${stateDir}/$1.hb-failed"
    else
      printf '%s %s\n' "$boot_id" "$mono_cs" > "${stateDir}/$1.hb-ok"
      ${pkgs.coreutils}/bin/rm -f "${stateDir}/$1.hb-failed"
      # Only jobs this host still runs: a removed job's marker never clears.
      for j in ${lib.concatStringsSep " " jobs}; do
        [ -e "${stateDir}/$j.hb-failed" ] && { echo "heartbeat: $j still failed, no success ping" >&2; exit 0; }
      done
    fi
    key=$(${pkgs.coreutils}/bin/tr -d '[:space:]' < ${esc (toString hb.pingKeyFile)} 2>/dev/null) || exit 0
    [ -n "$key" ] || exit 0
    url="${hb.baseUrl}/$key/${host}-backup''${2:+/$2}"
    ${pkgs.curl}/bin/curl -fsS -m 10 --retry 3 -o /dev/null --data-raw "$1" "$url" \
      || echo "WARN: heartbeat ping for $1''${2:+ ($2)} failed" >&2
  '';
  hbPing = job: lib.optionalString (hb.pingKeyFile != null) "${heartbeat} ${job}";

  secureScript =
    let
      paths = allOf "paths" secureItems;
      excludes = allOf "exclude" secureItems;
    in
    ''
      set -euo pipefail
      umask 077
      ts=$(date -u +%Y%m%dT%H%M%SZ)
      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT

      # A failed dump or a missing path still uploads the rest, then fails the
      # job (alert, no marker, no prune).
      complete=1
      ${mkDumpScript "secure" secureItems} "$work/stage/dumps" secure || complete=0
      tarpaths=()
      for p in ${lib.concatMapStringsSep " " (p: esc (lib.removePrefix "/" p)) paths}; do
        if [ -e "/$p" ] || [ -L "/$p" ]; then
          tarpaths+=("$p")
        else
          echo "ERROR: /$p is missing; left out" >&2
          complete=0
        fi
      done
      tarargs=()
      [ "''${#tarpaths[@]}" -eq 0 ] || tarargs=(-C / "''${tarpaths[@]}")

      # tar exit 1 = "file changed as we read it" on live paths: acceptable
      # (dumps are the consistent part); anything above 1 is fatal.
      rc=0
      tar --anchored ${
        lib.concatMapStringsSep " " (e: "--exclude=${esc (lib.removePrefix "/" e)}") excludes
      } \
        -czf "$work/bundle.tar.gz" -C "$work/stage" dumps "''${tarargs[@]}" \
        || rc=$?
      [ "$rc" -le 1 ] || exit "$rc"

      # A partial bundle says so in its name; a full restore takes the newest without it.
      name=${esc host}-$ts$([ "$complete" -eq 1 ] || echo -partial).tar.gz.age
      age ${lib.concatMapStringsSep " " (r: "-r ${esc r}") cfg.secure.recipients} \
        -o "$work/$name" "$work/bundle.tar.gz"
      rm -f "$work/bundle.tar.gz"
      sha256sum "$work/$name" | cut -d' ' -f1 > "$work/$name.sha256"

      failed=0
      ${lib.concatStrings (
        lib.mapAttrsToList (dname: d: ''
          dst=${esc "${d.remote}/secure/${host}"}
          if rclone --config ${esc d.rcloneConfigFile} copyto "$work/$name" "$dst/$name" \
            && rclone --config ${esc d.rcloneConfigFile} copyto "$work/$name.sha256" "$dst/$name.sha256"; then
            echo "secure → ${dname}: ok"
            ${lib.optionalString (d.pruneSecureAfterDays != null) ''
              [ "$complete" -eq 0 ] || rclone --config ${esc d.rcloneConfigFile} delete --min-age ${toString d.pruneSecureAfterDays}d "$dst" \
                || echo "WARN: prune on ${dname} failed" >&2
            ''}
          else
            ${
              if d.required then
                ''
                  echo "ERROR: secure → ${dname} failed" >&2
                  failed=1
                ''
              else
                ''
                  echo "WARN: secure → ${dname} (best-effort) failed" >&2
                  ${notifyCmd} default ${esc "${host} backup"} "secure upload to best-effort destination ${dname} failed" \
                    || echo "WARN: notification for ${dname} failed" >&2
                ''
            }
          fi
        '') secureDests
      )}
      [ "$failed" -eq 0 ]
      [ "$complete" -eq 1 ] || { echo "ERROR: uploaded without the failed items above" >&2; exit 1; }
      ${touchMarker "secure"}
      ${hbPing "secure"}
      echo "secure backup $ts ok ($(du -h "$work/$name" | cut -f1))"
    '';

  bulkStage = d: "${stateDir}/staging/bulk-${d}";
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

  config = lib.mkMerge [
    {
      my.backup.jobs = if cfg.enable then jobs else [ ];
      warnings = lib.optional (!cfg.enable && cfg.warnIfDisabled && cfg.items != { }) (
        "my.backup: services on this host registered backup items ("
        + lib.concatStringsSep ", " (lib.attrNames cfg.items)
        + ") but my.backup.enable = false — nothing is being backed up."
      );
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = secureItems == { } || (secureDests != { } && cfg.secure.recipients != [ ]);
          message = "my.backup: secure items exist but no secure destination or no secure.recipients.";
        }
        {
          assertion = secureItems == { } || lib.any (d: d.required) (lib.attrValues secureDests);
          message = "my.backup: secure items need at least one required destination.";
        }
        {
          assertion = bulkItems == { } || (bulkDests != { } && cfg.bulk.passwordFile != null);
          message = "my.backup: bulk items exist but no bulk destination or no bulk.passwordFile.";
        }
        {
          assertion = tierExcludeConflicts secureItems == [ ];
          message = "my.backup (secure): cross-item exclude conflicts: ${lib.concatStringsSep "; " (tierExcludeConflicts secureItems)}";
        }
        {
          assertion = tierExcludeConflicts bulkItems == [ ];
          message = "my.backup (bulk): cross-item exclude conflicts: ${lib.concatStringsSep "; " (tierExcludeConflicts bulkItems)}";
        }
      ]
      ++ lib.mapAttrsToList (name: item: {
        assertion = lib.unique (dumpOutputs item) == dumpOutputs item;
        message = "my.backup.items.${name}: duplicate dump output filename among sqlite, postgres, and command targets (${lib.concatStringsSep ", " (dumpOutputs item)}).";
      }) cfg.items
      ++ lib.mapAttrsToList (name: item: {
        assertion = !lib.any isPrivateTmpPath (item.paths ++ item.sqlite);
        message = "my.backup.items.${name}: paths under /tmp or /var/tmp are hidden from backup units by PrivateTmp=true.";
      }) cfg.items;

      services.restic.backups = lib.mapAttrs' (
        d: dest:
        let
          # Tag partial snapshots atomically at backup creation time rather than
          # mutating `latest` post-hoc (which can misclassify another writer's
          # or clock-skewed snapshot, or leave an untagged partial on failure).
          bulkRestic = pkgs.writeShellApplication {
            name = "restic";
            text = ''
              args=()
              injected=0
              skip_next=0
              for arg in "$@"; do
                args+=("$arg")
                if [ "$injected" -eq 1 ]; then
                  continue
                fi
                if [ "$skip_next" -eq 1 ]; then
                  skip_next=0
                  continue
                fi
                case "$arg" in
                  -o|--option) skip_next=1 ;;
                  -*) ;;
                  backup)
                    if [ -e ${esc (bulkStage d)}/incomplete ]; then
                      args+=(--tag incomplete)
                    fi
                    injected=1
                    ;;
                  *) injected=1 ;;
                esac
              done
              exec ${lib.getExe pkgs.restic} "''${args[@]}"
            '';
          };
        in
        lib.nameValuePair "bulk-${d}" {
          initialize = true;
          package = bulkRestic;
          repository = "rclone:${dest.remote}/restic/${host}";
          inherit (dest) rcloneConfigFile;
          inherit (cfg.bulk) passwordFile;
          extraOptions = dest.resticExtraOptions;
          # Like the secure tier, a failed dump still backs up the rest; the
          # wrapper above tags the snapshot `incomplete` at creation time and
          # the first ExecStartPost fails the job (alert, no marker). Prune and
          # check come after that check, so an incomplete snapshot never prunes
          # a complete one.
          backupPrepareCommand = "${mkDumpScript "bulk" bulkItems} ${bulkStage d}/dumps bulk-${d} || touch ${bulkStage d}/incomplete";
          backupCleanupCommand = "rm -rf ${bulkStage d}";
          paths = [ "${bulkStage d}/dumps" ] ++ allOf "paths" bulkItems;
          exclude = allOf "exclude" bulkItems;
          timerConfig = {
            OnCalendar = cfg.bulk.schedule;
            Persistent = true;
            RandomizedDelaySec = "30m";
          };
        }
      ) (lib.optionalAttrs hasBulk bulkDests);

      systemd = {
        tmpfiles.rules = [ "d ${stateDir} 0700 root root - -" ];

        services = lib.mkMerge [
          (lib.mapAttrs' (
            d: dest:
            let
              restic = "${lib.getExe config.services.restic.backups."bulk-${d}".package}${
                lib.concatMapStrings (o: " -o ${o}") dest.resticExtraOptions
              }";
            in
            lib.nameValuePair "restic-backups-bulk-${d}" {
              # upstream's unit only has ssh on PATH; restic execs `rclone`.
              path = [ pkgs.rclone ];
              onFailure = [ "backup-notify-failure@restic-backups-bulk-${d}.service" ];
              postStop = lib.mkAfter ''
                ${recoverStoppedUnits "bulk-${d}"}
              '';
              serviceConfig.ExecStartPost = [
                "${pkgs.writeShellScript "backup-bulk-complete" ''
                  if [ -e ${bulkStage d}/incomplete ]; then
                    echo "ERROR: backed up without the failed items above (snapshot tagged incomplete)" >&2
                    exit 1
                  fi
                ''}"
              ]
              ++ lib.optionals (cfg.bulk.pruneOpts != [ ]) [
                "${restic} unlock"
                # Remove prior incomplete snapshots before applying complete-snapshot
                # retention so partial snapshots never displace earlier complete ones.
                "${restic} forget --tag incomplete --keep-last 0 --unsafe-allow-remove-all"
                "${restic} forget --prune ${lib.concatStringsSep " " cfg.bulk.pruneOpts}"
              ]
              ++ lib.optional (
                cfg.bulk.checkOpts != [ ]
              ) "${restic} check ${lib.concatStringsSep " " cfg.bulk.checkOpts}"
              ++ [
                (touchMarker "bulk-${d}")
              ]
              ++ lib.optional (hb.pingKeyFile != null) "${heartbeat} bulk-${d}";
            }
          ) (lib.optionalAttrs hasBulk bulkDests))

          (lib.mkIf hasSecure {
            backup-secure = {
              description = "Encrypted off-site backup of this host's secure-tier data";
              onFailure = [ "backup-notify-failure@backup-secure.service" ];
              wants = [ "network-online.target" ];
              after = [ "network-online.target" ];
              path = [
                # tar starts its -z compressor through `sh -c`, so the unit
                # needs a shell on PATH, not just gzip.
                pkgs.bash
                pkgs.coreutils
                pkgs.gnutar
                pkgs.gzip
                pkgs.age
                pkgs.rclone
              ]
              ++ agePluginPkgs;
              postStop = ''
                ${recoverStoppedUnits "secure"}
              '';
              serviceConfig = {
                Type = "oneshot";
                PrivateTmp = true;
                # `full`, not `strict`: rclone wants a writable cache under /root.
                ProtectSystem = "full";
              };
              script = secureScript;
            };
          })

          (lib.mkIf (jobs != [ ]) {
            backup-freshness-check = {
              description = "Alert when a backup job hasn't succeeded recently";
              serviceConfig.Type = "oneshot";
              path = [ pkgs.coreutils ];
              script = ''
                set -uo pipefail
                now=$(date +%s)
                max=${toString (cfg.freshness.maxAgeHours * 3600)}
                ${lib.concatMapStrings (job: ''
                  if [ ! -f ${marker job} ]; then
                    ${notifyCmd} high ${esc "${host} backup"} "${job}: no successful run yet"
                  elif [ $(( now - $(date -r ${marker job} +%s) )) -gt "$max" ]; then
                    ${notifyCmd} high ${esc "${host} backup"} "${job} STALE: last success $(date -u -r ${marker job} +%FT%TZ)"
                  fi
                '') jobs}
              '';
            };

            "backup-notify-failure@" = {
              description = "Notify about failed backup unit %i";
              serviceConfig.Type = "oneshot";
              scriptArgs = "%i";
              script = ''
                fail_cs=$(${pkgs.gawk}/bin/awk '{printf "%d", $1 * 100}' /proc/uptime)
                ${notifyCmd} high ${esc "${host} backup FAILED"} "unit $1 failed — journalctl -u $1" \
                  || echo "WARN: failure notification command failed for $1" >&2
                ${lib.optionalString (hb.pingKeyFile != null) ''
                  # %i is the instance name — no ".service" suffix
                  case "$1" in
                    backup-secure | backup-secure.service) job=secure ;;
                    restic-backups-bulk-*) job=''${1#restic-backups-}; job=''${job%.service} ;;
                    *) job= ;;
                  esac
                  [ -z "$job" ] || ${heartbeat} "$job" fail "$fail_cs"
                ''}
              '';
            };
          })
        ];

        timers = lib.mkMerge [
          (lib.mkIf hasSecure {
            backup-secure = {
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = cfg.secure.schedule;
                Persistent = true;
                RandomizedDelaySec = "20m";
              };
            };
          })
          (lib.mkIf (jobs != [ ]) {
            backup-freshness-check = {
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = cfg.freshness.schedule;
                Persistent = true;
              };
            };
          })
        ];
      };
    })
  ];
}
