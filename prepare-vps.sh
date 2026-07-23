#!/usr/bin/env bash
#
# prepare-vps — prepare a fresh Debian/Ubuntu VPS for Docker Compose projects.
#
# Interactive wizard (whiptail checkboxes) by default,
# non-interactive with --all (runs every default-on step).
# Idempotent — safe to re-run.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/vmpartner/prepare-vps/main/prepare-vps.sh | sudo bash
#   curl -fsSL <url> | sudo bash -s -- --all   # non-interactive
#
set -euo pipefail

# ===== Defaults (used with --all, prefilled in the wizard) =====
TIMEZONE="Europe/Moscow"
SWAP_SIZE_MB="2048"
HOSTNAME_NEW=""              # empty = keep current
ENABLE_OVERCOMMIT="0"        # 1 if you run Redis or similar
INTERNAL_NET="10.0.0.0/24"   # provider's internal network
MIGRATE_VERSION="v4.18.2"

# ===== Step registry: id|default|description =====
# To add a step: add a line here + a step_<id>() function below. That's it.
STEPS=(
  "base|on|Update packages, install base tools (curl, git, htop, tmux, ...)"
  "time|on|Timezone, hostname, chrony (NTP)"
  "swap|on|Create swapfile"
  "sysctl|on|Kernel tuning: BBR, network backlog, inotify, file limits"
  "limits|on|Raise nofile ulimit to 65535"
  "journald|on|Cap journald logs at 500 MB"
  "docker|on|Install Docker CE + daemon.json (log rotation, address pools)"
  "autoupdates|on|Unattended security upgrades"
  "noatime|on|Mount / with noatime"
  "ufw|on|If ufw is active, allow the internal network"
  "prune|on|Weekly 'docker system prune' cron job"
  "migrate|on|Install golang-migrate CLI"
)

log()  { echo -e "\n\033[1;32m==>\033[0m $*"; }
warn() { echo -e "\n\033[1;33m[!]\033[0m $*" >&2; }

# ---------- Steps ----------

step_base() {
  apt-get update -y
  apt-get full-upgrade -y
  apt-get install -y \
    ca-certificates curl gnupg \
    htop ncdu vim git tmux jq \
    chrony unattended-upgrades \
    rsync wget dnsutils net-tools
}

step_time() {
  if [[ -n "$HOSTNAME_NEW" ]]; then
    hostnamectl set-hostname "$HOSTNAME_NEW"
  fi
  timedatectl set-timezone "$TIMEZONE"
  systemctl enable --now chrony
}

step_swap() {
  [[ -f /swapfile ]] && return 0
  fallocate -l "${SWAP_SIZE_MB}M" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_SIZE_MB"
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
}

step_sysctl() {
  echo 'tcp_bbr' > /etc/modules-load.d/bbr.conf
  modprobe tcp_bbr || true

  local overcommit_line="# vm.overcommit_memory=1  # enable if you run Redis or similar"
  [[ "$ENABLE_OVERCOMMIT" == "1" ]] && overcommit_line="vm.overcommit_memory=1"

  cat > /etc/sysctl.d/99-vps-tuning.conf <<EOF
# Memory
vm.swappiness=10
${overcommit_line}

# Network — more open connections
net.core.somaxconn=4096
net.core.netdev_max_backlog=5000
net.ipv4.tcp_max_syn_backlog=4096
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=15
net.ipv4.ip_local_port_range=15000 65535

# BBR congestion control
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr

# Files and inotify (nodemon, vite, watchers in containers)
fs.file-max=2097152
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=512

# Auto-reboot on kernel panic / oops
kernel.panic=10
kernel.panic_on_oops=1

# For elasticsearch / clickhouse / redis-stack
vm.max_map_count=262144
EOF

  sysctl --system >/dev/null
  if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
    log "BBR active"
  else
    warn "BBR did not activate — check kernel (uname -r) and tcp_bbr module"
  fi
}

step_limits() {
  cat > /etc/security/limits.d/99-nofile.conf <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF
}

step_journald() {
  mkdir -p /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/00-size.conf <<'EOF'
[Journal]
SystemMaxUse=500M
SystemMaxFileSize=50M
EOF
  systemctl restart systemd-journald
}

step_docker() {
  if ! command -v docker &>/dev/null; then
    # ID and VERSION_CODENAME from os-release: works on Debian and Ubuntu alike
    . /etc/os-release
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/${ID}/gpg" | \
      gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi

  # - log rotation: keep /var/lib/docker/containers from eating the disk
  # - default-ulimits: containers get a sane nofile out of the box
  # - live-restore: containers survive daemon restarts
  # - default-address-pools: keep docker networks away from the provider's
  #   internal net. size=28 = /28 = 14 IPs per network, thousands of networks.
  mkdir -p /etc/docker
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "default-ulimits": {
    "nofile": { "Name": "nofile", "Hard": 65535, "Soft": 65535 }
  },
  "live-restore": true,
  "default-address-pools": [
    { "base": "172.20.0.0/16", "size": 28 },
    { "base": "172.21.0.0/16", "size": 28 }
  ]
}
EOF
  systemctl enable docker
  systemctl restart docker

  if docker info >/dev/null 2>&1; then
    log "Docker OK: $(docker --version), $(docker compose version)"
  else
    warn "Docker is not responding after restart — check journalctl -u docker"
  fi
}

step_autoupdates() {
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
}

step_noatime() {
  if ! grep -E '^\S+\s+/\s' /etc/fstab | grep -q noatime; then
    sed -ri 's|(^\S+\s+/\s+\S+\s+)([^ \t]+)|\1\2,noatime|' /etc/fstab
    log "Added noatime to / (applies after reboot)"
  fi
}

step_ufw() {
  # Firewall lives at the provider, but if ufw ends up active on the VM,
  # allow the internal network so inter-VM traffic isn't cut off.
  if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow from "$INTERNAL_NET" || true
  fi
}

step_prune() {
  cat > /etc/cron.weekly/docker-prune <<'EOF'
#!/bin/sh
/usr/bin/docker system prune -af --filter "until=168h" >/var/log/docker-prune.log 2>&1
EOF
  chmod +x /etc/cron.weekly/docker-prune
}

step_migrate() {
  curl -fsSL "https://github.com/golang-migrate/migrate/releases/download/${MIGRATE_VERSION}/migrate.linux-amd64.tar.gz" \
    | tar xz -C /usr/local/bin migrate
}

# ---------- Wizard ----------

selected() { grep -qx "$1" <<<"$SELECTED"; }

# whiptail reads the keyboard from /dev/tty directly —
# with `curl | bash` stdin is the script itself, not the terminal
input() { whiptail --inputbox "$1" 10 60 "$2" </dev/tty 3>&1 1>&2 2>&3; }

wizard() {
  command -v whiptail &>/dev/null || apt-get install -y whiptail

  local args=() s id def desc
  for s in "${STEPS[@]}"; do
    IFS='|' read -r id def desc <<<"$s"
    args+=("$id" "$desc" "$def")
  done

  SELECTED=$(whiptail --title "prepare-vps" --separate-output --checklist \
    "Select steps (space = toggle, enter = run)" 22 78 "${#STEPS[@]}" \
    "${args[@]}" </dev/tty 3>&1 1>&2 2>&3) || { echo "Cancelled."; exit 1; }

  if selected time; then
    TIMEZONE=$(input "Timezone" "$TIMEZONE")
    HOSTNAME_NEW=$(input "New hostname (empty = keep current)" "$HOSTNAME_NEW")
  fi
  if selected swap; then
    SWAP_SIZE_MB=$(input "Swap size, MB" "$SWAP_SIZE_MB")
  fi
  if selected sysctl; then
    if whiptail --defaultno --yesno "Enable vm.overcommit_memory=1?\n(needed for Redis and similar)" 10 60 </dev/tty; then
      ENABLE_OVERCOMMIT="1"
    fi
  fi
}

# ---------- Main ----------

main() {
  if [[ $EUID -ne 0 ]]; then
    echo "Run as root (sudo)" >&2
    exit 1
  fi
  export DEBIAN_FRONTEND=noninteractive

  if [[ "${1:-}" == "--all" ]]; then
    SELECTED=$(for s in "${STEPS[@]}"; do
      IFS='|' read -r id def _ <<<"$s"
      [[ "$def" == "on" ]] && echo "$id"
    done; true)
  else
    if ! ( : </dev/tty ) 2>/dev/null; then
      echo "No TTY for the wizard. Run non-interactively:" >&2
      echo "  curl -fsSL <url> | sudo bash -s -- --all" >&2
      exit 1
    fi
    wizard
  fi

  local s id def desc
  for s in "${STEPS[@]}"; do
    IFS='|' read -r id def desc <<<"$s"
    selected "$id" && { log "$desc"; "step_$id"; }
  done

  log "DONE. Reboot recommended: reboot"
}

main "$@"
