{ config, lib, pkgs, instance, ... }:
{
  # NetBird agent. Joins the mesh on first boot using a setup key from sops.
  # Hosted free tier; auto NAT traversal + identity-based peers + ACLs in the
  # NetBird dashboard.
  services.netbird.enable = true;

  # Ensure the NetBird daemon isn't started before the network stack is ready
  # on cold boots (reduces initial gRPC dial churn against api.netbird.io:443).
  systemd.services.netbird = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };

  sops.secrets."netbird/setup-key" = {
    mode = "0400";
    owner = "root";
  };

  # Enrollment: a custom oneshot that runs `netbird up` with the setup key.
  # Idempotent across both fresh installs and cold reboots:
  #   - Note: on first startup, `netbird service run` immediately generates a
  #     peer PrivateKey, writes `/var/lib/netbird/config.json`, and sets
  #     `daemonStatus = "NeedsLogin"` without connecting (`server.go:318-343`).
  #     So checking `config.json` for a PrivateKey is NOT proof of enrollment!
  #   - Instead we inspect `netbird status -j` -> `.daemonStatus`:
  #       * `"Connected"` / `"Connecting"`: the daemon is already registered
  #         and either connected or actively reconnecting in its own backoff
  #         loop (e.g. while `api.netbird.io` is temporarily unreachable on a
  #         reboot). Exit 0 so we don't pointlessly fail trying to re-submit
  #         the setup key.
  #       * `"NeedsLogin"` / `"LoginFailed"` / `"SessionExpired"`: peer needs
  #         registration; run `netbird up --setup-key-file`.
  #       * `"Idle"` or status unavailable: wait briefly for the daemon RPC
  #         socket / initial state transition before deciding.
  #
  # The module also offers `services.netbird.clients.<name>.login.setupKeyFile`
  # (it passes NB_SETUP_KEY_FILE to the daemon) which does the same thing —
  # this unit is kept as-is because moving enrollment onto the module option
  # changes boot ordering and credential handling on a live host, which is its
  # own change rather than part of a nixpkgs bump. The key is passed by file
  # path instead of interpolating it with $(cat …): no shell expansion
  # brittleness, and the secret never appears on the daemon's argv (visible to ps).
  systemd.services.netbird-enroll = {
    description = "NetBird first-boot enrollment";
    after = [ "netbird.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "netbird.service" ];
    wantedBy = [ "multi-user.target" ];
    # Disable start-limit throttling in [Unit] (systemd ignores
    # StartLimitIntervalSec inside [Service]): if api.netbird.io is unreachable
    # for >1h after a fresh-install boot, keep retrying every 30s until enrolled.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = "30s";
      TimeoutStartSec = "2min";
      ExecStart = pkgs.writeShellScript "netbird-enroll" ''
        set -euo pipefail
        # Fast path: wt0 already has an IPv4.
        if ${pkgs.iproute2}/bin/ip -4 addr show ${instance.netbird.interface} 2>/dev/null \
            | ${pkgs.gnugrep}/bin/grep -q 'inet '; then
          exit 0
        fi

        # Poll daemon status briefly so we don't race `netbird service run`
        # opening its unix socket or transitioning out of initial `Idle`.
        daemon_st=""
        for _ in $(seq 1 15); do
          status_json=$(${pkgs.coreutils}/bin/timeout 5 ${pkgs.netbird}/bin/netbird status -j 2>/dev/null || true)
          if [ -n "$status_json" ]; then
            daemon_st=$(printf '%s' "$status_json" | ${pkgs.jq}/bin/jq -r '.daemonStatus // ""' 2>/dev/null || true)
            case "$daemon_st" in
              Connected|Connecting|NeedsLogin|LoginFailed|SessionExpired)
                break
                ;;
            esac
          fi
          sleep 1
        done

        case "$daemon_st" in
          Connected|Connecting)
            # Already enrolled; daemon is connected or reconnecting on its own.
            exit 0
            ;;
          NeedsLogin|LoginFailed|SessionExpired)
            exec ${pkgs.netbird}/bin/netbird up --setup-key-file /run/secrets/netbird/setup-key
            ;;
          Idle)
            # An enrolled peer can sit in `Idle` briefly while waiting on OS
            # network readiness, whereas an explicit `netbird down` also leaves
            # it `Idle`: `netbird up` without a setup key starts the connection
            # loop if enrolled, and falls back to `--setup-key-file` if login
            # is required.
            ${pkgs.netbird}/bin/netbird up || \
              exec ${pkgs.netbird}/bin/netbird up --setup-key-file /run/secrets/netbird/setup-key
            ;;
          *)
            echo "netbird-enroll: daemon status unavailable (''${daemon_st:-empty}); will retry" >&2
            exit 1
            ;;
        esac
      '';
    };
  };

  # Helper used by other units that need the wt0 interface up before they can
  # bind / connect. Polls every second up to three minutes, then retries
  # indefinitely (`unitConfig.StartLimitIntervalSec = 0`): on 2026-12-22
  # NetBird couldn't reach api.netbird.io:443 for ~90 min after a reboot, so
  # any finite burst limit can be exhausted during a control-plane outage.
  systemd.services.wait-for-wt0 = {
    description = "Wait for NetBird interface ${instance.netbird.interface} to have an IPv4";
    # Order after the daemon (and enrollment) so a cold boot doesn't poll a
    # not-yet-started netbird. `wants` ensures pulling in wait-for-wt0 also
    # pulls in netbird-enroll on first boot.
    after = [ "netbird.service" "netbird-enroll.service" ];
    requires = [ "netbird.service" ];
    wants = [ "netbird-enroll.service" ];
    # Make sure wait-for-wt0 is always started on boot even if mount units fail
    # early, so `node_systemd_unit_state{name="wait-for-wt0.service"}` reflects
    # real mesh readiness and the retry loop runs to completion.
    wantedBy = [ "multi-user.target" ];
    # Must be in [Unit], not [Service], for systemd to honour it.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = "15s";
      ExecStart = pkgs.writeShellScript "wait-for-wt0" ''
        for _ in $(seq 1 180); do
          if ${pkgs.iproute2}/bin/ip -4 addr show ${instance.netbird.interface} 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep -q 'inet '; then
            exit 0
          fi
          sleep 1
        done
        echo "wt0 never came up after 180s (will retry)" >&2
        exit 1
      '';
    };
  };
}
