#!/bin/bash
# One-off (6 Dec 2026): install the waiting package updates and repair the automatic updates.
# Run as:  sudo bash ~/ops/update-server.sh
#
# Why: on 1 Dec an automatic "apt-get update" hung (a stalled download) and held apt's lock
# for days. While it ran, the daily update timers could not fire again ("Trigger: n/a"), and
# a manual update failed on the lock. Ubuntu's update jobs have no time limit by default;
# this script sets one, so a hung run is ended and the next day's run starts normally.
#
# The Docker update restarts every container (PSS and AlpenGlow) for about a minute; they
# all have restart=unless-stopped, and this script waits for them and reports.
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "Run it with sudo: sudo bash ~/ops/update-server.sh"; exit 1; }
before=$(docker ps --format '{{.Names}}' | sort)
echo "== 1/5 Running containers before: $(echo "$before" | wc -l)"

echo "== 2/5 Ending the stuck update job and giving the update jobs a time limit"
systemctl stop apt-daily.service apt-daily-upgrade.service 2>/dev/null
pkill -f apt.systemd.daily 2>/dev/null
pkill -x apt-get 2>/dev/null
sleep 3
mkdir -p /etc/systemd/system/apt-daily.service.d /etc/systemd/system/apt-daily-upgrade.service.d
cat > /etc/systemd/system/apt-daily.service.d/timeout.conf <<'CONF'
[Service]
TimeoutStartSec=1h
CONF
cat > /etc/systemd/system/apt-daily-upgrade.service.d/timeout.conf <<'CONF'
[Service]
TimeoutStartSec=3h
CONF
cat > /etc/apt/apt.conf.d/80-timeouts <<'CONF'
Acquire::http::Timeout "60";
Acquire::https::Timeout "60";
Acquire::Retries "3";
CONF
systemctl daemon-reload
echo "   limits set: download job 1 hour, install job 3 hours, each connection 60 seconds"
ps -eo pid,etime,cmd | grep -E 'apt-get|apt.systemd' | grep -v grep || echo "   no update job left running"

echo "== 3/5 Installing updates"
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=120 update -q || { echo "apt-get update failed, nothing installed"; exit 1; }
apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  -y -q --with-new-pkgs upgrade
echo "   apt finished with exit code $?"
echo "   still waiting (phased or held back): $(apt list --upgradable 2>/dev/null | tail -n +2 | wc -l)"

echo "== 4/5 Waiting for the containers to come back (up to 3 minutes)"
systemctl is-active --quiet docker || systemctl start docker
for i in $(seq 1 36); do
  [ "$(docker ps --format '{{.Names}}' | sort)" = "$before" ] && break
  sleep 5
done
missing=$(comm -23 <(echo "$before") <(docker ps --format '{{.Names}}' | sort))
if [ -n "$missing" ]; then
  echo "   not back by themselves, starting: $missing"
  docker start $missing
  sleep 20
fi
docker ps --format '   {{.Names}}  {{.Status}}' | sort

echo "== 5/5 Re-arming the automatic update timers"
systemctl restart apt-daily.timer apt-daily-upgrade.timer
systemctl list-timers apt-daily.timer apt-daily-upgrade.timer --no-pager
echo "   test run of the automatic security updates (changes nothing):"
unattended-upgrade --dry-run 2>&1 | tail -3
if [ -f /var/run/reboot-required ]; then
  echo "!! A reboot is needed to finish: $(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"
else
  echo "   no reboot needed"
fi
echo "== Done"
