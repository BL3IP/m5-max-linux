#!/bin/bash
# on the laptop: install the check and the gate for good. usage: install-laptop.sh USER@MAC
set -euo pipefail; cd "$(dirname "$0")"; H=$1; U="m5-attest@$(systemd-escape "$H")"
MAC4=${H#*@}; LL=$(ssh -o BatchMode=yes "$H" "ip -6 -br addr show scope link | grep -oE 'fe80::[0-9a-f:]+' | head -1; tailscale ip" | xargs)
sudo install -m 755 m5-attest /usr/local/bin/; sudo install -m 755 m5-attest-gate /usr/local/sbin/
sudo mkdir -p /usr/local/share/aurora-platform; sudo cp -r ~/.local/share/aurora-platform/attestation /usr/local/share/aurora-platform/; sudo chown -R root:root /usr/local/share/aurora-platform
sed "s/^ADDRESSES=.*/ADDRESSES=\"$MAC4 $LL\"/" m5-attest-gate.conf | sudo install -m 644 /dev/stdin /etc/m5-attest-gate.conf
sudo install -m 644 m5-attest-gate.service "m5-attest@.service" "m5-attest@.timer" /etc/systemd/system/
sudo mkdir -p "/etc/systemd/system/m5-attest@.service.d"; printf '[Service]\nUser=%s\n' "$USER" | sudo tee "/etc/systemd/system/m5-attest@.service.d/user.conf" >/dev/null
systemctl --user disable --now "$U.timer" 2>/dev/null || true; rm -f ~/.config/systemd/user/m5-attest@.service ~/.config/systemd/user/m5-attest@.timer ~/.local/bin/m5-attest; systemctl --user daemon-reload
sudo restorecon -R /usr/local/bin/m5-attest /usr/local/sbin/m5-attest-gate /usr/local/share/aurora-platform /etc/systemd/system 2>/dev/null || true
sudo systemctl daemon-reload; sudo systemctl enable --now m5-attest-gate.service "$U.timer"
