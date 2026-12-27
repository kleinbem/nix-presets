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
  host = cfg.hostName;
  inherit (cfg) stateDir;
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

  dumpLib = import ./dump.nix {
    inherit
      config
      lib
      pkgs
      esc
      ;
  };
  inherit (dumpLib)
    dumpOutputs
    isPrivateTmpPath
    recoverStoppedUnits
    tierExcludeConflicts
    mkDumpScript
    ;

  marker = job: "${stateDir}/${job}.last-success";
  touchMarker = job: "${pkgs.coreutils}/bin/touch ${marker job}";
  jobs =
    lib.optional hasSecure "secure"
    ++ lib.optionals hasBulk (map (d: "bulk-${d}") (lib.attrNames bulkDests));
  requiredJobs =
    lib.optional hasSecure "secure"
    ++ lib.optionals hasBulk (
      map (d: "bulk-${d}") (lib.attrNames (lib.filterAttrs (_: d: d.required) bulkDests))
    );
  maxFreshSec = cfg.freshness.maxAgeHours * 3600;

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
      # Require every required job to have a fresh .last-success marker so one
      # healthy job cannot hide another required job that stopped running.
      now=$(${pkgs.coreutils}/bin/date +%s)
      for j in ${lib.concatStringsSep " " requiredJobs}; do
        if [ ! -f "${stateDir}/$j.last-success" ]; then
          echo "heartbeat: required job $j has no recorded success yet, no success ping" >&2
          exit 0
        fi
        mtime=$(${pkgs.coreutils}/bin/stat -c %Y "${stateDir}/$j.last-success" 2>/dev/null || echo 0)
        if [ $((now - mtime)) -gt ${toString maxFreshSec} ]; then
          echo "heartbeat: required job $j last succeeded $((now - mtime))s ago (>${toString maxFreshSec}s), no success ping" >&2
          exit 0
        fi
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
  imports = [ ./options.nix ];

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
