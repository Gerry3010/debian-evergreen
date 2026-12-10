#!/bin/bash
# debian-evergreen installer. Run as root on the server, from a checkout.
# See README.md for what each file does.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [options]

  --docker              Docker host: never upgrade or restart docker/containerd unattended
  --ci-runner           CI runner: reboot only when no job is running (reboot-when-idle)
  --watch               install update-watch (daily check, weekly report)
  --lists-times T1,T2   when apt refreshes its package lists   (default 03:50,15:50)
  --install-time T      when unattended-upgrades installs      (default 04:40)
  --reboot-time T       when a pending reboot happens          (default 05:30)
  --no-packages         do not apt-get install anything
  --uninstall           remove what this script installed (keeps /etc/default/*)
  -h, --help            this text

Times are HH:MM in the system time zone (UTC recommended). Running the script
again with other options rewrites the files; settings in /etc/default/ stay.
EOF
}

die() { echo "install.sh: $*" >&2; exit 1; }
is_time() { [[ $1 =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }

parts=(base)
lists_times="" install_time="" reboot_time=""
packages=1 uninstall=0
while [ $# -gt 0 ]; do
  case $1 in
    --docker) parts+=(docker) ;;
    --ci-runner) parts+=(ci-runner) ;;
    --watch) parts+=(watch) ;;
    --lists-times) lists_times=${2:?}; shift ;;
    --install-time) install_time=${2:?}; shift ;;
    --reboot-time) reboot_time=${2:?}; shift ;;
    --no-packages) packages=0 ;;
    --uninstall) uninstall=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

[ "$(id -u)" = 0 ] || die "run as root"
command -v apt-get >/dev/null || die "this is for Debian (apt-get not found)"
have_systemd=0
[ -d /run/systemd/system ] && have_systemd=1

# Files of one part, as paths relative to its tree (etc/..., usr/...).
files_of() { (cd "$here/$1" && find . -type f | sed 's|^\./||' | sort); }

if [ "$uninstall" = 1 ]; then
  if [ "$have_systemd" = 1 ]; then
    systemctl disable --now reboot-when-idle.timer update-watch-daily.timer update-watch-weekly.timer 2>/dev/null || true
  fi
  for part in base docker ci-runner watch; do
    while read -r f; do
      case $f in etc/default/*) echo "kept /$f"; continue ;; esac
      if [ -e "/$f" ]; then rm -f "/$f"; echo "removed /$f"; fi
    done < <(files_of "$part")
  done
  rmdir /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d 2>/dev/null || true
  if id update-watch >/dev/null 2>&1; then
    userdel update-watch && echo "removed system user update-watch"
  fi
  rm -rf /var/lib/update-watch
  [ "$have_systemd" = 1 ] && systemctl daemon-reload
  echo "Done. unattended-upgrades and needrestart stay installed with Debian's defaults."
  exit 0
fi

for t in ${lists_times//,/ } $install_time $reboot_time; do
  is_time "$t" || die "not a time (HH:MM): $t"
done
eff_install=${install_time:-04:40}
eff_reboot=${reboot_time:-05:30}
if [[ ! $eff_install < $eff_reboot ]]; then
  echo "warning: reboot time $eff_reboot is not after install time $eff_install;" \
       "a reboot then waits until the next day" >&2
fi

if [ "$packages" = 1 ]; then
  pkgs=(unattended-upgrades needrestart)
  [[ " ${parts[*]} " == *" watch "* ]] && pkgs+=(curl)
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}"
fi

fresh_defaults=()
for part in "${parts[@]}"; do
  while read -r f; do
    dest="/$f"
    if [[ $dest == /etc/default/* ]] && [ -e "$dest" ]; then
      echo "kept $dest (your settings)"
      continue
    fi
    mode=0644
    [[ $dest == /usr/local/bin/* || $dest == /usr/local/sbin/* ]] && mode=0755
    install -D -m "$mode" "$here/$part/$f" "$dest"
    [[ $dest == /etc/default/* ]] && fresh_defaults+=("$dest")
    echo "wrote $dest"
  done < <(files_of "$part")
done

# Times.
if [ -n "$lists_times" ]; then
  {
    echo "# debian-evergreen: refresh the package lists at fixed times."
    echo "# The empty OnCalendar= clears Debian's randomised default."
    echo "[Timer]"
    echo "OnCalendar="
    for t in ${lists_times//,/ }; do echo "OnCalendar=*-*-* $t"; done
    echo "RandomizedDelaySec=10m"
  } > /etc/systemd/system/apt-daily.timer.d/override.conf
fi
if [ -n "$install_time" ]; then
  sed -i "s/^OnCalendar=\*-\*-\* .*/OnCalendar=*-*-* $install_time/" \
    /etc/systemd/system/apt-daily-upgrade.timer.d/override.conf
fi
if [ -n "$reboot_time" ]; then
  sed -i "s/^Unattended-Upgrade::Automatic-Reboot-Time .*/Unattended-Upgrade::Automatic-Reboot-Time \"$reboot_time\";/" \
    /etc/apt/apt.conf.d/52unattended-upgrades-local
  [ -e /etc/systemd/system/reboot-when-idle.timer ] && \
    sed -i "s/^OnCalendar=.*/OnCalendar=*-*-* $reboot_time/" /etc/systemd/system/reboot-when-idle.timer
fi

# On a Docker host the weekly report lists the runtime packages held back above.
if [[ " ${parts[*]} " == *" docker "* ]] && [[ " ${fresh_defaults[*]} " == *" /etc/default/update-watch "* ]]; then
  sed -i "s/^#HELD_PATTERN=/HELD_PATTERN=/" /etc/default/update-watch
fi

if [[ " ${parts[*]} " == *" watch "* ]] && ! id update-watch >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin update-watch
  echo "created system user update-watch"
fi

if [ "$have_systemd" = 1 ]; then
  systemctl daemon-reload
  systemctl restart apt-daily.timer apt-daily-upgrade.timer
  [[ " ${parts[*]} " == *" ci-runner "* ]] && systemctl enable --now reboot-when-idle.timer
  [[ " ${parts[*]} " == *" watch "* ]] && systemctl enable --now update-watch-daily.timer update-watch-weekly.timer
else
  echo "systemd is not running here; run 'systemctl daemon-reload' and enable the timers on the real system"
fi

cat <<'EOF'

Done. Check it:
  unattended-upgrade --dry-run -d        # what would be upgraded, which origins are allowed
  systemctl list-timers 'apt-daily*' 'update-watch*' 'reboot-when-idle*'
  apt-config dump | grep -i unattended   # the merged settings
EOF
[[ " ${parts[*]} " == *" watch "* ]] && echo "  Set NOTIFY in /etc/default/update-watch, then: systemctl start update-watch@weekly.service"
exit 0
