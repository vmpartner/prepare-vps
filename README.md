# prepare-vps

One script to turn a fresh **Debian/Ubuntu** VPS into a ready-to-go Docker Compose host.
Tuned for small machines (2 CPU / 4 GB RAM / 20 GB SSD) running a handful of containers.

Idempotent — safe to re-run at any time.

## Quick start

Interactive wizard (pick steps with checkboxes, enter your values):

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/vmpartner/prepare-vps/main/prepare-vps.sh)
```

Non-interactive — run everything with defaults:

```bash
curl -fsSL https://raw.githubusercontent.com/vmpartner/prepare-vps/main/prepare-vps.sh | sudo bash -s -- --all
```

## What it does

| Step | Description |
|------|-------------|
| `base` | `apt full-upgrade` + base tools: curl, git, htop, ncdu, vim, tmux, jq, rsync, dnsutils |
| `time` | Timezone, hostname, chrony (NTP) |
| `swap` | Swapfile (default 2 GB) with fstab entry |
| `sysctl` | BBR congestion control, network backlog, inotify limits, `vm.swappiness=10`, auto-reboot on kernel panic, `vm.max_map_count` for elasticsearch/clickhouse |
| `limits` | `nofile` ulimit → 65535 |
| `journald` | Cap systemd journal at 500 MB |
| `docker` | Docker CE from the official repo + `daemon.json`: log rotation, `live-restore`, default ulimits, custom address pools (`172.20.0.0/16`, `/28` per network — keeps clear of `10.0.0.0/24` provider internal nets) |
| `autoupdates` | Unattended security upgrades |
| `noatime` | `noatime` mount option on `/` |
| `ufw` | If ufw is active, allow the internal network (`10.0.0.0/24`) |
| `prune` | Weekly `docker system prune` cron (removes anything unused for 7+ days) |
| `migrate` | [golang-migrate](https://github.com/golang-migrate/migrate) CLI |

The wizard also asks for: timezone, hostname, swap size, and whether to enable
`vm.overcommit_memory=1` (needed for Redis).

Firewall and SSH hardening are assumed to be handled by your hosting provider.

## Requirements

- Debian 11+ or Ubuntu 20.04+ (anything with a [Docker CE repo](https://download.docker.com/linux/))
- root (run via `sudo`)

## Extending

Each step is a `step_<id>()` function. To add one:

1. Write a `step_myfeature()` function in the script.
2. Add one line to the `STEPS` array: `"myfeature|on|My feature description"`.

It shows up in the wizard automatically. `on`/`off` sets the default checkbox state
(and whether `--all` runs it).

## After running

Reboot to apply `noatime` and start clean:

```bash
sudo reboot
```
