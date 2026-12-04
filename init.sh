#!/bin/bash
# Host initialization for the LSDB websites' service VM. Run as root; safe to re-run.
#
#   git clone <this repo> && cd middle-earth-lsdb
#   sudo ./init.sh
#   ./deploy.sh
#
# Only host-level concerns live here (checking the service account from IT's
# /root/VM.set, podman packages, the catalog storage mount, .env, and the
# timer that runs deploy.sh). Everything else belongs in the container
# images. The service account, SSH, and SELinux are provisioned by
# IT; this script does not change them.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$REPO_DIR/.env"
# Written by IT when the VM is provisioned and authoritative for the service
# account. tcsh syntax: `set VMUSER=astro-myservice`.
VM_SET=/root/VM.set
# Where the HATS catalogs live on this VM: IT's NFS mount of the catalog
# directory on the shire storage server (hats/catalogs there). compose.yaml
# bind-mounts it read-only into the container. Only its published/
# subdirectory is served: one symlink per public catalog, as
# https://data.lsdb.io/hats/<link name>/.
HATS_DIR=/service/hats-catalogs
# The service's read-write space on shire, also IT's NFS mount. Nothing uses
# it yet; it is here so the containers wait for it at boot (below) from the
# day something does.
SERVICE_DIR=/service/shire

WARNINGS=0
warn() { echo "WARNING: $*" >&2; WARNINGS=$((WARNINGS + 1)); }
die()  { echo "FATAL: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

# vmset NAME: the value of `set NAME=value` in VM.set, quotes removed. The
# file is parsed, never executed; lines of any other form are ignored.
vmset() {
    sed -n -E "s/^[[:space:]]*set[[:space:]]+$1=(\"([^\"]*)\"|'([^']*)'|([^[:space:]\"']*))[[:space:]]*\$/\2\3\4/p" \
        "$VM_SET" | tail -n 1
}
[ -r "$VM_SET" ] || die "$VM_SET not found. IT writes it when the VM is provisioned; it
       defines the service account (VMUSER, VMUID, VMGID). Ask PACS via help-astro@uw.edu."
SVC_USER="$(vmset VMUSER)"
SVC_UID="$(vmset VMUID)"
SVC_GID="$(vmset VMGID)"
VM_NAME="$(vmset VM)"
[[ "$SVC_USER" =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "VMUSER in $VM_SET is missing or not a user name: '$SVC_USER'"
[[ "$SVC_UID" =~ ^[0-9]+$ ]] || die "VMUID in $VM_SET is missing or not a number: '$SVC_UID'"
[[ "$SVC_GID" =~ ^[0-9]+$ ]] || die "VMGID in $VM_SET is missing or not a number: '$SVC_GID'"

# ── Service account ────────────────────────────────────────────────────────
echo "== Service account =="
# The container runs as this uid. On a production VM the secrets directory is
# on a shared NFS mount exported with root_squash, meaning root cannot read
# mode-0600 files -- only the service account can. IT provisions the account
# and names it in VM.set; the two must agree. See SECRETS.md for the
# production story.
account_fail() {
    echo "FATAL: $*" >&2
    echo "$VM_SET and the accounts on this VM disagree; ask PACS via help-astro@uw.edu." >&2
    exit 1
}
have_user="$(getent passwd "$SVC_USER" || true)"
[ -n "$have_user" ] || account_fail "user $SVC_USER does not exist"
have_uid="$(echo "$have_user" | cut -d: -f3)"
have_gid="$(echo "$have_user" | cut -d: -f4)"
[ "$have_uid" = "$SVC_UID" ] \
    || account_fail "user $SVC_USER has uid $have_uid, VM.set says $SVC_UID"
[ "$have_gid" = "$SVC_GID" ] \
    || account_fail "user $SVC_USER has primary gid $have_gid, VM.set says $SVC_GID"
echo "  ok   user $SVC_USER ($SVC_UID:$SVC_GID) from $VM_SET exists"

# ── Packages ────────────────────────────────────────────────────────────────
echo
echo "== Packages =="
need=()
command -v podman >/dev/null || need+=(podman)
command -v podman-compose >/dev/null || need+=(podman-compose)
# deploy.sh asks GitHub for the sites' commits with git, and checks a new
# container with curl.
command -v git  >/dev/null || need+=(git)
command -v curl >/dev/null || need+=(curl)
if [ ${#need[@]} -gt 0 ]; then
    rpm -q epel-release >/dev/null 2>&1 || dnf install -y epel-release
    dnf install -y "${need[@]}"
else
    echo "podman, podman-compose, git and curl already installed"
fi
podman --version

# A compose restart policy only survives reboot if this unit is enabled. It
# must also wait for the storage mounts: a container started before the
# storage is mounted sees an empty directory for as long as it runs, and
# podman-restart.service only waits for the network.
mkdir -p /etc/systemd/system/podman-restart.service.d
cat > /etc/systemd/system/podman-restart.service.d/lsdb-catalogs.conf <<UNIT
# Written by middle-earth-lsdb init.sh.
[Unit]
RequiresMountsFor=$HATS_DIR $SERVICE_DIR
After=remote-fs.target
UNIT
systemctl daemon-reload
systemctl enable --now podman-restart.service >/dev/null 2>&1 \
    && echo "podman-restart.service enabled" \
    || warn "could not enable podman-restart.service (containers won't restart at boot)"

# ── Catalog storage ─────────────────────────────────────────────────────────
echo
echo "== Catalog storage =="
# Mounting the share is IT's job; this only checks the result. The share is
# exported with root_squash, so look at it as the service account, which is
# who Apache in the container will be.
as_svc() { setpriv --reuid="$SVC_UID" --regid="$SVC_GID" --clear-groups "$@"; }
if ! as_svc test -d "$HATS_DIR"; then
    warn "$HATS_DIR does not exist or $SVC_USER cannot see it. The app container
         will not start without it. Is it mounted (findmnt $HATS_DIR)?"
elif ! as_svc test -r "$HATS_DIR" || ! as_svc test -x "$HATS_DIR"; then
    warn "$SVC_USER cannot read $HATS_DIR; /hats/ would answer 403"
elif ! as_svc test -d "$HATS_DIR/published"; then
    warn "$HATS_DIR/published does not exist, so /hats/ will answer 404. It is the
         list of public catalogs: a directory of relative symlinks, made on a
         machine that mounts shire, not here (see DEPLOY.md)."
elif [ -z "$(as_svc ls -A "$HATS_DIR/published" 2>/dev/null | head -n 1)" ]; then
    warn "$HATS_DIR/published is empty; /hats/ will list no catalogs"
else
    echo "  ok   $HATS_DIR is readable by $SVC_USER"
    echo "  ok   $(as_svc ls -A "$HATS_DIR/published" | wc -l | tr -d ' ') catalogs published in $HATS_DIR/published"
fi

# ── Compose environment ────────────────────────────────────────────────────
echo
echo "== Compose environment =="
FQDN="$(hostname -f 2>/dev/null || hostname)"
case "$FQDN" in
    *.*) ;;
    *)   warn "hostname '$FQDN' is not fully qualified; check DNS and /etc/hosts" ;;
esac
# VM.set's VM is IT's short name for this VM. Nothing here depends on it, but
# a mismatch means VM.set may have been copied from another VM.
SHORT="$(hostname -s | tr '[:upper:]' '[:lower:]')"
[ -z "$VM_NAME" ] || [ "$VM_NAME" = "$SHORT" ] \
    || warn "VM.set says VM=$VM_NAME but the hostname is $SHORT; is $VM_SET from this VM?"
# .env is gitignored and derived: rewritten on every run from VM.set and the
# hostname, so podman compose can read them. Re-run init.sh rather than
# editing it.
cat > "$ENV_FILE" <<EOF
# Written by init.sh on every run; don't edit.
SVC_USER=$SVC_USER
SVC_UID=$SVC_UID
SVC_GID=$SVC_GID
SVC_FQDN=$FQDN
HATS_DIR=$HATS_DIR
EOF
echo "  ok   SVC_USER=$SVC_USER SVC_UID=$SVC_UID SVC_GID=$SVC_GID written to $ENV_FILE"
echo "  ok   SVC_FQDN=$FQDN written to $ENV_FILE"
echo "  ok   HATS_DIR=$HATS_DIR written to $ENV_FILE"

# ── Automatic deploys ──────────────────────────────────────────────────────
echo
echo "== Automatic deploys =="
# A systemd timer runs `deploy.sh --if-changed` every minute, which
# deploys when a website's `production` branch has moved and otherwise does
# nothing. Its first run, a couple of minutes from now, is also what deploys
# on a new VM if nobody runs ./deploy.sh first.
for unit in lsdb-deploy.service lsdb-deploy.timer; do
    sed "s|@REPO_DIR@|$REPO_DIR|g" "$REPO_DIR/deploy/$unit" > "/etc/systemd/system/$unit"
done
systemctl daemon-reload
systemctl enable --now lsdb-deploy.timer >/dev/null 2>&1 \
    && echo "  ok   lsdb-deploy.timer enabled (journalctl -u lsdb-deploy)" \
    || warn "could not enable lsdb-deploy.timer; deploys will not be automatic"

echo
if [ "$WARNINGS" -gt 0 ]; then
    echo "init complete with $WARNINGS warning(s)."
else
    echo "init complete."
fi
echo "Next: ./deploy.sh"
