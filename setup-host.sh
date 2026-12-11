#!/usr/bin/env bash
# One-time host setup for qshell. Safe to run again.
# Usage: sudo ./setup-host.sh
set -euo pipefail

if [[ $EUID -ne 0 || -z ${SUDO_USER:-} || $SUDO_USER == root ]]; then
  echo "Error: run this as a regular user through sudo: sudo ./setup-host.sh" >&2
  exit 1
fi

user_uid=$(id -u "$SUDO_USER")
user_gid=$(id -g "$SUDO_USER")

# Step 1: install Incus.
if [[ $(dpkg-query -W -f='${db:Status-Status}' incus 2>/dev/null) == installed ]]; then
  echo "[1/5] Skipped install: incus is already installed"
else
  apt-get install -y incus
  echo "[1/5] Installed incus"
fi

# Step 2: initialize Incus.
# Check each object separately. Preseed does not roll back on failure, and it
# fails when pool default already exists with another driver.
pool_driver=$(incus storage list --format csv --columns nD | awk -F, '$1 == "default" { print $2 }')
if [[ -n $pool_driver ]]; then
  echo "[2/5] Skipped storage pool: default already exists (driver: $pool_driver)"
else
  incus storage create default btrfs size=30GiB
  echo "[2/5] Created storage pool default (driver: btrfs, size: 30GiB)"
fi

network_names=$(incus network list --format csv --columns n)
if grep -qx incusbr0 <<<"$network_names"; then
  echo "[2/5] Skipped network: incusbr0 already exists"
else
  incus network create incusbr0 ipv4.address=auto ipv4.nat=true ipv6.address=none
  echo "[2/5] Created network incusbr0"
fi

profile_devices=$(incus profile device list default)
added_devices=()
if ! grep -qx root <<<"$profile_devices"; then
  incus profile device add default root disk path=/ pool=default
  added_devices+=(root)
fi
if ! grep -qx eth0 <<<"$profile_devices"; then
  incus profile device add default eth0 nic name=eth0 network=incusbr0
  added_devices+=(eth0)
fi
if [[ ${#added_devices[@]} -gt 0 ]]; then
  echo "[2/5] Added to default profile: ${added_devices[*]}"
else
  echo "[2/5] Skipped default profile: root and eth0 already exist"
fi

# Step 3: allow the user to run incus without sudo.
if [[ " $(id -nG "$SUDO_USER") " == *" incus-admin "* ]]; then
  echo "[3/5] Skipped group: $SUDO_USER is already in incus-admin"
else
  usermod -aG incus-admin "$SUDO_USER"
  echo "[3/5] Added $SUDO_USER to incus-admin; log out and back in to apply"
fi

# Step 4: let Incus map the user's own UID and GID into the container.
added_ranges=()
for target in "/etc/subuid:$user_uid" "/etc/subgid:$user_gid"; do
  file=${target%%:*}
  host_id=${target##*:}
  if ! awk -F: '$1 == "root" && $3 >= 65536 { found = 1 } END { exit !found }' "$file"; then
    echo "root:1000000:1000000000" >>"$file"
    added_ranges+=("$file root:1000000:1000000000")
  fi
  if ! grep -qxF "root:$host_id:1" "$file"; then
    echo "root:$host_id:1" >>"$file"
    added_ranges+=("$file root:$host_id:1")
  fi
done
if [[ ${#added_ranges[@]} -gt 0 ]]; then
  systemctl restart incus
  printf -v added_list '%s, ' "${added_ranges[@]}"
  echo "[4/5] Added ${added_list%, }; restarted incus"
else
  echo "[4/5] Skipped subuid/subgid: root ranges are already present"
fi

# Step 5: check only, never change firewall or Docker settings.
forward_rules=$(iptables -S FORWARD)
if grep -qx -- '-P FORWARD DROP' <<<"$forward_rules"; then
  echo "[5/5] Warning: iptables FORWARD policy is DROP; Docker may block outbound traffic from incusbr0." \
    'See "Prevent connectivity issues with Incus and Docker":' \
    "https://linuxcontainers.org/incus/docs/stable-6.0/howto/network_bridge_firewalld/#prevent-connectivity-issues-with-incus-and-docker" >&2
else
  echo "[5/5] Checked iptables: FORWARD policy is not DROP"
fi
