{ config, lib, pkgs, instance, ... }:
let
  alloyConfig = ''
    loki.relabel "journal" {
      // This component is only used as a container for relabel rules that are
      // applied inside loki.source.journal via relabel_rules. Alloy drops
      // __journal_* internal labels before forwarding, so the relabeling must
      // happen at the journal source, not in a separate component.
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }

      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "nodename"
      }

      // Surface Docker container names as a Loki label. Docker with
      // log-driver=journald (see modules/common.nix) tags each journal entry
      // with CONTAINER_NAME; Alloy exposes journald fields as __journal_<lowercase>.
      rule {
        source_labels = ["__journal_container_name"]
        target_label  = "container"
      }
    }

    loki.source.journal "default" {
      forward_to    = [loki.write.grafanacloud.receiver]
      relabel_rules = loki.relabel.journal.rules
      max_age       = "12h"
      labels = {
        job  = "systemd-journal",
        host = "${instance.hostName}",
      }
    }

    loki.write "grafanacloud" {
      endpoint {
        // URL + basic-auth credentials are env-expanded at Alloy startup so
        // secrets never enter the Nix store. Grafana Cloud Loki requires basic
        // auth (User ID + glc_... token), not bearer. URL must include the
        // /loki/api/v1/push path.
        url = sys.env("LOKI_URL")
        basic_auth {
          username = sys.env("LOKI_USER")
          password = sys.env("LOKI_TOKEN")
        }
      }
    }

    // ---- Metrics scraping and remote-write to Grafana Cloud Prometheus ----
    prometheus.scrape "node" {
      targets = [{
        __address__ = "127.0.0.1:9100",
      }]
      forward_to = [prometheus.remote_write.grafanacloud.receiver]
      job_name   = "node"
    }

    prometheus.scrape "cadvisor" {
      targets = [{
        __address__ = "127.0.0.1:9102",
      }]
      forward_to = [prometheus.remote_write.grafanacloud.receiver]
      job_name   = "cadvisor"
    }

    prometheus.remote_write "grafanacloud" {
      endpoint {
        // URL + credentials from the Grafana Cloud Prometheus "Remote Write"
        // integration. The token is prefixed glc_... and is separate from the
        // Loki token. Env-expanded so secrets never enter the Nix store.
        url = sys.env("PROMETHEUS_REMOTE_WRITE_URL")
        basic_auth {
          username = sys.env("PROMETHEUS_REMOTE_WRITE_USER")
          password = sys.env("PROMETHEUS_REMOTE_WRITE_TOKEN")
        }
      }
    }
  '';
in
{
  sops = {
    secrets = {
      "loki/push-url".mode = "0400";
      "loki/push-user".mode = "0400";
      "loki/push-token".mode = "0400";
      "prometheus/remote-write-url".mode = "0400";
      "prometheus/remote-write-user".mode = "0400";
      "prometheus/remote-write-token".mode = "0400";
      "healthchecks/heartbeat-url".mode = "0400";
      "healthchecks/nfs-health-url".mode = "0400";
    };

    # Render an env file Alloy can source. Using sops templates means the
    # secret values never appear in the Nix store.
    templates."alloy.env" = {
      content = ''
        LOKI_URL=${config.sops.placeholder."loki/push-url"}
        LOKI_USER=${config.sops.placeholder."loki/push-user"}
        LOKI_TOKEN=${config.sops.placeholder."loki/push-token"}
        PROMETHEUS_REMOTE_WRITE_URL=${config.sops.placeholder."prometheus/remote-write-url"}
        PROMETHEUS_REMOTE_WRITE_USER=${config.sops.placeholder."prometheus/remote-write-user"}
        PROMETHEUS_REMOTE_WRITE_TOKEN=${config.sops.placeholder."prometheus/remote-write-token"}
      '';
      mode = "0400";
    };
  };

  # ---- Alloy (log + metric shipping to Grafana Cloud) --------------------
  environment.etc."alloy/config.alloy".text = alloyConfig;

  services.alloy = {
    enable = true;
    configPath = "/etc/alloy";
    environmentFile = config.sops.templates."alloy.env".path;
  };

  # The NixOS module adds systemd-journal; adm is also recommended by upstream
  # for reading the systemd journal.
  systemd.services.alloy.serviceConfig.SupplementaryGroups = [ "systemd-journal" "adm" ];

  # ---- node_exporter -----------------------------------------------------
  # Listens on all interfaces; the firewall (modules/firewall.nix) only opens
  # 9100 on wt0, so only NetBird peers can scrape.
  services.prometheus.exporters.node = {
    enable = true;
    port = 9100;
    listenAddress = "0.0.0.0";
    enabledCollectors = [ "systemd" "textfile" ];
    extraFlags = [ "--collector.textfile.directory=/var/lib/node_exporter/textfile" ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/node_exporter/textfile 0755 nobody nobody -"
  ];

  # ---- cAdvisor (container metrics) --------------------------------------
  # Per-container CPU, memory, network, disk, and restart metrics for the
  # Docker Compose stack. Listens on all interfaces; the firewall scopes 9102
  # to wt0 so only NetBird peers can scrape it. cAdvisor needs access to the
  # Docker socket and cgroups, which is why it runs as root.
  services.cadvisor = {
    enable = true;
    port = 9102;
    listenAddress = "0.0.0.0";
  };

  # ---- NetBird daemon & peer metrics (custom textfile collector) ---------
  # Always emits `netbird_up` (1 = daemon Connected, 0 = daemon down /
  # unreachable / disconnected) so Prometheus never suffers an `absent()`
  # blind-spot when NetBird fails at boot (Incident 2026-12-22).
  #
  # Also exposes per peer (from `netbird status -j`, client/status/status.go):
  #   netbird_peer_connected{peer,ip}  1 if .status == "Connected", else 0
  #   netbird_peer_direct{peer,ip}     1 if .connectionType == "P2P", else 0
  # Note: NetBird's JSON has `.connectionType` ("P2P" | "Relayed" | "-"), NOT
  # `.relayed` — reading `.relayed` previously evaluated to `false` and made
  # `netbird_peer_direct` report 1 even when relayed or disconnected.
  systemd.services.netbird-peer-direct-metric = {
    description = "Write NetBird daemon and peer metrics to node_exporter textfile collector";
    path = [ pkgs.netbird pkgs.jq pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      out=/var/lib/node_exporter/textfile/netbird_peer_direct.prom
      tmp=$(mktemp /var/lib/node_exporter/textfile/.netbird.prom.XXXXXX)
      # mktemp creates 0600 root:root by default, and `mv` preserves perms.
      # node_exporter runs as `nobody`, so the file needs to be world-readable
      # or it logs ERROR + skips collection on every scrape.
      chmod 0644 "$tmp"
      {
        echo '# HELP netbird_up 1 if the local NetBird daemon is Connected to management/mesh, 0 otherwise.'
        echo '# TYPE netbird_up gauge'
        echo '# HELP netbird_peer_connected 1 if the NetBird peer is Connected, 0 otherwise.'
        echo '# TYPE netbird_peer_connected gauge'
        echo '# HELP netbird_peer_direct 1 if NetBird peer is connected directly (P2P), 0 if relayed or disconnected.'
        echo '# TYPE netbird_peer_direct gauge'
      } > "$tmp"

      status_json=""
      status_json=$(timeout 10 netbird status -j 2>/dev/null) || status_json=""

      if [ -n "$status_json" ] && printf '%s' "$status_json" | jq -e '.daemonStatus != null' >/dev/null 2>&1; then
        # Emit daemon health + every reported peer, AND guarantee a zero-valued
        # TrueNAS peer series if TrueNAS is missing from `.peers.details` (e.g.
        # ACL/registration loss) so `== 0` alerts never miss it.
        printf '%s' "$status_json" | jq -r --arg t_ip ${lib.escapeShellArg instance.netbird.truenasIp} '
          "netbird_up \(if .daemonStatus == "Connected" then 1 else 0 end)",
          (
            (.peers.details // []) as $peers
            | (
                $peers[]
                | (.netbirdIp | split("/")[0]) as $clean_ip
                | "netbird_peer_connected{peer=\"\(.fqdn)\",ip=\"\($clean_ip)\"} \(if .status == "Connected" then 1 else 0 end)",
                  "netbird_peer_direct{peer=\"\(.fqdn)\",ip=\"\($clean_ip)\"} \(if (.status == "Connected" and .connectionType == "P2P") then 1 else 0 end)"
              ),
              (
                if any($peers[]; (.netbirdIp | split("/")[0]) == $t_ip) then empty
                else
                  "netbird_peer_connected{peer=\"truenas\",ip=\"\($t_ip)\"} 0",
                  "netbird_peer_direct{peer=\"truenas\",ip=\"\($t_ip)\"} 0"
                end
              )
          )
        ' >> "$tmp"
      else
        # Daemon down / CLI timed out: emit explicit zeros instead of leaving
        # the series absent so threshold alerts (`== 0`) always fire.
        echo 'netbird_up 0' >> "$tmp"
        echo 'netbird_peer_connected{peer="truenas",ip="${instance.netbird.truenasIp}"} 0' >> "$tmp"
        echo 'netbird_peer_direct{peer="truenas",ip="${instance.netbird.truenasIp}"} 0' >> "$tmp"
      fi

      mv "$tmp" "$out"
    '';
  };

  systemd.timers.netbird-peer-direct-metric = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      # 1-minute cadence gives fast detection of NetBird / TrueNAS peer drops
      # with negligible cardinality (one daemon + a couple of peers).
      OnUnitActiveSec = "1min";
    };
  };

  # ---- Server-alive heartbeat (5 min) ------------------------------------
  # Pings Healthchecks.io. The check is configured as Simple mode (Period
  # 5 min, Grace 10 min) because the systemd timer fires every 5 minutes from
  # boot, not aligned to wall-clock minutes. The 10-minute grace absorbs the
  # auto-upgrade reboot window so it doesn't false-alarm.
  systemd.services.heartbeat = {
    description = "5-minute heartbeat ping to Healthchecks.io";
    path = [ pkgs.curl ];
    serviceConfig.Type = "oneshot";
    script = ''
      url=$(cat /run/secrets/healthchecks/heartbeat-url)
      curl -fsS -m 10 --retry 3 "$url" || true
    '';
  };
  systemd.timers.heartbeat = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "5min";
    };
  };

  # ---- NFS + NetBird + stack storage health (5 min) ----------------------
  # Single ground-truth Healthchecks.io probe (`healthchecks/nfs-health-url`)
  # covering the full TrueNAS storage chain that failed silently on 2026-12-22:
  #
  #   1. NetBird interface (`wt0` has an IPv4) and TrueNAS peer (`100.98.205.52`
  #      is `Connected` in `netbird status -j`).
  #   2. Both `/srv/panoramax/pictures/{permanent,derivates}` systemd mount
  #      units are `active` AND the kernel mount table (`findmnt -M`) reports
  #      `fstype == nfs4` at each exact mountpoint — a bare `stat` on an
  #      unmounted path hits the local XFS disk and falsely succeeds!
  #   3. Uncached NFS4 `LOOKUP` on each share (`stat` of a never-seen random
  #      filename under `timeout -s KILL 15`): bypasses the client attribute
  #      cache so a wedged/unreachable NFS server fails instead of returning
  #      cached mountpoint attributes. `ENOENT` ("No such file or directory")
  #      proves the TrueNAS NFS server answered live.
  #   4. When `panoramax.enable && panoramax.composeAutoStart` (and the
  #      explicit `/run/panoramax-maintenance` sentinel is NOT set): verifies
  #      `panoramax.service` is `active` AND that every storage-bearing
  #      container (`reverseproxy`, `api`, and all `background-worker`
  #      replicas) is running with `nfs4` mounted at
  #      `/data/geovisio/{permanent,derivates}`.
  #
  # On any failure, posts the exact diagnostic lines to `$url/fail` so
  # Healthchecks.io alerts immediately with full context in the notification.
  systemd.services.nfs-health = {
    description = "5-minute NFS, NetBird, and container mount health check";
    path = [
      pkgs.curl
      pkgs.coreutils
      pkgs.util-linux
      pkgs.iproute2
      pkgs.netbird
      pkgs.jq
      pkgs.gnugrep
      pkgs.gawk
      pkgs.systemd
      pkgs.docker
    ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "90s";
    };
    script = ''
      set -uo pipefail
      url=$(cat /run/secrets/healthchecks/nfs-health-url)
      failures=()

      # 1. NetBird interface + TrueNAS peer connectivity
      if ! ip -4 addr show ${lib.escapeShellArg instance.netbird.interface} 2>/dev/null | grep -q 'inet '; then
        failures+=("netbird: interface ${instance.netbird.interface} has no IPv4 address")
      fi
      if ! systemctl is-active --quiet wait-for-wt0.service; then
        wt_state=$(systemctl is-active wait-for-wt0.service 2>/dev/null || echo unknown)
        failures+=("systemd: wait-for-wt0.service is $wt_state")
      fi

      nb_json=$(timeout 10 netbird status -j 2>/dev/null || true)
      if [ -z "$nb_json" ]; then
        failures+=("netbird: 'netbird status -j' failed or timed out")
      else
        daemon_st=$(printf '%s' "$nb_json" | jq -r '.daemonStatus // "unknown"' 2>/dev/null || echo unknown)
        if [ "$daemon_st" != "Connected" ]; then
          failures+=("netbird: daemonStatus=$daemon_st (expected Connected)")
        fi
        peer_st=$(printf '%s' "$nb_json" | jq -r --arg ip ${lib.escapeShellArg instance.netbird.truenasIp} '
          ([.peers.details[]? | select(.netbirdIp == $ip or (.netbirdIp | startswith($ip + "/")))] | first | .status) // "missing"
        ' 2>/dev/null || echo unknown)
        if [ "$peer_st" != "Connected" ]; then
          failures+=("netbird: TrueNAS peer (${instance.netbird.truenasIp}) status=$peer_st")
        fi
      fi

      # 2. Exact mountpoint fstype == nfs4 + systemd mount unit active +
      # 3. Uncached NFS4 LOOKUP against TrueNAS
      for pair in \
        "/srv/panoramax/pictures/permanent:srv-panoramax-pictures-permanent.mount" \
        "/srv/panoramax/pictures/derivates:srv-panoramax-pictures-derivates.mount"; do
        mp="''${pair%%:*}"
        unit="''${pair#*:}"

        unit_st=$(systemctl is-active "$unit" 2>/dev/null || echo unknown)
        if [ "$unit_st" != "active" ]; then
          failures+=("systemd: $unit is $unit_st")
        fi

        fstype=$(findmnt -n -M "$mp" -o FSTYPE 2>/dev/null | head -n1 || true)
        if [ "$fstype" != "nfs4" ]; then
          failures+=("mount: $mp fstype=''${fstype:-unmounted} (expected nfs4)")
          continue
        fi

        # Uncached LOOKUP: stat a random non-existent filename so the kernel
        # cannot satisfy the check from cached inode attributes. SIGKILL is
        # required to reliably interrupt a process blocked on an NFS RPC
        # (GNU timeout returns 137 on SIGKILL, 124 on normal timeout).
        probe="$mp/.nfs-health-$$-$RANDOM"
        rc=0
        out=$(LC_ALL=C timeout -s KILL 15 stat "$probe" 2>&1) || rc=$?
        case "$rc" in
          0) ;;
          124|137)
            failures+=("nfs-rpc: uncached LOOKUP timed out (15s) on $mp")
            ;;
          *)
            if printf '%s' "$out" | grep -q 'No such file or directory'; then
              : # ENOENT means the NFS server answered live
            else
              failures+=("nfs-rpc: stat on $mp failed (rc=$rc): $out")
            fi
            ;;
        esac
      done

      # 4. Panoramax service + container bind-mount verification across BOTH
      #    the reader (`reverseproxy`) and writers (`api` + every
      #    `background-worker` replica). Never guess intentional stops from
      #    `ActiveEnterTimestampMonotonic` or `Result=success`: a dependency-
      #    propagated stop from a mount unit looks identical and would hide a
      #    complete site outage! Intentional maintenance uses the explicit
      #    `/run/panoramax-maintenance` sentinel.
      ${lib.optionalString (config.panoramax.enable && config.panoramax.composeAutoStart) ''
      if [ ! -e /run/panoramax-maintenance ]; then
        if ! systemctl is-active --quiet panoramax.service; then
          p_st=$(systemctl is-active panoramax.service 2>/dev/null || echo unknown)
          result=$(systemctl show -P Result panoramax.service 2>/dev/null || echo unknown)
          failures+=("systemd: panoramax.service is $p_st (result=$result)")
        else
          compose_cmd() {
            docker compose -f /etc/panoramax/docker-compose.yml --env-file /run/panoramax.env "$@"
          }
          for svc in reverseproxy api background-worker; do
            cids=$(compose_cmd ps -q --status running "$svc" 2>/dev/null || true)
            if [ -z "$cids" ]; then
              if [ "$svc" = "background-worker" ] && [ -e /run/panoramax-nfs-watchdog/workers-paused ]; then
                failures+=("container: background-worker paused by nfs-mount-watchdog due to NFS outage")
              else
                failures+=("container: compose service '$svc' has no running containers")
              fi
              continue
            fi
            for cid in $cids; do
              cname=$(docker inspect --format '{{.Name}}' "$cid" 2>/dev/null | tr -d '/' || echo "$cid")
              for cpath in /data/geovisio/permanent /data/geovisio/derivates; do
                # Check /proc/<ContainerPid>/mounts from the host so we don't
                # depend on awk/shell utilities inside minimal container images.
                cpid=$(docker inspect --format '{{.State.Pid}}' "$cid" 2>/dev/null || echo 0)
                cfstype=""
                if [ -n "$cpid" ] && [ "$cpid" != "0" ] && [ -r "/proc/$cpid/mounts" ]; then
                  cfstype=$(awk -v mp="$cpath" '$2 == mp { fs = $3 } END { print fs }' "/proc/$cpid/mounts" 2>/dev/null || true)
                fi
                if [ "$cfstype" != "nfs4" ]; then
                  failures+=("container: $cname ($svc) $cpath mounted as ''${cfstype:-missing} (expected nfs4)")
                fi
              done
            done
          done
        fi
      fi
      ''}

      if [ "''${#failures[@]}" -eq 0 ]; then
        curl -fsS -m 10 --retry 3 "$url" -d "OK: wt0 + TrueNAS peer + nfs4 mounts + uncached LOOKUP + container mounts healthy" || true
      else
        body=$(printf '%s\n' "''${failures[@]}")
        echo "<3>nfs-health FAILED: $body" >&2
        curl -fsS -m 10 --retry 3 "$url/fail" --data-raw "$body" || true
      fi
    '';
  };
  systemd.timers.nfs-health = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
    };
  };
}
