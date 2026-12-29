#!/bin/bash
# Guest script (bash) - migration inventory of a Linux VM. READ-ONLY. Sent through VMware Tools (Invoke-VMScript).
# Output: "##L##key=value" lines (a key may repeat, e.g. "if"); "##L##done=yes" last.
# __VARS__ is replaced by shell assignments (validated values): DISK_FULL_PCT.
__VARS__
set +e; set +o pipefail   # the portal wrapper starts with "set -eo pipefail"; these scripts handle errors themselves
[ "$(id -u)" = 0 ] || { echo 'ERROR: the guest account must be root or have passwordless sudo'; exit 3; }
export LC_ALL=C
p() { printf '##L##%s=%s\n' "$1" "$2"; }
have() { command -v "$1" >/dev/null 2>&1; }

p uid "$(id -u)"
[ -r /etc/os-release ] && . /etc/os-release
p os "${PRETTY_NAME:-unknown}"
p os_id "${ID:-}"
p os_like "${ID_LIKE:-}"
p os_version "${VERSION_ID:-}"
p kernel "$(uname -r)"
p hostname "$(hostname -s 2>/dev/null || hostname)"
p fqdn "$(timeout 5 hostname -f 2>/dev/null)"
p uptime_s "$(cut -d. -f1 /proc/uptime 2>/dev/null)"
if [ -s /etc/machine-id ]; then p machine_id present; else p machine_id missing; fi

# --- which network manager owns the configuration (first match wins)
mgr=unknown
if ls /etc/netplan/*.yaml >/dev/null 2>&1; then mgr=netplan
elif have nmcli && systemctl is-active --quiet NetworkManager 2>/dev/null; then mgr=NetworkManager
elif ls /etc/sysconfig/network-scripts/ifcfg-* >/dev/null 2>&1; then mgr=ifcfg
elif ls /etc/sysconfig/network/ifcfg-* >/dev/null 2>&1; then mgr=wicked
elif grep -hE '^[[:space:]]*iface[[:space:]]+' /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null | grep -vqE '^[[:space:]]*iface[[:space:]]+lo[[:space:]]'; then mgr=ifupdown
elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then mgr=systemd-networkd
fi
p net_mgr "$mgr"

# --- one line per interface with a global IPv4: name|mac|addresses|dynamic|gateway|dns|nm-connection
# DNS: per-link servers from resolvectl; else the real upstream servers (systemd-resolved stub 127.0.0.53 is never used).
upstream=$(awk '/^nameserver/ {print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null | grep -v '^127\.' | paste -sd, -)
[ -z "$upstream" ] && upstream=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | grep -v '^127\.' | paste -sd, -)
for ifc in $(ip -o -4 addr show scope global 2>/dev/null | awk '{print $2}' | sort -u); do
  mac=$(tr 'A-F' 'a-f' < "/sys/class/net/$ifc/address" 2>/dev/null)
  addrs=$(ip -o -4 addr show dev "$ifc" scope global 2>/dev/null | awk '{print $4}' | paste -sd, -)
  dyn=no
  ip -o -4 addr show dev "$ifc" scope global 2>/dev/null | grep -q ' dynamic ' && dyn=yes
  gw=$(ip -4 route show default dev "$ifc" 2>/dev/null | awk '/^default/ {print $3; exit}')
  dns=""
  if have resolvectl; then dns=$(resolvectl dns "$ifc" 2>/dev/null | sed 's/^[^:]*: *//' | tr ' ' '\n' | grep -E '^[0-9.]+$' | grep -v '^127\.' | paste -sd, -); fi
  [ -z "$dns" ] && dns="$upstream"
  conn=""
  have nmcli && conn=$(nmcli -g GENERAL.CONNECTION device show "$ifc" 2>/dev/null)
  printf '##L##if=%s|%s|%s|%s|%s|%s|%s\n' "$ifc" "$mac" "$addrs" "$dyn" "$gw" "$dns" "$conn"
done

# --- cloud-init
if have cloud-init; then
  if [ -f /etc/cloud/cloud-init.disabled ]; then p cloud_init disabled; else p cloud_init enabled; fi
else p cloud_init absent; fi

# --- Active Directory membership (sssd / winbind)
dom=none
if have realm && realm list 2>/dev/null | grep -q 'domain-name'; then
  dom="joined:$(realm list 2>/dev/null | awk '/domain-name/ {print $2; exit}')"
elif have wbinfo && wbinfo -t >/dev/null 2>&1; then dom="joined:winbind"
fi
p ad_join "$dom"
t=$(systemctl is-active sssd 2>/dev/null); p sssd "${t:-absent}"

# --- network mounts: mounted now, configured in fstab, and fstab ones that are NOT mounted
p net_mounts "$(awk '$3 ~ /^(nfs|nfs4|cifs|smbfs|glusterfs|ceph)$/ {print $2}' /proc/mounts 2>/dev/null | paste -sd';' -)"
fstab_net=$(grep -vE '^[[:space:]]*#' /etc/fstab 2>/dev/null | awk '$3 ~ /^(nfs|nfs4|cifs|smbfs|glusterfs|ceph)$/ || $4 ~ /_netdev/ {print $2}')
p fstab_net "$(printf '%s\n' $fstab_net | paste -sd';' -)"
miss=""
for m in $fstab_net; do mountpoint -q "$m" 2>/dev/null || miss="$miss;$m"; done
p fstab_unmounted "${miss#;}"
if have iscsiadm; then p iscsi_sessions "$(iscsiadm -m session 2>/dev/null | wc -l)"; else p iscsi_sessions 0; fi

# --- health
p disks_full "$(df -P -l -x tmpfs -x devtmpfs -x squashfs -x overlay -x iso9660 -x efivarfs 2>/dev/null | awk -v t="${DISK_FULL_PCT:-90}" 'NR>1 && $5+0>=t {print $6"="$5}' | paste -sd';' -)"
ts=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
[ -z "$ts" ] && ts=$(timedatectl 2>/dev/null | awk -F': ' '/synchronized/ {print $2; exit}')
p time_sync "${ts:-unknown}"
p failed_units "$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | paste -sd, -)"
t=$(systemctl is-active vmtoolsd 2>/dev/null); [ "$t" = active ] || t=$(systemctl is-active open-vm-tools 2>/dev/null)
p vmtools "${t:-unknown}"
t=$(systemctl is-active sshd 2>/dev/null); [ "$t" = active ] || t=$(systemctl is-active ssh 2>/dev/null)
p sshd "${t:-unknown}"
rb=no
[ -f /var/run/reboot-required ] && rb=yes
if have needs-restarting; then needs-restarting -r >/dev/null 2>&1; [ $? -eq 1 ] && rb=yes; fi
p reboot_required "$rb"
p listen_tcp "$(ss -tln 2>/dev/null | awk 'NR>1 {n=split($4,a,":"); print a[n]}' | grep -E '^[0-9]+$' | sort -nu | paste -sd, -)"
p done yes
