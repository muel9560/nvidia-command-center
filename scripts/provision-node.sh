#!/usr/bin/env bash
#
# provision-node.sh -- create the restricted `nvcc` poller account on a GPU node.
#
# Idempotent: safe to re-run against a node that is already provisioned, and
# safe to run against every node in the fleet in a loop. Re-running is how you
# roll a new key or push an updated agent.
#
# What it does on the target:
#   1. Creates group + user `nvcc` with fixed GID/UID so ownership is identical
#      fleet-wide (and matches the container, which keeps mounted-file
#      ownership sane).
#   2. Locks the password -- key-only, no console login.
#   3. Removes the account from sudo/wheel/admin/adm/docker/lxd if anything
#      ever put it there. `docker` matters most: membership there is root
#      equivalent, since you can bind-mount / into a privileged container.
#   4. Installs nvcc-node-agent as a root-owned forced command.
#   5. Writes authorized_keys with restrict + command= + optional from=, so the
#      key can only ever trigger that one agent, with no pty, no forwarding.
#   6. Drops /etc/sudoers.d/99-nvcc-deny (`nvcc ALL=(ALL) !ALL`). Belt and
#      braces: sudo already denies an unlisted user, but this survives someone
#      later adding a blanket %sudo grant -- sudoers is last-match-wins and 99-
#      sorts last.
#   7. Verifies: the allowed query runs, a disallowed command is refused, sudo
#      is denied, and the account holds no privileged groups.
#
# Usage:
#   ./provision-node.sh --pubkey ~/.ssh/nvcc_dashboard.pub \
#                       --admin kdm --from 172.16.1.10 \
#                       --host gpu01.mer.idahomuellers.net
#
#   # several at once
#   ./provision-node.sh --pubkey ~/.ssh/nvcc_dashboard.pub --admin kdm \
#       --from 172.16.1.10 --host gpu01... --host gpu02...
#
#   # on the node itself, as root
#   sudo ./provision-node.sh --pubkey /tmp/nvcc_dashboard.pub --local
#
# The admin account needs passwordless sudo on the target, or you'll be
# prompted per host.

set -euo pipefail

NVCC_USER=nvcc
NVCC_UID=10001
NVCC_GID=10001
AGENT_DEST=/usr/local/bin/nvcc-node-agent
PUBKEY=""
ADMIN="${USER:-root}"
SSH_PORT=22
FROM=""
SUDO_DENY=1
DRY_RUN=0
LOCAL=0
HOSTS=()

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
AGENT_SRC="$SCRIPT_DIR/nvcc-node-agent"

# `--` matters: the info() format starts with a dash, and bash 5.x printf
# parses that as an option flag without it.
die() { printf -- '!! %s\n' "$*" >&2; exit 1; }
info() { printf -- '-> %s\n' "$*"; }

usage() { sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --pubkey)        PUBKEY="${2:?--pubkey needs a path}"; shift 2 ;;
        --host)          HOSTS+=("${2:?--host needs a hostname}"); shift 2 ;;
        --admin)         ADMIN="${2:?--admin needs a username}"; shift 2 ;;
        --port)          SSH_PORT="${2:?--port needs a number}"; shift 2 ;;
        --user)          NVCC_USER="${2:?--user needs a name}"; shift 2 ;;
        --uid)           NVCC_UID="${2:?--uid needs a number}"; shift 2 ;;
        --gid)           NVCC_GID="${2:?--gid needs a number}"; shift 2 ;;
        --from)          FROM="${2:?--from needs an address or CIDR list}"; shift 2 ;;
        --no-sudo-deny)  SUDO_DENY=0; shift ;;
        --local)         LOCAL=1; shift ;;
        --dry-run)       DRY_RUN=1; shift ;;
        -h|--help)       usage ;;
        *)               die "unknown argument: $1 (try --help)" ;;
    esac
done

[ -n "$PUBKEY" ] || die "--pubkey is required"
[ -f "$PUBKEY" ] || die "public key not found: $PUBKEY"
[ -f "$AGENT_SRC" ] || die "agent not found next to this script: $AGENT_SRC"

case "$(head -c 4 "$PUBKEY")" in
    ssh-|ecds|sk-s) : ;;
    *) die "$PUBKEY does not look like an OpenSSH public key (did you point at the PRIVATE key?)" ;;
esac
grep -q "PRIVATE KEY" "$PUBKEY" && die "$PUBKEY is a PRIVATE key -- refusing"

if [ "$LOCAL" -eq 0 ] && [ ${#HOSTS[@]} -eq 0 ]; then
    die "give at least one --host, or --local to provision this machine"
fi

if [ -z "$FROM" ]; then
    cat >&2 <<'WARN'
!! No --from given, so the key will be accepted from ANY source address.
   Strongly consider --from <dashboard-host-ip>. The container egresses via
   its docker host, so use that host's LAN address (e.g. 172.16.1.10).
WARN
fi

# Fail before touching any node if the agent has drifted from server.py.
PAYLOAD_SHA="$(sh "$AGENT_SRC" --print-payload | shasum -a 256 2>/dev/null | awk '{print $1}' \
             || sh "$AGENT_SRC" --print-payload | sha256sum | awk '{print $1}')"
[ -n "$PAYLOAD_SHA" ] || die "could not hash the agent payload"

build_remote_script() {
    local agent_b64 key_b64
    agent_b64="$(base64 < "$AGENT_SRC" | tr -d '\n')"
    key_b64="$(base64 < "$PUBKEY" | tr -d '\n')"

    # Parameters are interpolated here; the logic below is single-quoted so
    # nothing in it expands locally.
    cat <<PARAMS
#!/bin/sh
set -eu
NVCC_USER='$NVCC_USER'
NVCC_UID='$NVCC_UID'
NVCC_GID='$NVCC_GID'
AGENT_DEST='$AGENT_DEST'
AGENT_B64='$agent_b64'
KEY_B64='$key_b64'
FROM='$FROM'
SUDO_DENY='$SUDO_DENY'
PAYLOAD_SHA='$PAYLOAD_SHA'
PARAMS

    cat <<'LOGIC'

die() { printf '   !! %s\n' "$*" >&2; exit 1; }
ok()  { printf '   ok %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "must run as root on the target (use --admin with sudo rights)"

# ---- 1. group + user -------------------------------------------------------
if getent group "$NVCC_USER" >/dev/null; then
    have_gid="$(getent group "$NVCC_USER" | cut -d: -f3)"
    if [ "$have_gid" != "$NVCC_GID" ]; then
        printf '   !! group %s exists with gid %s, wanted %s -- keeping existing\n' \
            "$NVCC_USER" "$have_gid" "$NVCC_GID" >&2
        NVCC_GID="$have_gid"
    else
        ok "group $NVCC_USER already gid $NVCC_GID"
    fi
else
    groupadd -g "$NVCC_GID" "$NVCC_USER"
    ok "created group $NVCC_USER gid $NVCC_GID"
fi

if id -u "$NVCC_USER" >/dev/null 2>&1; then
    have_uid="$(id -u "$NVCC_USER")"
    [ "$have_uid" = "$NVCC_UID" ] \
        && ok "user $NVCC_USER already uid $NVCC_UID" \
        || printf '   !! user %s exists with uid %s, wanted %s -- keeping existing\n' \
             "$NVCC_USER" "$have_uid" "$NVCC_UID" >&2
else
    # A real shell is required: sshd runs the forced command THROUGH the login
    # shell, so nologin would break polling. The restriction comes from the
    # forced command, not from the shell.
    useradd -u "$NVCC_UID" -g "$NVCC_GID" -m -d "/home/$NVCC_USER" -s /bin/sh \
            -c "nvidia-command-center metrics poller" "$NVCC_USER"
    ok "created user $NVCC_USER uid $NVCC_UID"
fi

# ---- 2. no password login --------------------------------------------------
usermod -L "$NVCC_USER" 2>/dev/null || true
ok "password locked (key-only)"

# ---- 3. strip privileged groups -------------------------------------------
for g in sudo wheel admin adm docker lxd root staff; do
    if id -nG "$NVCC_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "$g"; then
        gpasswd -d "$NVCC_USER" "$g" >/dev/null 2>&1 \
            && printf '   !! removed %s from privileged group: %s\n' "$NVCC_USER" "$g"
    fi
done
ok "groups: $(id -nG "$NVCC_USER" | tr ' ' ',')"

# ---- 4. forced-command agent ----------------------------------------------
umask 022
printf '%s' "$AGENT_B64" | base64 -d > "$AGENT_DEST.new"
chown root:root "$AGENT_DEST.new"
chmod 0755 "$AGENT_DEST.new"

got_sha="$(sh "$AGENT_DEST.new" --print-payload | sha256sum | awk '{print $1}')"
[ "$got_sha" = "$PAYLOAD_SHA" ] || die "agent payload hash mismatch after transfer"
mv "$AGENT_DEST.new" "$AGENT_DEST"
ok "installed $AGENT_DEST (root:root 0755, payload verified)"

# ---- 5. authorized_keys ----------------------------------------------------
HOME_DIR="$(getent passwd "$NVCC_USER" | cut -d: -f6)"
AK="$HOME_DIR/.ssh/authorized_keys"
mkdir -p "$HOME_DIR/.ssh"

KEYLINE_BODY="$(printf '%s' "$KEY_B64" | base64 -d | tr -d '\n')"
KEYBLOB="$(printf '%s' "$KEYLINE_BODY" | awk '{print $2}')"
[ -n "$KEYBLOB" ] || die "could not parse the public key"

OPTS="restrict,command=\"$AGENT_DEST\""
[ -n "$FROM" ] && OPTS="$OPTS,from=\"$FROM\""

MARKER='# nvidia-command-center poller -- managed by provision-node.sh'
touch "$AK"
# Drop every entry WE manage -- identified by our forced command, not by the
# key blob. Keying off the blob would only match the key being installed, so
# rotating to a new key would leave the old one authorized. Any hand-added
# entry without our command= option is preserved untouched.
grep -v -F "command=\"$AGENT_DEST\"" "$AK" 2>/dev/null | grep -v -F "$MARKER" > "$AK.new" || true
{
    printf '%s\n' "$MARKER"
    printf '%s %s\n' "$OPTS" "$KEYLINE_BODY"
} >> "$AK.new"
mv "$AK.new" "$AK"

chown -R "$NVCC_USER:$NVCC_GID" "$HOME_DIR/.ssh"
chmod 700 "$HOME_DIR/.ssh"
chmod 600 "$AK"
ok "authorized_keys written ($(grep -c . "$AK") lines)"
[ -n "$FROM" ] && ok "source restricted to $FROM" || printf '   !! no from= restriction\n'

# ---- 6. explicit sudo denial ----------------------------------------------
if [ "$SUDO_DENY" = "1" ] && [ -d /etc/sudoers.d ]; then
    SD=/etc/sudoers.d/99-nvcc-deny
    printf '# managed by provision-node.sh -- %s must never escalate\n%s ALL=(ALL) !ALL\n' \
        "$NVCC_USER" "$NVCC_USER" > "$SD.new"
    chmod 0440 "$SD.new"
    if visudo -cf "$SD.new" >/dev/null 2>&1; then
        mv "$SD.new" "$SD"
        ok "installed $SD"
    else
        rm -f "$SD.new"
        printf '   !! sudoers snippet failed validation, skipped\n' >&2
    fi
fi

# ---- 7. verification -------------------------------------------------------
printf '   -- verification --\n'

if command -v nvidia-smi >/dev/null 2>&1; then
    ok "nvidia-smi present"
else
    printf '   !! nvidia-smi NOT found -- GPU cards will be empty on this node\n' >&2
fi

if su -s /bin/sh -c "$AGENT_DEST --selftest" "$NVCC_USER" >/dev/null 2>&1; then
    ok "allowed query runs as $NVCC_USER"
else
    printf '   !! allowed query FAILED as %s\n' "$NVCC_USER" >&2
fi

if su -s /bin/sh -c "SSH_ORIGINAL_COMMAND='id; cat /etc/shadow' $AGENT_DEST" "$NVCC_USER" >/dev/null 2>&1; then
    printf '   !! DISALLOWED command was ACCEPTED -- investigate\n' >&2
else
    ok "disallowed command refused"
fi

if su -s /bin/sh -c "sudo -n true" "$NVCC_USER" >/dev/null 2>&1; then
    printf '   !! %s CAN sudo -- investigate\n' "$NVCC_USER" >&2
else
    ok "sudo denied"
fi

printf '   done: %s\n' "$(hostname)"
LOGIC
}

if [ "$DRY_RUN" -eq 1 ]; then
    info "dry run -- remote script follows"
    build_remote_script
    exit 0
fi

info "agent payload sha256: $PAYLOAD_SHA"

rc=0
if [ "$LOCAL" -eq 1 ]; then
    info "provisioning local machine"
    build_remote_script | sh || rc=1
else
    for h in "${HOSTS[@]}"; do
        info "provisioning $h (as $ADMIN)"
        if build_remote_script | ssh -p "$SSH_PORT" -o BatchMode=yes \
                -o StrictHostKeyChecking=accept-new "$ADMIN@$h" "sudo -p '' sh -s"; then
            :
        else
            printf '!! %s FAILED\n' "$h" >&2
            rc=1
        fi
    done
fi

[ "$rc" -eq 0 ] && info "all targets provisioned" || info "finished with failures"
exit "$rc"
