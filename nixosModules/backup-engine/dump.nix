{
  config,
  lib,
  pkgs,
  esc,
}:
let
  stateDir = config.my.backup.stateDir;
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

in
{
  inherit
    pgCmd
    pgLabel
    systemctl
    dumpOutputs
    isPrivateTmpPath
    globToRegex
    excludeMatchesPath
    tierExcludeConflicts
    recoverStoppedUnits
    mkDumpScript
    ;
}
