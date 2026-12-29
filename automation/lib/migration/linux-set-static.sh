#!/bin/bash
# Guest script (bash) - change the primary static IPv4 of one interface with the tool that owns its configuration
# (netplan / NetworkManager / ifcfg / ifupdown). Backup first, verify after, automatic roll-back.
# __VARS__: MGR IFC MAC OLD_IP OLD_PFX OLD_MASK OLD_GW OLD_DNS NEW_IP NEW_PFX NEW_MASK NEW_GW NEW_DNS OTHERS BKROOT DRYRUN
# (every value is validated by the portal before it is written here; lists are space separated).
__VARS__
set +e; set +o pipefail   # the portal wrapper starts with "set -eo pipefail"; this script handles errors itself
[ "$(id -u)" = 0 ] || { echo 'ERROR: the guest account must be root or have passwordless sudo'; exit 3; }
export LC_ALL=C
p() { printf '##L##%s=%s\n' "$1" "$2"; }
have() { command -v "$1" >/dev/null 2>&1; }

has_addr() { ip -o -4 addr show dev "$IFC" 2>/dev/null | awk '{print $4}' | grep -qxF "$1/$2"; }
has_gw()   { ip -4 route show default dev "$IFC" 2>/dev/null | awk '/^default/ {print $3}' | grep -qxF "$1"; }

# The interface must still be what the portal read in the same job.
if [ "$(tr 'A-F' 'a-f' < "/sys/class/net/$IFC/address" 2>/dev/null)" != "$MAC" ]; then p status stale; p detail "interface $IFC does not have MAC $MAC any more - not changed"; p done yes; exit 0; fi
if ! has_addr "$OLD_IP" "$OLD_PFX"; then p status stale; p detail "$IFC no longer holds $OLD_IP/$OLD_PFX - not changed"; p done yes; exit 0; fi
case "$MGR" in NetworkManager|netplan|ifcfg|ifupdown) ;; *) p status unsupported; p detail "network manager '$MGR' is not changed automatically"; p done yes; exit 0 ;; esac
if [ "$DRYRUN" = yes ]; then p status would-change; p done yes; exit 0; fi

BK="$BKROOT/backup-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BK"; chmod 700 "$BKROOT" "$BK" 2>/dev/null
ERR=''
SAVED=''

run() {
  local out rc
  out=$("$@" 2>&1); rc=$?
  if [ $rc -ne 0 ]; then ERR="$1 $2 failed: $(printf '%s' "$out" | tail -n1 | cut -c1-200)"; fi
  return $rc
}

# ---------------------------------------------------------------- NetworkManager
nm_apply() {   # ip pfx mask gw dns
  local c addrs o
  c=$(nmcli -g GENERAL.CONNECTION device show "$IFC" 2>/dev/null)
  if [ -z "$c" ] || [ "$c" = "--" ]; then ERR='no NetworkManager connection is active on the interface'; return 1; fi
  addrs="$1/$2"; for o in $OTHERS; do addrs="$addrs,$o"; done
  run nmcli con mod "$c" ipv4.method manual ipv4.addresses "$addrs" ipv4.gateway "$4" ipv4.dns "$5" || return 1
  run nmcli con up "$c" || return 1
}
nm_rollback() { nm_apply "$OLD_IP" "$OLD_PFX" "$OLD_MASK" "$OLD_GW" "$OLD_DNS"; }

# ---------------------------------------------------------------- netplan
np_apply() {
  if ! have python3 || ! python3 -c 'import yaml' 2>/dev/null; then ERR='python3 with PyYAML is needed to edit netplan - change /etc/netplan by hand'; return 1; fi
  local out rc
  out=$(python3 - "$IFC" "$MAC" "$1" "$2" "$4" "$5" "$OTHERS" "$BK" <<'PY'
import sys, glob, shutil, os, yaml
ifc, mac, ip, pfx, gw, dns, others, bk = sys.argv[1:9]
d = os.environ.get('NETPLAN_DIR', '/etc/netplan')
found = None
for f in sorted(glob.glob(os.path.join(d, '*.yaml'))):
    with open(f) as fh:
        doc = yaml.safe_load(fh) or {}
    eth = (doc.get('network') or {}).get('ethernets') or {}
    for name, cfg in eth.items():
        cfg = cfg or {}
        m = str((cfg.get('match') or {}).get('macaddress') or '').lower()
        if name == ifc or cfg.get('set-name') == ifc or (m and m == mac.lower()):
            found = (f, doc, name, cfg)
if not found:
    print('NOTFOUND')
    sys.exit(2)
f, doc, name, cfg = found
os.makedirs(bk, exist_ok=True)
shutil.copy2(f, os.path.join(bk, os.path.basename(f)))
keep6 = [a for a in (cfg.get('addresses') or []) if isinstance(a, str) and ':' in a]
cfg['dhcp4'] = False
cfg['addresses'] = [ip + '/' + pfx] + [a for a in others.split() if a] + keep6
cfg.pop('gateway4', None)
routes = [r for r in (cfg.get('routes') or []) if str((r or {}).get('to', '')) not in ('default', '0.0.0.0/0')]
if gw:
    routes.append({'to': '0.0.0.0/0', 'via': gw})
if routes:
    cfg['routes'] = routes
else:
    cfg.pop('routes', None)
ns = cfg.get('nameservers') or {}
old6 = [a for a in (ns.get('addresses') or []) if ':' in str(a)]
servers = [s for s in dns.split() if s] + old6
if servers:
    ns['addresses'] = servers
else:
    ns.pop('addresses', None)
if ns:
    cfg['nameservers'] = ns
else:
    cfg.pop('nameservers', None)
eth = doc['network']['ethernets']
eth[name] = cfg
st = os.stat(f)
with open(f, 'w') as fh:
    yaml.safe_dump(doc, fh, default_flow_style=False)
os.chmod(f, st.st_mode & 0o777)
print('FILE=' + f)
PY
  ); rc=$?
  if [ $rc -ne 0 ]; then
    if [ "$out" = NOTFOUND ]; then ERR='the interface is not defined in /etc/netplan/*.yaml'; else ERR="editing netplan failed: $(printf '%s' "$out" | tail -n1 | cut -c1-200)"; fi
    return 1
  fi
  SAVED="${out#FILE=}"
  run netplan generate || return 1
  run netplan apply || return 1
}
np_rollback() {
  if [ -n "$SAVED" ] && [ -f "$BK/$(basename "$SAVED")" ]; then cp -p "$BK/$(basename "$SAVED")" "$SAVED"; netplan apply >/dev/null 2>&1; else return 1; fi
}

# ---------------------------------------------------------------- ifcfg (network-scripts)
ifcfg_apply() {
  local f="/etc/sysconfig/network-scripts/ifcfg-$IFC" i j d o
  if [ ! -f "$f" ]; then ERR="$f not found"; return 1; fi
  cp -p "$f" "$BK/"; SAVED="$f"
  sed -i -E '/^(BOOTPROTO|IPADDR[0-9]*|PREFIX[0-9]*|NETMASK[0-9]*|GATEWAY|DNS[0-9]+)=/d' "$f"
  {
    echo "BOOTPROTO=none"; echo "IPADDR=$1"; echo "PREFIX=$2"
    if [ -n "$4" ]; then echo "GATEWAY=$4"; fi
    i=1; for d in $5; do echo "DNS$i=$d"; i=$((i+1)); done
    j=1; for o in $OTHERS; do echo "IPADDR$j=${o%/*}"; echo "PREFIX$j=${o#*/}"; j=$((j+1)); done
  } >> "$f"
  ifdown "$IFC" >/dev/null 2>&1
  run ifup "$IFC" || return 1
}
ifcfg_rollback() {
  if [ -n "$SAVED" ] && [ -f "$BK/$(basename "$SAVED")" ]; then cp -p "$BK/$(basename "$SAVED")" "$SAVED"; ifdown "$IFC" >/dev/null 2>&1; ifup "$IFC" >/dev/null 2>&1; else return 1; fi
}

# ---------------------------------------------------------------- ifupdown (Debian)
ifd_apply() {
  local f
  if [ -n "$OTHERS" ]; then ERR='the interface has secondary addresses - ifupdown is not changed automatically in that case'; return 1; fi
  f=$(grep -lE "^[[:space:]]*iface[[:space:]]+$IFC[[:space:]]+inet[[:space:]]+static" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null | head -n1)
  if [ -z "$f" ]; then ERR="no 'iface $IFC inet static' stanza in /etc/network/interfaces*"; return 1; fi
  cp -p "$f" "$BK/"; SAVED="$f"
  awk -v ifc="$IFC" -v addr="$1" -v mask="$3" -v gw="$4" -v dns="$5" '
    $1=="iface" && $2==ifc && $3=="inet" { print; instanza=1
      print "    address " addr; print "    netmask " mask
      if (gw != "") print "    gateway " gw
      if (dns != "") print "    dns-nameservers " dns
      next }
    instanza && ($1=="address" || $1=="netmask" || $1=="gateway" || $1=="dns-nameservers" || $1=="broadcast" || $1=="network") { next }
    instanza && ($1=="iface" || $1=="auto" || $1=="allow-hotplug" || $1=="allow-auto" || $1=="source" || $1=="source-directory" || $1=="mapping") { instanza=0 }
    { print }' "$f" > "$f.new" && cat "$f.new" > "$f" && rm -f "$f.new"
  ifdown "$IFC" >/dev/null 2>&1
  run ifup "$IFC" || return 1
}
ifd_rollback() {
  if [ -n "$SAVED" ] && [ -f "$BK/$(basename "$SAVED")" ]; then cp -p "$BK/$(basename "$SAVED")" "$SAVED"; ifdown "$IFC" >/dev/null 2>&1; ifup "$IFC" >/dev/null 2>&1; else return 1; fi
}

# ---------------------------------------------------------------- check
verify() {   # ip pfx gw - the interface must have ip/pfx, and the default route via gw when a gateway is set
  local n
  for n in 1 2 3 4 5 6 7 8 9 10; do
    if has_addr "$1" "$2"; then
      if [ -z "$3" ] || has_gw "$3"; then return 0; fi
    fi
    sleep 2
  done
  return 1
}

case "$MGR" in
  NetworkManager) APPLY=nm_apply;      ROLLBACK=nm_rollback
                  for f in /etc/NetworkManager/system-connections/* /etc/sysconfig/network-scripts/ifcfg-*; do [ -f "$f" ] && cp -p "$f" "$BK/" 2>/dev/null; done ;;
  netplan)        APPLY=np_apply;      ROLLBACK=np_rollback ;;
  ifcfg)          APPLY=ifcfg_apply;   ROLLBACK=ifcfg_rollback ;;
  ifupdown)       APPLY=ifd_apply;     ROLLBACK=ifd_rollback ;;
esac

p backup "$BK"
if $APPLY "$NEW_IP" "$NEW_PFX" "$NEW_MASK" "$NEW_GW" "$NEW_DNS" && verify "$NEW_IP" "$NEW_PFX" "$NEW_GW"; then
  p status ok
  p ip "$(ip -o -4 addr show dev "$IFC" scope global | awk '{print $4}' | paste -sd, -)"
  if has_addr "$OLD_IP" "$OLD_PFX" && [ "$OLD_IP" != "$NEW_IP" ]; then p stale_old yes; fi
  if [ -n "$NEW_GW" ]; then if ping -c 2 -W 2 "$NEW_GW" >/dev/null 2>&1; then p gw_ping yes; else p gw_ping no; fi; fi
else
  [ -n "$ERR" ] || ERR='the interface did not get the new address / default route in time'
  p detail "$ERR"
  $ROLLBACK
  if verify "$OLD_IP" "$OLD_PFX" "$OLD_GW"; then p status rolledback; else p status failed; fi
fi
p done yes
