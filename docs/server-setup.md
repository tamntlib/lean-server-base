# Ubuntu 24.04 VPS Hardening Baseline and Maintenance

Reusable hardening standard and operational runbook for Ubuntu 24.04+ VPS hosts (including Docker Swarm nodes) with public SSH access on port `22/tcp`.

## Design Policy

- **CIS Benchmark baseline:** Targets **CIS Ubuntu Linux 24.04 LTS Benchmark (v1.0.0)** across Sections `4.2` (UFW), `5.1` (SSH Server), `5.2` (Privilege Escalation / `sudo`), `5.3.2.2` & `5.3.3.1` (`pam_faillock`), `5.4.2.4` (`root` account lock), and `6.1` (Logging).
- **Maximum CIS-compliant bounds:** Wherever CIS defines a numeric range (for example `MaxAuthTries <= 4`, `LoginGraceTime <= 60`, `timestamp_timeout <= 15`, `deny <= 5`), this baseline selects the **most permissive compliant value** (`4`, `60`, `15`, `5`) to maximize usability without failing CIS checks.
- **Full CIS `5.1` SSH coverage by default:** Enforces all `22/22` controls in Section `5.1` (`20/20` Level 1 + `2/2` Level 2), including `5.1.8 DisableForwarding yes`. Operators who need **VS Code / Antigravity Remote-SSH** or SSH tunnels (`-L`/`-R`) on a specific host should review the Remote-SSH decision note in Section 3 before applying.
- **Clearly separated non-CIS supplements:** Controls outside CIS (key-only SSH, `PerSourceMaxStartups`, `/var/log/btmp` size cap, `unattended-upgrades`, and safe OS/Docker cleanup) are explicitly labeled as **Supplemental (Non-CIS)**. Neither `fail2ban` nor `ufw limit` is required.
- **Authority boundary:** Authoring or reading this runbook does not grant execution authority. Keep an active SSH session open until every SSH, `sudo`, and PAM change is verified in a fresh session, and confirm out-of-band provider console access before making live changes.

---

## Baseline Summary Matrix

| Area | CIS Control | Target Value | Classification |
| :--- | :--- | :--- | :--- |
| SSH config permissions | `5.1.1` (L1) | `0600 root:root` on `sshd_config` and `sshd_config.d/*.conf` | CIS |
| SSH host keys | `5.1.2`–`5.1.3` (L1) | Private `0600`, public `0644` (`root:root`) | CIS |
| SSH allowed users | `5.1.4` (L1) | `AllowUsers <admin-user>` | CIS |
| SSH login banner | `5.1.5` (L1) | `Banner /etc/issue.net` | CIS |
| SSH idle timeout | `5.1.7` (L1) | `ClientAliveInterval 300`, `ClientAliveCountMax 3` | CIS |
| SSH forwarding | `5.1.8` (L2) | `DisableForwarding yes` *(default; breaks Remote-SSH IDEs — see Section 3 note)* | CIS |
| SSH auth & crypto | `5.1.6`, `5.1.9`–`5.1.12`, `5.1.14`, `5.1.17`, `5.1.19`, `5.1.21`–`5.1.22` | Strong `Ciphers`/`KexAlgorithms`, `GSSAPIAuthentication no`, `HostbasedAuthentication no`, `IgnoreRhosts yes`, `LogLevel INFO`, `MaxSessions 10`, `PermitEmptyPasswords no`, `PermitUserEnvironment no`, `UsePAM yes` | CIS (Ubuntu 24.04 defaults; verify via `sshd -T`) |
| SSH grace time | `5.1.13` (L1) | `LoginGraceTime 60` *(CIS max `60`)* | CIS |
| SSH MACs | `5.1.15` (L1) | SHA-2 & `umac-128` only (drop `hmac-sha1*` and `umac-64*`) | CIS |
| SSH auth retries | `5.1.16` (L1) | `MaxAuthTries 4` *(CIS max `4`)* | CIS |
| SSH unauth startups | `5.1.18` (L1) | `MaxStartups 10:30:60` *(CIS max `10:30:60`)* | CIS |
| SSH root login | `5.1.20` (L1) | `PermitRootLogin no` *(after verifying non-root `<admin-user>` + `sudo`)* | CIS |
| `sudo` hardening | `5.2.1`–`5.2.7` (L1/L2) | `use_pty`, `logfile="/var/log/sudo.log"`, password required (no `NOPASSWD`, no `!authenticate`), `timestamp_timeout=15` *(CIS max `15`)*, `su` restricted via `pam_wheel.so` | CIS |
| Host firewall (`ufw`) | `4.2.1`–`4.2.7` (L1) | `ufw` enabled, no `iptables-persistent`, loopback configured, `default deny incoming/routed`, `default allow outgoing`, explicit `ufw allow 22/tcp` | CIS |
| Logging (`journald` + `logrotate`) | `6.1.1.1`–`6.1.1.3`, `6.1.2.3`–`6.1.2.4`, `6.1.3.8` | `journald` persistent + compressed + `SystemMaxUse=200M`; `logrotate.timer` active | CIS |
| PAM account lockout (`pam_faillock`) | `5.3.2.2`, `5.3.3.1.1`–`5.3.3.1.2` (L1), `5.3.3.1.3` (L2) | Enabled via `pam-auth-update`; `deny = 5` *(CIS max `5`)*, `unlock_time = 900` *(CIS min `900s`)*, `even_deny_root`, `root_unlock_time = 60` *(CIS min `60s`)* | CIS |
| Root account password | `5.4.2.4` (L1) | Locked & legacy hash cleared via `usermod -p '*' root` (`passwd -S root` → `L`, never `passwd -d`) | CIS |
| Key-only SSH | — | `PasswordAuthentication no`, `KbdInteractiveAuthentication no` | Supplemental (Non-CIS) |
| Per-IP startup cap | — | `PerSourceMaxStartups 5` *(OpenSSH 9.6 built-in)* | Supplemental (Non-CIS) |
| Failed login log cap | — | `/etc/logrotate.d/btmp` with `maxsize 50M`, `rotate 2` | Supplemental (Non-CIS) |
| Security auto-updates | — | `unattended-upgrades` (security origins only, `Automatic-Reboot "false"`) | Supplemental (Non-CIS) |
| Disk & Docker cleanup | — | Kernel `autoremove` preview, `apt clean`, `docker container/image prune` without `--volumes` | Supplemental (Non-CIS) |

---

## 1. Read-Only Pre-Flight

Run on the target host as `root` (or via `sudo`). Replace `<admin-user>` with the non-root administrative Linux user.

1. Check whether `<admin-user>` already exists and inspect its home directory and authorized keys (comments and key types only; never print private keys):

```bash
TARGET_USER="<admin-user>"
if getent passwd "$TARGET_USER" >/dev/null; then
  TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
  printf 'Exists: user=%s home=%s groups=%s\n' "$TARGET_USER" "$TARGET_HOME" "$(id -Gn "$TARGET_USER")"
  [ -f "$TARGET_HOME/.ssh/authorized_keys" ] && awk '{print NR, $1, $3}' "$TARGET_HOME/.ssh/authorized_keys" || printf 'No authorized_keys yet.\n'
else
  printf 'User %s does not exist yet.\n' "$TARGET_USER"
fi
```

2. Inspect current SSH effective settings, file permissions, UFW rules, services, kernels, and disk usage:

```bash
stat -c '%a %U:%G %n' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub 2>/dev/null || true
passwd -S root || true
sshd -T | grep -iE '^(allowusers|banner|ciphers|clientalivecountmax|clientaliveinterval|disableforwarding|gssapiauthentication|hostbasedauthentication|ignorerhosts|kexalgorithms|kbdinteractiveauthentication|logingracetime|loglevel|macs|maxauthtries|maxsessions|maxstartups|passwordauthentication|permitemptypasswords|permitrootlogin|permituserenvironment|persourcemaxstartups|pubkeyauthentication|usepam) ' | sort
ufw status verbose || true
systemctl is-active ssh ufw systemd-journald logrotate.timer || true
df -h /
ls -lh /var/log/btmp* 2>/dev/null || true
journalctl --disk-usage
uname -r
dpkg -l 'linux-image-*' | awk '/^ii/{print $2, $3}'
```

> **Ubuntu cloud-image pitfall (first-match-wins):** OpenSSH applies the **first** matching directive it reads. Cloud images commonly ship `/etc/ssh/sshd_config.d/50-cloud-init.conf` containing `PasswordAuthentication yes`, which overrides later files such as `60-cloudimg-settings.conf` (`PasswordAuthentication no`). Always verify effective values with `sshd -T` and place overrides in `00-hardening.conf`.

---

## 2. Non-Root Admin User and `sudo` Hardening (CIS `5.2`)

**Gate:** Before setting `PermitRootLogin no`, ensure `<admin-user>` exists, has a strong password (for `sudo` — CIS `5.2.4` prohibits `NOPASSWD`), belongs to the `sudo` group, and can log in via SSH key in a **fresh** session.

1. Create `<admin-user>` only if absent, grant `sudo`, and set its password interactively (never pass passwords on the command line or in logs):

```bash
TARGET_USER="<admin-user>"
if ! getent passwd "$TARGET_USER" >/dev/null; then
  if getent group "$TARGET_USER" >/dev/null; then
    adduser --gecos "" --ingroup "$TARGET_USER" "$TARGET_USER"
  else
    adduser --gecos "" "$TARGET_USER"
  fi
fi
usermod -aG sudo "$TARGET_USER"
```

2. Install the operator SSH public key into `<admin-user>`'s `authorized_keys` (resolving home via `getent passwd`):

```bash
TARGET_USER="<admin-user>"
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
install -d -m 0700 -o "$TARGET_USER" -g "$TARGET_USER" "$TARGET_HOME/.ssh"
install -m 0600 -o "$TARGET_USER" -g "$TARGET_USER" /dev/null "$TARGET_HOME/.ssh/authorized_keys"
printf '%s\n' "<ssh-ed25519-public-key>" >> "$TARGET_HOME/.ssh/authorized_keys"
```

3. Apply CIS `5.2.2`, `5.2.3`, and `5.2.6` (`use_pty`, dedicated `sudo` log file, `timestamp_timeout=15` — CIS max) in `/etc/sudoers.d/00-cis-sudo` and validate with `visudo -cf` before moving into place:

```bash
TMP_SUDO=$(mktemp)
cat > "$TMP_SUDO" <<'EOF'
Defaults use_pty
Defaults logfile="/var/log/sudo.log"
Defaults timestamp_timeout=15
EOF
chmod 0440 "$TMP_SUDO"
if visudo -cf "$TMP_SUDO"; then
  install -m 0440 -o root -g root "$TMP_SUDO" /etc/sudoers.d/00-cis-sudo && printf 'RECORDED: /etc/sudoers.d/00-cis-sudo installed.\n' || printf 'STOP: install failed.\n' >&2
else
  printf 'STOP: visudo validation failed; sudoers unchanged.\n' >&2
fi
rm -f "$TMP_SUDO"
```

4. Audit for forbidden `NOPASSWD` / `!authenticate` rules (CIS `5.2.4`–`5.2.5`):

```bash
grep -rnE 'NOPASSWD|!authenticate' /etc/sudoers /etc/sudoers.d/ 2>/dev/null || printf 'OK: no NOPASSWD or !authenticate entries found.\n'
```

5. Restrict `su` to an empty dedicated group (CIS `5.2.7`):

```bash
getent group sugroup >/dev/null || groupadd sugroup
if ! grep -Eq '^\s*auth\s+required\s+pam_wheel\.so\s+use_uid\s+group=sugroup' /etc/pam.d/su; then
  printf 'auth required pam_wheel.so use_uid group=sugroup\n' >> /etc/pam.d/su
fi
grep -n 'pam_wheel.so' /etc/pam.d/su
```

6. From your **local workstation**, confirm SSH key login as `<admin-user>` and verify `sudo` prompts for `<admin-user>`'s password before proceeding to Section 3:

```bash
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "<admin-user-server-alias>" "whoami && hostname && id -Gn"
ssh -t "<admin-user-server-alias>" "sudo -v && sudo id -u"
```

---

## 3. SSH Hardening (CIS `5.1` + Key-Only Supplement)

Keep your existing SSH session open throughout this section.

1. Create the login warning banner `/etc/issue.net` (CIS `5.1.5`):

```bash
cat > /etc/issue.net <<'EOF'
Authorized access only. All activity may be monitored and reported.
EOF
chmod 0644 /etc/issue.net
```

2. Write `/etc/ssh/sshd_config.d/00-hardening.conf` (precedes `50-cloud-init.conf`), lock down permissions to `0600 root:root` (CIS `5.1.1`), validate with `sshd -t`, and reload `ssh` (never `stop`):

```bash
TARGET_USER="<admin-user>"
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
# First-match SSH baseline (CIS Ubuntu 24.04 Section 5.1 22/22 max-permissive bounds + supplements)

# --- CIS 5.1 controls ---
PermitRootLogin no
AllowUsers ${TARGET_USER}
Banner /etc/issue.net
DisableForwarding yes
MaxAuthTries 4
MaxSessions 10
LoginGraceTime 60
ClientAliveInterval 300
ClientAliveCountMax 3
MaxStartups 10:30:60
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-512,hmac-sha2-256,umac-128@openssh.com
LogLevel INFO
GSSAPIAuthentication no
HostbasedAuthentication no
IgnoreRhosts yes
PermitEmptyPasswords no
PermitUserEnvironment no
UsePAM yes

# --- Supplemental (Non-CIS) ---
PasswordAuthentication no
KbdInteractiveAuthentication no
PerSourceMaxStartups 5
EOF
chown root:root /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf
chmod 0600 /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf
if sshd -t; then
  systemctl reload ssh && printf 'RECORDED: sshd syntax valid and reloaded.\n' || printf 'STOP: ssh reload failed.\n' >&2
else
  printf 'STOP: sshd -t failed; inspect /etc/ssh/sshd_config.d/00-hardening.conf before reloading.\n' >&2
fi
```

> **Operator decision — Remote-SSH IDEs and SSH tunnels (CIS `5.1.8`):** `DisableForwarding yes` turns off all TCP, Unix socket, agent, X11, and tunnel forwarding. Interactive `ssh`, `scp`/`sftp`, and `docker --context ssh://...` (`dial-stdio`) continue working, **but VS Code / Antigravity Remote-SSH and `ssh -L`/`-R` tunnels require local forwarding and will fail**. If this host needs Remote-SSH IDE access, explicitly opt into a CIS `5.1.8` (Level 2) deviation by replacing `DisableForwarding yes` with `DisableForwarding no` and restricting forwarding to local-only:
> `AllowTcpForwarding local`, `AllowStreamLocalForwarding local`, `AllowAgentForwarding no`, `X11Forwarding no`, `PermitTunnel no`, `GatewayPorts no`.

3. Read back effective `sshd -T` settings on the host:

```bash
sshd -T | grep -iE '^(allowusers|banner|clientalivecountmax|clientaliveinterval|disableforwarding|gssapiauthentication|hostbasedauthentication|ignorerhosts|kbdinteractiveauthentication|logingracetime|loglevel|macs|maxauthtries|maxsessions|maxstartups|passwordauthentication|permitemptypasswords|permitrootlogin|permituserenvironment|persourcemaxstartups|usepam) ' | sort
```

4. From your **local workstation** (keeping the existing host session open), verify `<admin-user>` key login succeeds and both password login and `root` login are rejected:

```bash
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "<admin-user-server-alias>" "whoami && hostname"
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o PubkeyAuthentication=no -o PreferredAuthentications=password "<admin-user-server-alias>" "true"
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "root@<server-host>" "true"
```

Expected result:

- First command succeeds with `<admin-user>` and exit code `0`.
- Second and third commands fail with `Permission denied (publickey).`

5. **Only after `<admin-user>` SSH key login and `sudo -v` succeed**, lock `root` and clear any provider-provisioned root password hash atomically (CIS `5.4.2.4`), and remove the unused `/root/.ssh/authorized_keys`:

```bash
usermod -p '*' root
rm -f /root/.ssh/authorized_keys
passwd -S root
```

> **Why `usermod -p '*'` (never `passwd -d`):** `usermod -p '*'` atomically clears any existing hash and locks `root` (`passwd -S root` reports `L`, matching a fresh Ubuntu install and satisfying CIS `5.4.2.4`), whereas `passwd -l` leaves the old hash behind `!` and `passwd -d` sets an empty password (`NP`), which fails CIS `5.4.2.4`. For provider VNC console access, log in as `<admin-user>` and run `sudo -i` (use the provider's Rescue ISO if the OS drops into single-user emergency mode). If you ever need to set a `root` password again, run `sudo passwd root`.

### Rollback (SSH)

Using the still-open session (or provider console), remove `/etc/ssh/sshd_config.d/00-hardening.conf`, run `sshd -t`, and reload `ssh`:

```bash
rm -f /etc/ssh/sshd_config.d/00-hardening.conf && sshd -t && systemctl reload ssh
```

---

## 4. Host Firewall (`ufw`, CIS `4.2`)

Ensures UFW meets CIS `4.2.1`–`4.2.7` with public SSH on `22/tcp` explicitly allowed (`ALLOW` satisfies CIS `4.2.6` without tripping rapid SSH scripts).

1. Verify `ufw` is installed and `iptables-persistent` is absent (CIS `4.2.1`–`4.2.2`):

```bash
DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ufw
dpkg-query -W -f='${Status}\n' iptables-persistent 2>/dev/null || printf 'OK: iptables-persistent not installed.\n'
```

2. Configure default policy, loopback rules, and explicit port `22/tcp` **before** enabling UFW (CIS `4.2.3`–`4.2.7`):

```bash
ufw default deny incoming
ufw default allow outgoing
ufw default deny routed
ufw allow in on lo
ufw allow out on lo
ufw deny in from 127.0.0.0/8
ufw deny in from ::1
ufw allow 22/tcp
ufw --force enable
ufw status verbose
```

> Add any additional host-bound service ports explicitly (for example `ufw allow 80/tcp` and `ufw allow 443/tcp` when serving HTTP/HTTPS directly on the host). Note that Docker Swarm `mode: host` / published ports still function alongside UFW without touching Docker chains.

---

## 5. Logging, Rotation, PAM Lockout, and Updates (CIS `6.1`, CIS `5.3.2.2` / `5.3.3.1`, Supplements)

### Persistent bounded `systemd-journald` (CIS `6.1.1.1`–`6.1.1.3`, `6.1.2.3`–`6.1.2.4`)

```bash
install -d -m 0755 /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/00-limits.conf <<'EOF'
[Journal]
Storage=persistent
Compress=yes
SystemMaxUse=200M
EOF
chmod 0644 /etc/systemd/journald.conf.d/00-limits.conf
systemctl restart systemd-journald
journalctl --flush
ls -ld /var/log/journal
journalctl --disk-usage
```

### `logrotate` and bounded `/var/log/btmp` (CIS `6.1.3.8` + Supplemental `maxsize`)

Install `logrotate` **before** writing `/etc/logrotate.d/btmp` to avoid an interactive `dpkg` conffile prompt. Use `truncate -s 0` (never `rm /var/log/btmp`) so `0660 root:utmp` stays intact.

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq logrotate
cat > /etc/logrotate.d/btmp <<'EOF'
/var/log/btmp {
    su root utmp
    missingok
    monthly
    maxsize 50M
    create 0660 root utmp
    rotate 2
}
EOF
chmod 0644 /etc/logrotate.d/btmp
logrotate -d /etc/logrotate.d/btmp
systemctl is-active logrotate.timer
truncate -s 0 /var/log/btmp
ls -la /var/log/btmp
```

### PAM Account Lockout via `pam_faillock` (CIS `5.3.2.2`, `5.3.3.1.1`–`5.3.3.1.3`)

Enforces mandatory CIS Level 1 account lockout (`5.3.2.2`, `5.3.3.1.1` `deny = 5`, `5.3.3.1.2` `unlock_time = 900`) and Level 2 `root` lockout (`5.3.3.1.3` `even_deny_root`, `root_unlock_time = 60` — CIS minimum so console `root` auto-unlocks after 60s). Keep an active root/`sudo` session open while enabling and testing PAM changes.

1. Configure `/etc/security/faillock.conf` and create the `pam-auth-update` profiles so `pam_faillock` is wired cleanly into `/etc/pam.d/common-auth` and `/etc/pam.d/common-account`:

```bash
cat > /etc/security/faillock.conf <<'EOF'
audit
deny = 5
fail_interval = 900
unlock_time = 900
even_deny_root
root_unlock_time = 60
EOF
chmod 0644 /etc/security/faillock.conf

cat > /usr/share/pam-configs/faillock_notify <<'EOF'
Name: Notify of failed login attempts and reset count upon success
Default: yes
Priority: 1024
Auth-Type: Primary
Auth:
	requisite	pam_faillock.so preauth
Account-Type: Primary
Account:
	required	pam_faillock.so
EOF

cat > /usr/share/pam-configs/faillock <<'EOF'
Name: Enable pam_faillock to deny access
Default: yes
Priority: 0
Auth-Type: Primary
Auth:
	[default=die]	pam_faillock.so authfail
EOF
chmod 0644 /usr/share/pam-configs/faillock /usr/share/pam-configs/faillock_notify
DEBIAN_FRONTEND=noninteractive pam-auth-update --enable faillock faillock_notify
```

2. Verify `faillock.conf` and both generated PAM stacks, then test `sudo -v` in a **fresh** SSH session before closing your backup session:

```bash
grep -E '^\s*(audit|deny|fail_interval|unlock_time|even_deny_root|root_unlock_time)\b' /etc/security/faillock.conf
grep -n 'pam_faillock' /etc/pam.d/common-auth /etc/pam.d/common-account
```

> To unlock a locked account from a console or `root` session, run `faillock --user "<admin-user>" --reset`. To roll back PAM integration from the backup session, run `DEBIAN_FRONTEND=noninteractive pam-auth-update --disable faillock faillock_notify && rm -f /usr/share/pam-configs/faillock /usr/share/pam-configs/faillock_notify`.

### Supplemental: Security `unattended-upgrades` (Non-CIS)

Ubuntu cloud images sometimes ship `/etc/apt/apt.conf.d/20auto-upgrades` with `"0"` values even when `unattended-upgrades` is installed. Enable periodic security updates explicitly while keeping automatic reboots disabled:

```bash
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades
cat > /etc/apt/apt.conf.d/51unattended-upgrades-local <<'EOF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
EOF
chmod 0644 /etc/apt/apt.conf.d/51unattended-upgrades-local
unattended-upgrade --dry-run --debug 2>&1 | tail -n 15
```

---

## 6. Routine Disk and Docker Maintenance (Supplemental, Non-CIS)

1. Preview `apt-get autoremove` before purging so the running kernel (`uname -r`) and at least one fallback kernel remain installed:

```bash
uname -r
apt-get --dry-run autoremove
```

2. Purge obsolete packages/kernels, clear the APT cache, and trim `journald`:

```bash
DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge -qq
apt-get clean
journalctl --vacuum-size=100M
```

3. Safe Docker cleanup (inspect first; **never** pass `--volumes` or run `docker volume prune` during routine cleanup):

```bash
docker ps -a --filter 'status=exited' --filter 'status=created' --filter 'status=dead'
docker images
docker system df
docker container prune -f
docker image prune -a -f
```

---

## 7. Post-Change Verification

Run on the target host to verify all CIS and supplemental controls:

```bash
stat -c '%a %U:%G %n' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf /etc/sudoers.d/00-cis-sudo /etc/issue.net /var/log/btmp
sshd -T | grep -iE '^(allowusers|banner|clientalivecountmax|clientaliveinterval|disableforwarding|gssapiauthentication|hostbasedauthentication|ignorerhosts|kbdinteractiveauthentication|logingracetime|loglevel|macs|maxauthtries|maxsessions|maxstartups|passwordauthentication|permitemptypasswords|permitrootlogin|permituserenvironment|persourcemaxstartups|usepam) ' | sort
visudo -c
passwd -S root
grep -n 'pam_faillock' /etc/pam.d/common-auth /etc/pam.d/common-account
grep -E '^\s*(audit|deny|fail_interval|unlock_time|even_deny_root|root_unlock_time)\b' /etc/security/faillock.conf
ufw status verbose
systemctl is-active ssh ufw systemd-journald logrotate.timer
df -h /
journalctl --disk-usage
docker service ls 2>/dev/null || docker ps --format 'table {{.Names}}\t{{.Status}}'
```

From outside the host, verify any public HTTPS endpoint remains reachable (`HTTP 200`) if the host serves web ingress:

```bash
curl -sf "https://<app-host>/health"
```


---

## 8. Docker Swarm Bootstrap and SSH Deploy Access

Run after completing the CIS host hardening baseline above on a new server.

1. Install Docker Engine from Docker's official Ubuntu apt repository (follow https://docs.docker.com/engine/install/ubuntu/).
2. *(Optional, for remote `DOCKER_HOST=ssh://<alias>` deploys without interactive `sudo`)* Add `<admin-user>` to the `docker` group:
   ```bash
   usermod -aG docker "<admin-user>"
   ```
   > **Security note:** Membership in the `docker` group grants root-equivalent privileges on the host. Grant it only to administrative deploy accounts. Remote `DOCKER_HOST=ssh://<alias>` uses `docker system dial-stdio`, which works even with CIS `5.1.8 DisableForwarding yes`.
3. Initialize Docker Swarm on the manager node and record its Swarm node ID (needed for `TRAEFIK_NODE_ID`):
   ```bash
   docker swarm init
   docker info --format 'swarm={{.Swarm.LocalNodeState}} control={{.Swarm.ControlAvailable}} node={{.Swarm.NodeID}}'
   ```
4. Create the independent attachable `public` overlay network (no stack owns or creates it):
   ```bash
   docker network create --driver overlay --attachable public
   docker network inspect public \
     --format 'id={{.Id}} driver={{.Driver}} scope={{.Scope}} attachable={{.Attachable}} labels={{json .Labels}}'
   ```
   Confirm `driver=overlay`, `scope=swarm`, `attachable=true`, and no `com.docker.stack.namespace` label.
5. *(Fresh servers without an existing ACME volume)* Create the external Traefik Let's Encrypt volume on the Swarm manager node:
   ```bash
   docker volume create traefik-letsencrypt-data
   ```
   Then set `TRAEFIK_ACME_VOLUME=traefik-letsencrypt-data` in `traefik/.env` (on existing servers migrating from Portainer, leave `TRAEFIK_ACME_VOLUME` unset so Traefik reuses `portainer_traefik-letsencrypt-data`).
6. Open HTTP/HTTPS on UFW if serving Traefik ingress on this host:
   ```bash
   ufw allow 80/tcp
   ufw allow 443/tcp
   ufw status verbose
   ```
7. Deploy base infrastructure stacks in order using `scripts/deploy-stack.sh` (set `DEPLOY_DRIVER=ssh` in `lean-server-base/.env` if running **without Portainer**, see [docs/deploy-workflow.md](deploy-workflow.md)):
   1. `traefik` (shared ingress on ports 80/443)
   2. `portainer` *(optional — skip if running SSH-only)*
   3. `monitoring` *(optional — Netdata + `monitoring` overlay network)*
   4. `vault` *(optional — `vault-data`, then `vault`)*
   5. `backup` *(optional — Bakabel automated Restic backups)*
