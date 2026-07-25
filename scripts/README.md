# Node provisioning

The dashboard collects everything over SSH. These scripts create the account it
logs in as — `nvcc`, deliberately unprivileged and locked to a single command.

## The threat model

The dashboard needs to run one read-only query on every GPU node. It does not
need a shell, a pty, forwarding, or root. So the account gets none of them.

`nvidia-smi --query-gpu`, hwmon temperature files and `free(1)` are all readable
by an ordinary user, which is what makes this possible: **no privilege
escalation is required anywhere in the design.** Anything asking for sudo here
would be a bug, not a requirement.

## How the restriction works

`server.py` sends the *same* command string on every poll — one fixed 429-byte
payload (`_NODE_REMOTE`). That makes exact-match allowlisting viable, with no
argument-injection surface at all.

`authorized_keys` on each node holds:

```
restrict,command="/usr/local/bin/nvcc-node-agent",from="172.16.1.10" ssh-ed25519 AAAA... nvcc-dashboard
```

- **`command=`** — sshd ignores whatever the client asked for and runs the agent
  instead, stashing the request in `SSH_ORIGINAL_COMMAND`.
- **`restrict`** — denies pty, port forwarding, agent forwarding, X11, and
  `~/.ssh/rc`. OpenSSH 7.2+.
- **`from=`** — only the dashboard host may use the key. The container egresses
  via its docker host, so use that host's LAN address.

The agent then compares `SSH_ORIGINAL_COMMAND` byte-for-byte against its own
copy of the payload. On a match it runs **its own constant** — the client's
string is never evaluated, only compared. Anything else is logged to `authpriv`
and refused.

## Usage

```bash
# one node
./provision-node.sh --pubkey ~/.ssh/nvcc_dashboard.pub \
                    --admin kdm --from 172.16.1.10 \
                    --host gpu01.mer.idahomuellers.net

# several
./provision-node.sh --pubkey ~/.ssh/nvcc_dashboard.pub --admin kdm \
    --from 172.16.1.10 --host gpu01... --host gpu02...

# on the node itself
sudo ./provision-node.sh --pubkey /tmp/nvcc_dashboard.pub --local

# via make
make provision-node HOST=gpu01... PUBKEY=~/.ssh/nvcc_dashboard.pub FROM=172.16.1.10
```

`--dry-run` prints the remote script without executing it. The admin account
needs passwordless sudo on the target, or you'll be prompted per host.

## Re-running is the update path

The script is idempotent. Re-run it to rotate the key, push an updated agent, or
re-assert the restrictions on a node someone has since fiddled with. It replaces
every entry it manages (matched on `command="…"`, not on the key blob, so
rotation genuinely replaces rather than accumulates) and leaves any hand-added
key untouched.

## Payload drift

If a future `server.py` changes `_NODE_REMOTE`, the agent's copy no longer
matches and **every node fails closed** — no silent junk data. `make
verify-agent` checks this, and `make provision-node` depends on it, so a drifted
agent can't be deployed. After pulling an upstream `server.py`:

```bash
make verify-agent   # update scripts/nvcc-node-agent if it complains
```

## What the script verifies on each node

Every run ends with: the allowed query executes as `nvcc`; a disallowed command
is refused; `sudo -n` is denied; the account holds no privileged groups; and
`nvidia-smi` is present (warns if not — that node's GPU cards would be empty).

It also strips `nvcc` from `sudo`/`wheel`/`admin`/`adm`/`docker`/`lxd` if
anything ever added it. **`docker` is the one that matters most** — membership
there is root-equivalent, since you can bind-mount `/` into a privileged
container.

## Not covered

The optional RouterOS fabric switch is a different animal — no Unix account to
create. Restrict it with a read-only RouterOS user and an address allowlist on
the switch itself.
