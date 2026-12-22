{ config, lib, pkgs, instance, ... }:
let
  nfsMounts = [
    {
      path = "/srv/panoramax/pictures/permanent";
      unit = "srv-panoramax-pictures-permanent.mount";
      share = instance.nfs.permanentSharePath;
    }
    {
      path = "/srv/panoramax/pictures/derivates";
      unit = "srv-panoramax-pictures-derivates.mount";
      share = instance.nfs.derivatesSharePath;
    }
  ];

  nfsOptions = [
    "soft" # error rather than hang forever on NFS timeouts
    "timeo=50" # 5-second I/O timeout per retransmission
    "retrans=3"
    "nfsvers=4.2"
    "proto=tcp"
    "_netdev"
    "nofail"
    # Ensure the local XFS data disk (/srv/panoramax, mounted `nofail`) is
    # mounted *before* these child NFS shares, so the NFS mount never lands on
    # the root disk and gets shadowed later, nor unmounts out of order.
    "x-systemd.requires-mounts-for=/srv/panoramax"
    "x-systemd.requires=wait-for-wt0.service"
    "x-systemd.after=wait-for-wt0.service"
  ];
in
{
  # NFS mounts of the TrueNAS picture shares, reached over NetBird.
  # The two child datasets (permanent, derivates) are exported and mounted
  # separately so each can have independent ZFS properties (quota,
  # snapshots, replication). The parent /srv/panoramax/pictures and the empty
  # mountpoint directories are created by tmpfiles.
  #
  # IMPORTANT: do NOT use x-systemd.automount. Automount creates an empty
  # mount point immediately, and Docker's bind mount may attach to that empty
  # path before NFS actually mounts. Hard mount with `nofail` is the right
  # tradeoff: boot continues if the NAS is unreachable; the panoramax service
  # has `RequiresMountsFor=` to refuse to start without the real mounts.
  systemd.tmpfiles.rules = [
    "d /srv/panoramax/pictures           0755 root root -"
    "d /srv/panoramax/pictures/permanent 0755 root root -"
    "d /srv/panoramax/pictures/derivates 0755 root root -"
    "d /run/panoramax-nfs-watchdog       0755 root root -"
  ];

  # NetBird wt0 isn't part of `network-online.target`, so `_netdev` alone
  # isn't enough to keep the mount units from firing before the mesh is up.
  # `wait-for-wt0.service` (in modules/netbird.nix) polls until wt0 has an
  # IPv4; we explicitly require + order against it so the mounts only attempt
  # once NetBird has joined. Combined with `nofail` and `soft`, a genuinely
  # broken mesh still doesn't block boot - the mount fails cleanly and
  # `panoramax.service` correctly refuses to start until `nfs-mount-watchdog`
  # brings them up once the mesh recovers.
  fileSystems = builtins.listToAttrs (map (m: {
    name = m.path;
    value = {
      device = "${instance.netbird.truenasIp}:${m.share}";
      # Keep fsType = "nfs" (matching the existing fstab entry, while
      # `nfsvers=4.2` in `options` pins NFSv4.2 in the kernel, where findmnt
      # reports `nfs4`). Changing `fsType` from "nfs" to "nfs4" would make
      # `switch-to-configuration` unmount+remount the live NFS shares while
      # containers still hold open file descriptors (`EBUSY`), instead of an
      # online reload.
      fsType = "nfs";
      options = nfsOptions;
    };
  }) nfsMounts);

  # ---- NFS mount watchdog (self-healing boot race + stale mount recovery) ----
  # Covers both failure modes from Incident 2026-12-22:
  #
  # 1. Boot-time dependency failure with no retry: systemd mount units have no
  #    `Restart=`. When `wait-for-wt0.service` fails at boot (e.g. NetBird
  #    cannot reach api.netbird.io for 90 min), the mount units fail their
  #    dependency check once and never re-attempt after wt0 comes up, leaving
  #    `panoramax.service` (`RequiresMountsFor=`) down indefinitely.
  #
  # 2. Stale-active systemd mount units (`What=/dev/sdX`): if a mount is torn
  #    down or shadowed by a local bind mount during container lifecycle events,
  #    systemd can adopt the leftover local-disk mount and consider the `.mount`
  #    unit `active (mounted)`. A plain `systemctl start <unit>.mount` is then a
  #    silent 0ms no-op! Checking `findmnt -M <path>` (exact mountpoint, NOT
  #    parent filesystem fallback) against `nfs4` catches both unmounted paths
  #    and wrong-fstype (`xfs`) stale mounts. Stopping the unit first (plus
  #    lazy-unmounting any leftover non-nfs4 mount at that exact mountpoint)
  #    forces systemd to perform a real NFS mount on `start`.
  #
  # 3. Container bind-mount & boot healing:
  #    IMPORTANT: `panoramax.service` has `RequiresMountsFor=` on both NFS
  #    paths, which systemd expands into `Requires=srv-panoramax-pictures-*.mount`.
  #    Therefore, running `systemctl stop <unit>.mount` during live repair
  #    synchronously stops `panoramax.service` (`ExecStop = docker compose down`)!
  #    We must NEVER infer "an operator intentionally stopped Panoramax" from
  #    `ActiveEnterTimestampMonotonic != 0`: a watchdog-triggered mount stop
  #    leaves that timestamp non-zero and would strand the entire site down.
  #    Instead:
  #      - Unless the operator created the explicit `/run/panoramax-maintenance`
  #        sentinel (or set `panoramax.composeAutoStart = false`), whenever all
  #        NFS mounts are healthy and `panoramax.service` is inactive — whether
  #        because it failed `RequiresMountsFor` at boot OR because stopping a
  #        mount unit above stopped it — we synchronously start `panoramax.service`
  #        and verify its exit status.
  #      - If `panoramax.service` remained active across a repair, we
  #        synchronously restart it so every container rebinds onto live `nfs4`.
  #    NOTE: deliberately NOT ordered `After=wait-for-wt0.service` — while
  #    `wait-for-wt0` loops during a prolonged NetBird outage, ordering after it
  #    would hold this watchdog in `waiting` and prevent it from emitting
  #    `panoramax_nfs_watchdog_ok = 0` metrics. Its own IPv4 check guards mount
  #    attempts cleanly.
  systemd.services.nfs-mount-watchdog = {
    description = "Verify TrueNAS NFS4 mounts and heal stale/failed mount units";
    after = [ "srv-panoramax.mount" ];
    unitConfig.RequiresMountsFor = "/srv/panoramax";
    path = [ pkgs.systemd pkgs.util-linux pkgs.iproute2 pkgs.gnugrep pkgs.coreutils pkgs.docker ];
    serviceConfig = {
      Type = "oneshot";
      # Two mount stop+start cycles (up to 90s each) plus synchronous
      # `panoramax.service` start/restart (TimeoutStartSec=10min).
      TimeoutStartSec = "15min";
    };
    script = ''
      set -uo pipefail

      state_dir=/run/panoramax-nfs-watchdog
      paused_marker="$state_dir/workers-paused"
      prom_dir=/var/lib/node_exporter/textfile
      install -d -m 0755 "$state_dir"

      compose_cmd() {
        docker compose -f /etc/panoramax/docker-compose.yml --env-file /run/panoramax.env "$@"
      }
      pause_workers_if_needed() {
        ${if (config.panoramax.enable && config.panoramax.pauseWorkersOnNfsOutage) then ''
        if [ ! -e /run/panoramax-maintenance ] && systemctl is-active --quiet panoramax.service; then
          if [ -n "$(compose_cmd ps -q --status running background-worker 2>/dev/null || true)" ]; then
            echo "<4>nfs-mount-watchdog: pausing background-worker while NFS is unreachable (protects queued uploads from being marked broken)" >&2
            # Record pause intent BEFORE `compose stop` so a partial or timed-out
            # stop still leaves recovery state for the watchdog to reconcile once
            # NFS comes back.
            touch "$paused_marker"
            compose_cmd stop -t 5 background-worker >/dev/null 2>&1 || true
          fi
        fi
        '' else ":"}
      }
      resume_workers_if_paused() {
        if [ ! -e "$paused_marker" ]; then
          return 0
        fi
        if [ -e /run/panoramax-maintenance ]; then
          # Keep `$paused_marker` intact during maintenance so workers are
          # resumed on the first watchdog run after maintenance ends.
          return 0
        fi
        if ! systemctl is-active --quiet panoramax.service; then
          return 0
        fi
        echo "<5>nfs-mount-watchdog: NFS reachable again — resuming background-worker" >&2
        if compose_cmd start background-worker >/dev/null 2>&1 \
           && [ -n "$(compose_cmd ps -q --status running background-worker 2>/dev/null || true)" ]; then
          rm -f "$paused_marker"
          return 0
        else
          echo "<3>nfs-mount-watchdog: resuming background-worker failed (keeping marker to retry)" >&2
          return 1
        fi
      }

      write_metrics() {
        local ok="$1" repaired_inc="$2"
        local prev_repairs=0
        if [ -r "$state_dir/repairs_total" ]; then
          prev_repairs=$(cat "$state_dir/repairs_total" 2>/dev/null || echo 0)
        fi
        case "$prev_repairs" in (*[!0-9]*|"") prev_repairs=0 ;; esac
        local total_repairs=$(( prev_repairs + repaired_inc ))
        echo "$total_repairs" > "$state_dir/repairs_total"
        echo "$ok" > "$state_dir/healthy"

        if [ -d "$prom_dir" ]; then
          local tmp
          tmp=$(mktemp "$prom_dir/.nfs_watchdog.prom.XXXXXX")
          chmod 0644 "$tmp"
          {
            echo '# HELP panoramax_nfs_mount_healthy 1 if exact mountpoint is mounted as nfs4, 0 otherwise.'
            echo '# TYPE panoramax_nfs_mount_healthy gauge'
            for mp in ${lib.concatMapStringsSep " " (m: lib.escapeShellArg m.path) nfsMounts}; do
              fstype=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
              if [ "$fstype" = "nfs4" ]; then
                echo "panoramax_nfs_mount_healthy{mountpoint=\"$mp\"} 1"
              else
                echo "panoramax_nfs_mount_healthy{mountpoint=\"$mp\"} 0"
              fi
            done
            echo '# HELP panoramax_nfs_watchdog_ok 1 if the last nfs-mount-watchdog run left all picture mounts and panoramax.service healthy.'
            echo '# TYPE panoramax_nfs_watchdog_ok gauge'
            echo "panoramax_nfs_watchdog_ok $ok"
            echo '# HELP panoramax_nfs_watchdog_repairs_total Total number of NFS mount repair cycles triggered since boot.'
            echo '# TYPE panoramax_nfs_watchdog_repairs_total counter'
            echo "panoramax_nfs_watchdog_repairs_total $total_repairs"
          } > "$tmp"
          mv "$tmp" "$prom_dir/panoramax_nfs_watchdog.prom"
        fi
      }

      # Skip repair attempts while wt0 itself has no IPv4 yet — `wait-for-wt0`
      # is still polling, and mount.nfs4 cannot succeed without the mesh IP.
      # Record unhealthy=0 so Prometheus + nfs-health both see the state.
      if ! ip -4 addr show ${lib.escapeShellArg instance.netbird.interface} 2>/dev/null | grep -q 'inet '; then
        echo "<4>nfs-mount-watchdog: ${instance.netbird.interface} has no IPv4 yet; waiting for NetBird before retrying NFS mounts" >&2
        pause_workers_if_needed
        echo "wt0-down" > "$state_dir/last_error"
        write_metrics 0 0
        exit 0
      fi

      repaired=0
      all_healthy=1
      errors=""

      # Capture whether panoramax.service was active BEFORE stopping any mount
      # unit (`RequiresMountsFor=` propagates `systemctl stop <mount>` to stop
      # `panoramax.service` synchronously).
      panoramax_was_active=0
      if systemctl is-active --quiet panoramax.service; then
        panoramax_was_active=1
      fi

      ${lib.concatMapStringsSep "\n" (m: ''
        mp=${lib.escapeShellArg m.path}
        unit=${lib.escapeShellArg m.unit}
        fstype=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
        unit_state=$(systemctl is-active "$unit" 2>/dev/null || true)

        if [ "$fstype" != "nfs4" ] || [ "$unit_state" != "active" ]; then
          echo "<4>nfs-mount-watchdog: $mp unhealthy (fstype=''${fstype:-none}, unit=$unit_state) — stopping + remounting $unit" >&2
          repaired=1

          # Stop IS REQUIRED: if systemd thinks the unit is `active (mounted)`
          # over a stale local device (e.g. What=/dev/sda2), `systemctl start`
          # is a silent no-op until the unit is stopped first.
          systemctl stop "$unit" || true
          systemctl reset-failed "$unit" 2>/dev/null || true

          # Belt-and-suspenders: if a non-nfs4 mount is still sitting on the
          # exact mountpoint after `systemctl stop`, detach it so the fresh
          # NFS4 mount lands cleanly on the empty directory.
          rem_fs=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
          if [ -n "$rem_fs" ] && [ "$rem_fs" != "nfs4" ]; then
            echo "<4>nfs-mount-watchdog: detaching leftover $rem_fs mount on $mp" >&2
            umount -l "$mp" || true
          fi

          if ! timeout 90 systemctl start "$unit"; then
            echo "<3>nfs-mount-watchdog: systemctl start $unit failed" >&2
          fi

          new_fs=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
          if [ "$new_fs" = "nfs4" ]; then
            echo "<5>nfs-mount-watchdog: $mp recovered (nfs4)" >&2
          else
            echo "<3>nfs-mount-watchdog: $mp STILL not nfs4 after remount attempt (fstype=''${new_fs:-none})" >&2
            all_healthy=0
            errors="$errors $mp(fstype=''${new_fs:-none})"
          fi
        fi

        # Even when mounted as nfs4, verify the TrueNAS NFS server actually
        # answers an uncached LOOKUP so we pause background-worker if the NAS
        # went offline mid-flight (prevents API 2.17.1 from marking queued
        # uploads permanently `broken`).
        cur_fs=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
        if [ "$cur_fs" = "nfs4" ]; then
          probe="$mp/.nfs-watchdog-$$-$RANDOM"
          rc=0
          out=$(LC_ALL=C timeout -s KILL 10 stat "$probe" 2>&1) || rc=$?
          case "$rc" in
            0) ;;
            124|137)
              echo "<4>nfs-mount-watchdog: uncached LOOKUP timed out on $mp" >&2
              all_healthy=0
              errors="$errors $mp(rpc-timeout)"
              ;;
            *)
              if printf '%s' "$out" | grep -q 'No such file or directory'; then
                : # ENOENT = NFS server answered live
              else
                echo "<4>nfs-mount-watchdog: uncached LOOKUP failed on $mp (rc=$rc): $out" >&2
                all_healthy=0
                errors="$errors $mp(rpc-rc=$rc)"
              fi
              ;;
          esac
        fi
      '') nfsMounts}

      if [ "$all_healthy" -eq 1 ]; then
        ${lib.optionalString (config.panoramax.enable && config.panoramax.composeAutoStart) ''
        if [ -e /run/panoramax-maintenance ]; then
          echo "<5>nfs-mount-watchdog: /run/panoramax-maintenance present; leaving panoramax.service untouched" >&2
        elif systemctl is-active --quiet panoramax.service; then
          if [ "$repaired" -eq 1 ]; then
            echo "<4>nfs-mount-watchdog: mounts were repaired while panoramax.service remained active — restarting panoramax.service to rebind containers onto NFS" >&2
            if systemctl restart panoramax.service; then
              rm -f "$paused_marker"
            else
              echo "<3>nfs-mount-watchdog: systemctl restart panoramax.service failed" >&2
              all_healthy=0
              errors="$errors panoramax.service(restart-failed)"
            fi
          else
            if ! resume_workers_if_paused; then
              all_healthy=0
              errors="$errors background-worker(resume-failed)"
            fi
          fi
        else
          # Either panoramax.service never started at boot (RequiresMountsFor
          # failed while wt0/TrueNAS was down), OR `systemctl stop "$unit"`
          # above stopped it via RequiresMountsFor propagation (`panoramax_was_active=1`),
          # OR it crashed/stopped unexpectedly. Start it synchronously and
          # surface any failure to metrics + nfs-health.
          echo "<4>nfs-mount-watchdog: NFS mounts healthy and panoramax.service inactive (was_active=$panoramax_was_active, repaired=$repaired) — starting panoramax.service" >&2
          systemctl reset-failed panoramax.service 2>/dev/null || true
          if systemctl start panoramax.service; then
            rm -f "$paused_marker"
          else
            echo "<3>nfs-mount-watchdog: systemctl start panoramax.service failed" >&2
            all_healthy=0
            errors="$errors panoramax.service(start-failed)"
          fi
        fi
        ''}
      else
        pause_workers_if_needed
      fi

      if [ "$all_healthy" -eq 1 ]; then
        rm -f "$state_dir/last_error"
        write_metrics 1 "$repaired"
      else
        echo "unhealthy:$errors" > "$state_dir/last_error"
        write_metrics 0 "$repaired"
      fi
    '';
  };

  systemd.timers.nfs-mount-watchdog = {
    description = "Run NFS mount watchdog every 2 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "90s";
      OnUnitActiveSec = "2min";
      AccuracySec = "15s";
    };
  };
}
