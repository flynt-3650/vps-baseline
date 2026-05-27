#!/usr/bin/env bash
set -euo pipefail

# Baseline setup for a fresh Ubuntu VPS.
# Usage:
#   ./vps-baseline.sh          # SSH is on port 22
#   ./vps-baseline.sh 65500    # SSH is on a custom port

SSH_PORT="${1:-22}"
export DEBIAN_FRONTEND=noninteractive

c_red() { printf '\033[0;31m%s\033[0m\n' "$*" >&2; }
c_green() { printf '\033[0;32m%s\033[0m\n' "$*" >&2; }
c_yellow() { printf '\033[0;33m%s\033[0m\n' "$*" >&2; }
c_blue() { printf '\033[0;34m%s\033[0m\n' "$*" >&2; }

step() { echo >&2; c_blue "== $* =="; }
info() { c_green "  OK  $*"; }
warn() { c_yellow "  !!  $*"; }
fail() { c_red "  XX  $*"; exit 1; }

show_run_warning() {
  local confirm

  step "Read before running"
  c_yellow "This script is intended for a fresh Ubuntu VPS."
  echo
  echo "It erases/replaces:"
  echo "  - UFW rules via ufw --force reset"
  echo "  - /etc/fail2ban/jail.local"
  echo "  - /etc/apt/apt.conf.d/20auto-upgrades"
  echo "  - /etc/sysctl.d/99-vps-baseline.conf"
  echo
  echo "It reconfigures:"
  echo "  - apt packages via apt update/upgrade/install"
  echo "  - SSH banner"
  echo "  - fail2ban, UFW, sysctl/BBR, and unattended-upgrades"
  echo
  echo "It also makes the server:"
  echo "  - block all incoming ports except the selected SSH port"
  echo "  - restart SSH after validating sshd_config"
  echo "  - enable automatic unattended package upgrades"
  echo
  echo "Cancel with Ctrl+C if this VPS already hosts anything important."
  echo
  read -r -p "  Type FRESH VPS to continue: " confirm
  [[ "${confirm}" == "FRESH VPS" ]] || fail "Cancelled."
}

[[ "${EUID}" -eq 0 ]] || fail "Run as root."
[[ "${SSH_PORT}" =~ ^[0-9]+$ ]] || fail "Invalid SSH port: ${SSH_PORT}"
(( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || fail "Invalid SSH port: ${SSH_PORT}"

show_run_warning

if [[ -f /etc/os-release ]]; then
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || warn "Not Ubuntu; continuing, but this script is tuned for Ubuntu."
fi

step "Packages"
apt update
apt -o Dpkg::Options::="--force-confold" upgrade -y
apt install -y \
  ca-certificates \
  curl \
  fail2ban \
  git \
  htop \
  jq \
  logrotate \
  lsof \
  nano \
  unattended-upgrades \
  ufw \
  vim \
  wget
info "Packages installed."

step "Automatic security updates"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
info "unattended-upgrades enabled."

step "SSH"
cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%Y%m%d-%H%M%S)"
if grep -qE '^[#[:space:]]*DebianBanner[[:space:]]+' /etc/ssh/sshd_config; then
  sed -i -E 's/^[#[:space:]]*DebianBanner[[:space:]]+.*/DebianBanner no/' /etc/ssh/sshd_config
else
  printf '\nDebianBanner no\n' >> /etc/ssh/sshd_config
fi

/usr/sbin/sshd -t
systemctl restart ssh || systemctl restart sshd
info "SSH config validated. Current SSH port assumed: ${SSH_PORT}."

step "Fail2ban"
cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime              = 12h
findtime             = 30m
maxretry             = 3
bantime.increment    = true
bantime.rndtime      = 30m
bantime.maxtime      = 90d
bantime.factor       = 2
bantime.formula      = ban.Time * math.exp(float(ban.Count + 1) * banFactor) / math.exp(1 * banFactor)
bantime.overalljails = true
backend              = systemd

[recidive]
enabled  = true
bantime  = 1w
findtime = 12h

[sshd]
enabled = true
port    = ${SSH_PORT}
mode    = aggressive
EOF

systemctl enable --now fail2ban
systemctl restart fail2ban
info "Fail2ban active on SSH port ${SSH_PORT}."

step "Kernel"
cat > /etc/sysctl.d/99-vps-baseline.conf <<'EOF'
# Modern TCP defaults for small VPSes.
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.somaxconn=4096
net.ipv4.tcp_max_syn_backlog=8192

# Basic network hardening.
net.ipv4.tcp_syncookies=1
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv6.conf.all.accept_redirects=0
net.ipv6.conf.default.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0

# More open file descriptors for busy services.
fs.file-max=1000000
EOF

sysctl --system >/dev/null
if [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == "bbr" ]]; then
  info "BBR active."
else
  warn "BBR was requested but is not active."
fi

step "Firewall"
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow "${SSH_PORT}/tcp" >/dev/null
ufw --force enable >/dev/null
info "UFW enabled. Allowed: ${SSH_PORT}/tcp."

step "Verification"
echo "fail2ban:      $(systemctl is-active fail2ban)"
echo "ufw:           $(ufw status | head -n1)"
echo "congestion:    $(sysctl -n net.ipv4.tcp_congestion_control)"
echo "ssh port:      ${SSH_PORT}"
echo
warn "If this VPS uses a custom SSH port, run this script with that port: ./vps-baseline.sh <port>"
