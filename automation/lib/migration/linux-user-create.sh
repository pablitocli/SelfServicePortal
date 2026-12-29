#!/bin/bash
# Guest script (bash) - create / reset the migration break-glass sudo user. Contains a secret: sent as sensitive.
# __VARS__: U (user), MARK (ownership tag in the comment field), PWB64 (password, base64), TAKEOVER (yes|no),
#           GROUPS_PREF (sudo groups, space separated), DRYRUN (yes|no).
__VARS__
set +e; set +o pipefail   # the portal wrapper starts with "set -eo pipefail"; these scripts handle errors themselves
[ "$(id -u)" = 0 ] || { echo 'ERROR: the guest account must be root or have passwordless sudo'; exit 3; }
export LC_ALL=C
p() { printf '##L##%s=%s\n' "$1" "$2"; }
PW=$(printf '%s' "$PWB64" | base64 -d)
created=no

if getent passwd "$U" >/dev/null; then
  if getent passwd "$U" | cut -d: -f5 | grep -qF "$MARK"; then p state ours
  elif [ "$TAKEOVER" = yes ]; then p state existing-taken
  else p state foreign; p result skipped; p detail "an account named $U already exists and was not created by the portal"; p done yes; exit 0; fi
else
  if [ "$DRYRUN" = yes ]; then p state would-create; p result ok; p done yes; exit 0; fi
  if ! out=$(useradd -m -s /bin/bash -c "$MARK" "$U" 2>&1); then p result error; p detail "useradd failed: $(printf '%s' "$out" | tail -n1 | cut -c1-160)"; p done yes; exit 0; fi
  created=yes
  p state created
fi
if [ "$DRYRUN" = yes ]; then p result ok; p done yes; exit 0; fi

undo() {   # never leave a half-made account behind
  if [ "$created" = yes ]; then userdel -r -f "$U" >/dev/null 2>&1; rm -f "/etc/sudoers.d/90-ssp-migration-$U"; p undone yes; fi
}

if ! printf '%s:%s\n' "$U" "$PW" | chpasswd 2>/dev/null; then p result error; p detail 'chpasswd failed (password policy?)'; undo; p done yes; exit 0; fi
usermod -U "$U" 2>/dev/null
chage -M -1 -E -1 -I -1 "$U" 2>/dev/null

grp=""
for g in $GROUPS_PREF; do
  if getent group "$g" >/dev/null; then grp="$g"; break; fi
done
[ -n "$grp" ] && usermod -aG "$grp" "$U" 2>/dev/null

# The group only helps when sudoers grants it (SUSE ships wheel without a rule): check the real rights, else a drop-in.
sudo_ok=no
if sudo -l -U "$U" 2>/dev/null | grep -qE '\(ALL( : ALL)?\) (NOPASSWD: )?ALL'; then sudo_ok=yes; p group "$grp"
else
  f="/etc/sudoers.d/90-ssp-migration-$U"
  printf '%s ALL=(ALL) ALL\n' "$U" > "$f"; chmod 440 "$f"
  if command -v visudo >/dev/null 2>&1 && ! visudo -cf "$f" >/dev/null 2>&1; then rm -f "$f"; p group none
  else p group sudoers.d; sudo -l -U "$U" 2>/dev/null | grep -qE '\(ALL( : ALL)?\) (NOPASSWD: )?ALL' && sudo_ok=yes; fi
fi
p sudo "$sudo_ok"
if command -v sshd >/dev/null 2>&1; then
  t=$(sshd -T 2>/dev/null)
  p ssh_password "$(printf '%s\n' "$t" | awk '/^passwordauthentication / {print $2}')"
  p ssh_allowusers "$(printf '%s\n' "$t" | awk '/^allowusers / {sub(/^allowusers /,""); print}')"
else
  p ssh_password no-sshd
fi
if [ "$sudo_ok" = yes ]; then p result ok; else p result error; p detail 'the user has no sudo rights'; undo; fi
p done yes
