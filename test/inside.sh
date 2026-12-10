#!/bin/bash
# Runs inside the test container (see test/run.sh). No systemd there, so this
# checks files, merged apt settings, the dry run and update-watch itself.
set -euo pipefail

fail=0
ok()   { echo "ok   $*"; }
bad()  { echo "FAIL $*"; fail=1; }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }

apt-get update -qq
cp -r /src /tmp/evergreen
cd /tmp/evergreen

echo "--- install"
./install.sh --docker --ci-runner --watch \
  --lists-times 01:50,13:50 --install-time 02:40 --reboot-time 03:30 | sed 's/^/  /'

echo "--- files and settings"
dump=$(apt-config dump)
check "Origins-Pattern keeps Debian's security origin" grep -q 'Origins-Pattern:: "origin=Debian,codename=${distro_codename}-security' <<<"$dump"
check "Origins-Pattern adds -updates" grep -q 'Origins-Pattern:: "origin=Debian,codename=${distro_codename}-updates' <<<"$dump"
check "daily download and autoclean on" bash -c 'grep -q "Download-Upgradeable-Packages \"1\"" <<<"$1" && grep -q "AutocleanInterval \"7\"" <<<"$1"' _ "$dump"
check "no backports" bash -c '! grep -q backports <<<"$1"' _ "$dump"
check "blacklist has docker- and containerd" bash -c 'grep -q "Package-Blacklist:: \"docker-\"" <<<"$1" && grep -q "Package-Blacklist:: \"containerd\"" <<<"$1"' _ "$dump"
check "CI runner turns Automatic-Reboot off" grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' <<<"$dump"
check "reboot time 03:30" grep -q 'Automatic-Reboot-Time "03:30"' <<<"$dump"
check "lists timer 01:50 and 13:50" bash -c 'grep -q "^OnCalendar=\*-\*-\* 01:50" /etc/systemd/system/apt-daily.timer.d/override.conf && grep -q "^OnCalendar=\*-\*-\* 13:50" /etc/systemd/system/apt-daily.timer.d/override.conf'
check "install timer 02:40" grep -q '^OnCalendar=\*-\*-\* 02:40' /etc/systemd/system/apt-daily-upgrade.timer.d/override.conf
check "reboot-when-idle timer 03:30" grep -q '^OnCalendar=\*-\*-\* 03:30' /etc/systemd/system/reboot-when-idle.timer
check "needrestart restarts automatically" grep -q "restart} = 'a'" /etc/needrestart/conf.d/50-local.conf
check "needrestart config parses" perl -e '%nrconf=(); for (glob "/etc/needrestart/conf.d/*.conf") { do $_; die "$_: $@" if $@ }'
check "scripts are executable" test -x /usr/local/bin/update-watch -a -x /usr/local/sbin/reboot-when-idle
check "HELD_PATTERN switched on for Docker hosts" grep -q '^HELD_PATTERN=' /etc/default/update-watch
check "system user update-watch" id update-watch
check "bash -n on all scripts" bash -n /usr/local/bin/update-watch /usr/local/sbin/reboot-when-idle /tmp/evergreen/install.sh

echo "--- unattended-upgrade --dry-run -d"
if out=$(unattended-upgrade --dry-run -d 2>&1); then
  ok "dry run exits 0"
else
  bad "dry run failed"; echo "$out" | tail -20
fi
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
check "dry run allows the -updates origin" grep -q "codename=$codename-updates" <<<"$out"
check "dry run applies the blacklist" grep -qi "docker-" <<<"$out"

echo "--- update-watch"
export STATE_FILE=/tmp/uw.state
uw() { su -s /bin/bash update-watch -c "STATE_FILE=$STATE_FILE $*"; }
touch /tmp/uw.state; chown update-watch /tmp/uw.state
touch -d '3 days ago' /var/lib/apt/periodic/update-success-stamp 2>/dev/null || { mkdir -p /var/lib/apt/periodic; touch -d '3 days ago' /var/lib/apt/periodic/update-success-stamp; }
out=$(uw update-watch daily)
check "daily reports old package lists" grep -q 'apt lists last refreshed: 72 h ago' <<<"$out"
out=$(uw update-watch daily)
check "daily stays quiet while nothing changes" test -z "$out"
touch -d '50 hours ago' /var/run/reboot-required; echo libc6 > /var/run/reboot-required.pkgs
out=$(uw update-watch daily)
check "daily reports again when the reason changes" grep -q 'reboot pending for 50 h (libc6)' <<<"$out"
touch /var/lib/apt/periodic/update-success-stamp; rm -f /var/run/reboot-required
out=$(uw update-watch daily)
check "daily says when it is fine again" grep -q '\[ok\].*back on track' <<<"$out"
out=$(uw update-watch daily)
check "and then stays quiet" test -z "$out"
out=$(uw update-watch weekly)
check "weekly always reports" grep -q 'weekly update report' <<<"$out"
check "weekly names the release" grep -q 'Debian GNU/Linux' <<<"$out"
out=$(DRY_RUN=1 NOTIFY=webhook WEBHOOK_URL=http://127.0.0.1:9/x /usr/local/bin/update-watch weekly)
check "DRY_RUN prints instead of sending" grep -q 'weekly update report' <<<"$out"
check "unknown mode is refused" bash -c '! /usr/local/bin/update-watch hourly'

echo "--- webhook body"
# Receiver: stores the body of the first POST, answers 200, exits. Bare
# connections (the port probe below) are handled and ignored.
python3 - <<'PY' &
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        open("/tmp/hook.txt", "wb").write(body)
        H.done = True
        self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a): pass
H.done = False
srv = http.server.HTTPServer(("127.0.0.1", 18080), H)
srv.timeout = 5
for _ in range(12):
    if H.done:
        break
    srv.handle_request()
PY
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/18080) 2>/dev/null && break; sleep 0.1; done
NOTIFY=webhook WEBHOOK_URL=http://127.0.0.1:18080/hook STATE_FILE=/tmp/uw2.state /usr/local/bin/update-watch weekly || true
wait
body=$(tail -1 /tmp/hook.txt)
check "webhook body is valid JSON" python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["status"] in ("report","problem") and "weekly" in d["subject"] and "\n" in d["text"]' "$body"

echo "--- uninstall"
./install.sh --uninstall | sed 's/^/  /'
check "files are gone" bash -c '! ls /etc/apt/apt.conf.d/5[234]unattended-upgrades-* /usr/local/bin/update-watch /usr/local/sbin/reboot-when-idle 2>/dev/null | grep -q .'
check "settings in /etc/default stay" test -e /etc/default/update-watch
check "system user is gone" bash -c '! id update-watch' 
check "Debian's own 20auto-upgrades untouched" grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades

echo
[ "$fail" = 0 ] && echo "all checks passed" || { echo "SOME CHECKS FAILED"; exit 1; }
