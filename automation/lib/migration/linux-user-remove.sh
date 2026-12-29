#!/bin/bash
# Guest script (bash) - remove the migration break-glass sudo user (only an account carrying the portal tag).
# __VARS__: U, MARK, FORCE (yes|no), DRYRUN (yes|no).
__VARS__
set +e; set +o pipefail   # the portal wrapper starts with "set -eo pipefail"; these scripts handle errors themselves
[ "$(id -u)" = 0 ] || { echo 'ERROR: the guest account must be root or have passwordless sudo'; exit 3; }
export LC_ALL=C
p() { printf '##L##%s=%s\n' "$1" "$2"; }

if ! getent passwd "$U" >/dev/null; then p result absent; p done yes; exit 0; fi
if ! getent passwd "$U" | cut -d: -f5 | grep -qF "$MARK" && [ "$FORCE" != yes ]; then p result foreign; p done yes; exit 0; fi
if [ "${SUDO_USER:-}" = "$U" ] || [ "$(logname 2>/dev/null)" = "$U" ]; then p result error; p detail 'this is the account running the script'; p done yes; exit 0; fi
if [ "$DRYRUN" = yes ]; then p result would-remove; p done yes; exit 0; fi

pkill -KILL -u "$U" 2>/dev/null
sleep 1
userdel -r -f "$U" >/dev/null 2>&1 || userdel -r "$U" >/dev/null 2>&1
rm -f "/etc/sudoers.d/90-ssp-migration-$U"
if getent passwd "$U" >/dev/null; then p result error; p detail 'userdel failed'; else p result removed; fi
p done yes
