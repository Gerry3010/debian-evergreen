# debian-evergreen

Configuration and two small scripts that keep a Debian server patched without
anyone logging in. Security updates and point releases install every night.
Services that still run old libraries restart right after, and the machine
reboots in a fixed window when a new kernel or libc needs it. A separate watch
tells you when any of this stops happening.

Tested on Debian 13 (trixie) and Debian 12 (bookworm).

## What happens when

With the default times (all in the system time zone; UTC is recommended):

| Time | What |
|---|---|
| 03:50 and 15:50 | apt refreshes the package lists (`apt-daily.timer`) |
| 04:40 | unattended-upgrades installs what is allowed (`apt-daily-upgrade.timer`), then needrestart restarts the affected services |
| 05:30 | reboot, only if an upgrade left `/var/run/reboot-required` |
| 09:17 daily | `update-watch` checks that the steps above worked |
| 09:23 on Mondays | `update-watch` sends the weekly report |

The apt timers start up to 10 minutes late on purpose, so a fleet does not hit
the mirror at the same second.

## Quick start

```sh
git clone https://github.com/Gerry3010/debian-evergreen.git
cd debian-evergreen
sudo ./install.sh --watch
```

Then set `NOTIFY` in `/etc/default/update-watch` (see [update-watch](#update-watch))
and send yourself a first report:

```sh
sudo systemctl start update-watch@weekly.service
```

Options of `install.sh`:

| Option | Effect |
|---|---|
| `--docker` | Docker host: docker and containerd are never upgraded or restarted unattended |
| `--ci-runner` | CI runner: reboot only while no job is running |
| `--watch` | install `update-watch` |
| `--lists-times 03:50,15:50` | when apt refreshes its lists |
| `--install-time 04:40` | when unattended-upgrades installs |
| `--reboot-time 05:30` | when a pending reboot happens |
| `--no-packages` | do not `apt-get install` anything |
| `--uninstall` | remove what the script installed |

Running it again with other options rewrites the files. Your settings in
`/etc/default/` are kept.

## The files and why they exist

All files live next to Debian's own configuration and never edit it. That way
package upgrades can update Debian's files without asking about local changes,
and removing ours brings back the Debian defaults.

### `/etc/apt/apt.conf.d/21auto-upgrades-local`

Turns on the daily apt jobs: refresh the lists, download upgradable packages,
run unattended-upgrades, clean the package cache weekly. Debian's own
`20auto-upgrades` (written by `dpkg-reconfigure unattended-upgrades`) stays as
it is. Ours is read after it, so its values win.

### `/etc/apt/apt.conf.d/52unattended-upgrades-local`

Debian's `50unattended-upgrades` already allows the security archive and point
releases. This file adds `${distro_codename}-updates`, where Debian publishes
updates that should not wait for the next point release, such as time zone
data. Backports are left out: they bring new upstream versions, and you should
choose those yourself.

It also removes old kernels so `/boot` does not fill up, and turns on the
automatic reboot at a fixed time. Logged-in users do not stop the reboot, so
on a jump host an open SSH session ends at 05:30 when a reboot is due.

### `/etc/needrestart/conf.d/50-local.conf`

After an upgrade of a library such as openssl, daemons keep running the old
code until they restart. `$nrconf{restart} = 'a'` makes needrestart restart
them without asking, which is what you want when nobody is watching. Its own
defaults still skip a few services that are unsafe to restart in place (dbus,
systemd-logind and others); they pick up the new code at the next reboot.

### `/etc/systemd/system/apt-daily.timer.d/override.conf` and `apt-daily-upgrade.timer.d/override.conf`

Debian's defaults add a random delay of up to 12 hours to the list refresh
and up to an hour to the upgrade. Fixed times keep the order lists, install,
reboot, and let you stagger servers that depend on each other (see
[staggered windows](#staggered-windows)).

## Variants

### Docker hosts (`--docker`)

```
/etc/apt/apt.conf.d/53unattended-upgrades-docker   blacklist docker-* and containerd*
/etc/needrestart/conf.d/51-docker.conf             needrestart never restarts them
```

Restarting dockerd stops every container on the host unless Docker runs with
`live-restore`, and an upgrade of the Docker packages restarts it. needrestart
would do the same after a libc update. This variant keeps docker and
containerd out of both, and you upgrade the runtime by hand at a quiet moment:

```sh
sudo apt-get install --only-upgrade docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin
```

The weekly report of `update-watch` lists these packages when a new version is
waiting (the installer sets `HELD_PATTERN` for that).

One trap after a Docker upgrade with `live-restore`: containers that mount
`/var/run/docker.sock` (CI runners, Watchtower, Portainer) keep running, but
they still hold the old socket and can no longer reach Docker. Restart them.

### CI runners (`--ci-runner`)

```
/etc/apt/apt.conf.d/54unattended-upgrades-ci-runner   Automatic-Reboot "false"
/usr/local/sbin/reboot-when-idle                      the check
/etc/default/reboot-when-idle                         what counts as a job
/etc/systemd/system/reboot-when-idle.{service,timer}  runs it at the reboot time
```

The reboot of unattended-upgrades does not care about running jobs. On a CI
runner it is turned off, and `reboot-when-idle` takes over. When
`/var/run/reboot-required` exists, it checks every 10 minutes whether a job is
running and reboots as soon as none is. After `MAX_WAIT_MIN` (default 120) it
gives up until the next day. If that keeps happening, `update-watch` reports the
reboot after 48 hours.

What counts as a job is set in `/etc/default/reboot-when-idle`:

- `RUNNER_CONTAINERS`: the names of your runner containers. Any other running
  container counts as a job. This fits runners that start one container per
  job (Bitbucket, GitLab with the Docker executor).
- `WORKER_CONTAINERS`: runners whose jobs run inside the runner container
  (GitHub Actions). A job runs while `WORKER_PATTERN` (default `Runner.Worker`)
  matches a process in there.
- `BUSY_COMMAND`: any shell command that exits 0 while a job runs, for runners
  installed on the host, e.g. `pgrep -af Runner.Worker`.

### Staggered windows

When servers depend on each other, such as a database and its replica or two
nodes behind a load balancer, give each its own hour so they are never down
together:

```sh
# server a
sudo ./install.sh --lists-times 00:50,12:50 --install-time 01:40 --reboot-time 02:30
# server b
sudo ./install.sh --lists-times 01:50,13:50 --install-time 02:40 --reboot-time 03:30
# server c
sudo ./install.sh --lists-times 02:50,14:50 --install-time 03:40 --reboot-time 04:30
```

## update-watch

When unattended-upgrades stops working, because the disk is full or someone
disabled a timer, the server stops updating and nothing tells you.
`update-watch` runs as its own unprivileged user and checks three things every
day:

- apt refreshed its package lists within the last 48 hours,
- no security update has been waiting for more than 20 hours,
- no reboot (or newer installed kernel) has been pending for more than 48 hours.

It writes only when the result changes: once when something goes wrong, once
when it is fine again. On Mondays it always sends a short report, which also
proves the watch itself still runs. Example from a test container:

```
[report] web-1: weekly update report
Debian GNU/Linux 13 (trixie), kernel 7.0.14-linuxkit
Package lists refreshed: 0 h ago, last unattended run: 0 h ago
Waiting: 0 security, 0 other
Install by hand: nothing
Reboot: not needed
Up since: 2026-12-08 10:46:35
```

### Where messages go

Set `NOTIFY` in `/etc/default/update-watch`:

| `NOTIFY` | Needs | Sends |
|---|---|---|
| `stdout` (default) | nothing | only to the journal: `journalctl -u 'update-watch@*'` |
| `mail` | `MAIL_TO`, a working `/usr/sbin/sendmail` | a plain text mail |
| `webhook` | `WEBHOOK_URL` | `{"host", "status", "subject", "text"}` as JSON, or `{"text"}` with `WEBHOOK_FORMAT=slack` (Slack, Mattermost) |
| `ntfy` | `NTFY_URL` | the text to an ntfy topic, problems with high priority |
| `command` | `NOTIFY_COMMAND` | runs the command with the text on stdin, status and subject as `$1` and `$2` |

`status` is `problem`, `ok` or `report`. Tokens do not belong in
`/etc/default/update-watch`, which anyone on the box can read. Put header lines
such as `Authorization: Bearer ...` into a file readable only by the
`update-watch` user and point `WEBHOOK_HEADER_FILE` at it:

```sh
sudo install -d -m 700 -o update-watch /etc/update-watch
sudo install -m 600 -o update-watch /dev/stdin /etc/update-watch/headers <<'EOF'
Authorization: Bearer <token>
EOF
```

Thresholds, `HOST_LABEL` and `HELD_PATTERN` are in the same file. Variables
set in the environment override it, which makes test runs easy:

```sh
DRY_RUN=1 /usr/local/bin/update-watch weekly   # prints, sends nothing, keeps no state
```

## Check that it works

```sh
sudo unattended-upgrade --dry-run -d   # "Allowed origins are: ..." and "Initial blacklist: ..."
systemctl list-timers 'apt-daily*' 'update-watch*' 'reboot-when-idle*'
apt-config dump | grep -E 'Unattended-Upgrade|APT::Periodic'
```

After the first night:

```sh
less /var/log/unattended-upgrades/unattended-upgrades.log
less /var/log/unattended-upgrades/unattended-upgrades-dpkg.log   # includes what needrestart restarted
journalctl -u 'update-watch@*'
```

## What stays manual

Major releases, Debian 13 to 14 for example. The origin patterns use
`${distro_codename}`, so unattended-upgrades only ever installs from the
release you are running. Moving to the next one is your call:

1. Take a snapshot or backup.
2. Read the release notes of the new release.
3. Bring the current release fully up to date and reboot.
4. Change the codename in `/etc/apt/sources.list.d/debian.sources` (or
   `/etc/apt/sources.list`), then `apt update`, `apt upgrade --without-new-pkgs`
   and `apt full-upgrade`, as the release notes describe.
5. Reboot, run `unattended-upgrade --dry-run -d` and
   `systemctl start update-watch@weekly.service`.

The files of this repository need no change for a new release.

Use codenames (`trixie`) in your apt sources, not `stable`. On the day the next
release comes out, `stable` points to it, and unattended-upgrades finds nothing
it may install any more, security fixes included.

Also manual: the Docker runtime on Docker hosts, packages you put on hold with
`apt-mark hold` (both appear in the weekly report), backports, and third-party
repositories. To let unattended-upgrades install from a third-party repository,
look up its origin with `apt-cache policy` and add a line to
`Unattended-Upgrade::Origins-Pattern` in `52unattended-upgrades-local`.

## Uninstall

```sh
sudo ./install.sh --uninstall
```

This removes the files listed above, the `update-watch` user and its state.
`/etc/default/update-watch` and `/etc/default/reboot-when-idle` stay. The
packages unattended-upgrades and needrestart stay installed and fall back to
Debian's defaults.

## Tests

```sh
test/run.sh                 # Debian 13
test/run.sh debian:bookworm # Debian 12
```

The test installs everything with all variants in a throwaway container and
checks the merged apt settings, a dry run of unattended-upgrades, the daily
and weekly logic of `update-watch`, the webhook body and the uninstall. It
needs Docker. The container has no systemd, so timers and the service user are
not covered there.

## License

MIT, see [LICENSE](LICENSE).
