{ pkgs, instance, ... }:
{
  # NetBird agent. Joins the mesh on first boot using a setup key from sops.
  # Hosted free tier; auto NAT traversal + identity-based peers + ACLs in the
  # NetBird dashboard.
  services.netbird.enable = true;

  sops.secrets."netbird/setup-key" = {
    mode = "0400";
    owner = "root";
  };

  # Enrollment: a custom oneshot that runs `netbird up` with the setup key.
  # Idempotent: the script exits early once wt0 has an IPv4, so every boot
  # after the first is a no-op.
  # The module also offers `services.netbird.clients.<name>.login.setupKeyFile`
  # (it passes NB_SETUP_KEY_FILE to the daemon) which does the same thing —
  # this unit is kept as-is because moving enrollment onto the module option
  # changes boot ordering and credential handling on a live host, which is its
  # own change rather than part of a nixpkgs bump. The key is passed by file
  # path instead of interpolating it with $(cat …): no shell expansion
  # brittleness, and the secret never appears on the daemon's argv (visible to ps).
  systemd.services.netbird-enroll = {
    description = "NetBird first-boot enrollment";
    after = [ "netbird.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "netbird-enroll" ''
        set -e
        # If wt0 already has an IP, we're already enrolled.
        if ${pkgs.iproute2}/bin/ip -4 addr show ${instance.netbird.interface} 2>/dev/null \
            | ${pkgs.gnugrep}/bin/grep -q 'inet '; then
          exit 0
        fi
        ${pkgs.netbird}/bin/netbird up --setup-key-file /run/secrets/netbird/setup-key
      '';
    };
  };

  # Helper used by other units that need the wt0 interface up before they can
  # bind / connect. Polls every second up to three minutes, then retries: a
  # slow NetBird handshake at boot (observed >60s after a reboot) should not
  # take the whole stack down with it.
  systemd.services.wait-for-wt0 = {
    description = "Wait for NetBird interface ${instance.netbird.interface} to have an IPv4";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = "15s";
      StartLimitIntervalSec = "10min";
      StartLimitBurst = 10;
      ExecStart = pkgs.writeShellScript "wait-for-wt0" ''
        for i in $(seq 1 180); do
          if ${pkgs.iproute2}/bin/ip -4 addr show ${instance.netbird.interface} 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep -q 'inet '; then
            exit 0
          fi
          sleep 1
        done
        echo "wt0 never came up" >&2
        exit 1
      '';
    };
  };
}
