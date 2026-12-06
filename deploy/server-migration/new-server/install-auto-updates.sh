#!/bin/bash
# Run as:  sudo bash ~/ops/install-auto-updates.sh     (6 Dec 2026; safe to run again)
#
# 1. Daily security updates at 03:30 India time (downloads at 02:30), restarting the server
#    right after when one is needed (was: a random time around 06:00-07:00 server time,
#    10:30-11:30 India time, with the restart at 22:30 server time).
# 2. A monthly full update (Docker included) on the first Sunday of each month at 04:00 India
#    time: /usr/local/sbin/server-monthly-update, run by server-monthly-update.timer.
# 3. An email to srivaibhav14@gmail.com after each monthly update and after every restart:
#    server-update-report.service.
# Then it checks the setup and sends one test email.
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "Run it with sudo: sudo bash ~/ops/install-auto-updates.sh"; exit 1; }
SRC=/home/deploy/ops/server-monthly-update
[ -f "$SRC" ] || { echo "missing $SRC"; exit 1; }

echo "== 1/4 Daily security updates at 03:30 India time"
mkdir -p /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
cat > /etc/systemd/system/apt-daily.timer.d/india-night.conf <<'CONF'
# Package lists download at 02:30 India time (6 Dec 2026).
[Timer]
OnCalendar=
OnCalendar=*-*-* 02:30 Asia/Kolkata
RandomizedDelaySec=15m
CONF
cat > /etc/systemd/system/apt-daily-upgrade.timer.d/india-night.conf <<'CONF'
# Security updates install at 03:30 India time, outside opening hours (6 Dec 2026).
[Timer]
OnCalendar=
OnCalendar=*-*-* 03:30 Asia/Kolkata
RandomizedDelaySec=0
CONF
cat > /etc/apt/apt.conf.d/52-alpenglow-reboot <<'CONF'
// Restart after an automatic security update when one is needed, straight after the
// 03:30 India-time run (6 Dec 2026; was "22:30" server time).
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "now";
CONF

echo "== 2/4 Monthly full update and the after-restart email"
install -o root -g root -m 755 "$SRC" /usr/local/sbin/server-monthly-update
mkdir -p /var/lib/server-monthly-update
docker ps --format '{{.Names}}' | sort > /var/lib/server-monthly-update/containers
cat > /etc/systemd/system/server-monthly-update.service <<'CONF'
[Unit]
Description=Monthly full package update (Docker included), with restart if needed
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/server-monthly-update
TimeoutStartSec=2h
CONF
cat > /etc/systemd/system/server-monthly-update.timer <<'CONF'
[Unit]
Description=Monthly full update: first Sunday of the month, 04:00 India time
[Timer]
OnCalendar=Sun *-*-01..07 04:00 Asia/Kolkata
Persistent=false
[Install]
WantedBy=timers.target
CONF
cat > /etc/systemd/system/server-update-report.service <<'CONF'
[Unit]
Description=Email how the server and its apps came back after a restart
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/server-monthly-update report
TimeoutStartSec=15min
[Install]
WantedBy=multi-user.target
CONF
systemctl daemon-reload
systemctl enable --now server-monthly-update.timer >/dev/null 2>&1
systemctl enable server-update-report.service >/dev/null 2>&1
systemctl restart apt-daily.timer apt-daily-upgrade.timer

echo "== 3/4 Checking the setup"
systemd-analyze verify /etc/systemd/system/server-monthly-update.service /etc/systemd/system/server-monthly-update.timer /etc/systemd/system/server-update-report.service 2>&1 | grep -v '^$' || echo "   unit files: OK"
echo "   enabled: monthly timer $(systemctl is-enabled server-monthly-update.timer), after-restart email $(systemctl is-enabled server-update-report.service)"
apt-config dump | grep -E 'Automatic-Reboot' | sed 's/^/   /'
echo "   next runs (server time is Berlin; India is 4h30 ahead):"
systemctl list-timers apt-daily.timer apt-daily-upgrade.timer server-monthly-update.timer --no-pager | sed 's/^/   /'
echo "   test run of the automatic security updates (changes nothing):"
unattended-upgrade --dry-run 2>&1 | tail -2 | sed 's/^/   /'

echo "== 4/4 Sending a test email to srivaibhav14@gmail.com"
cat > /var/lib/server-monthly-update/test.txt <<'TXT'
Test email: automatic updates are set up on the server.

- Security updates: every day at 03:30 India time, restarting the server right after only when one is needed.
- Full update (Docker included): first Sunday of each month at 04:00 India time.
- You get an email after each monthly update and after every restart, saying whether PSS and AlpenGlow came back.
TXT
(
  # shellcheck disable=SC1090
  # envval() through the end of send_mail() (the helpers in between come along)
  . <(sed -n '/^envval()/,/^}$/p' /usr/local/sbin/server-monthly-update)
  MAIL_TO="srivaibhav14@gmail.com"
  ENVF=/home/deploy/projects/alpenglow-global/backend/.env
  REPORT=/var/lib/server-monthly-update/test.txt
  send_mail "[Server] Test: automatic updates are set up"
) | sed 's/^/   /'
echo "== Done"
