# Early-Boot Unlock & `wk` — Port Rules

> Repo-only developer guide (ignored by chezmoi, never applied).

## Ports

| Service | Port | Where |
|---|---|---|
| OS OpenSSH | `22456` | `/etc/ssh/sshd_config` + `~/.ssh/config` OS aliases |
| initramfs TinySSH | `22457` | `earlyboot-unlock.sh` (`SSH_PORT`) + `wk` (`UNLOCK_PORT`) + `~/.ssh/config` `*-unlock*` aliases |
| initrd Tailscale SSH | `22` | `mkinitcpio-tailscale --ssh` + `wk` (`TS_SSH_PORT`) |
| Work WAN unlock NAT | `22457` | `dstnat` rules on MikroTik routers |

Valid TCP ports are `1-65535` (`224567` is invalid).

## Why `22457` (history)

Initially TinySSH and booted-OS OpenSSH both listened on `<IP>:22456` (`192.168.0.100` / `192.168.1.100`), but they have different host keys (OpenSSH `/etc/ssh/ssh_host_*`, TinySSH `/etc/tinyssh/sshkeydir`). OpenSSH keys `known_hosts` by `[host]:port`, so hitting the wrong service at that address caused `REMOTE HOST IDENTIFICATION HAS CHANGED`.

**Decision:** move TinySSH to `22457`, keep OS OpenSSH on `22456` (existing access/known_hosts untouched). Result: OS aliases always hit `22456`, `*-unlock*` aliases always hit `22457`. Both home and work had `earlyboot-unlock.sh --yes install hybrid` re-run (UKI rebuilt; reboot to activate).

## Rules to preserve

- **Never share a port** between TinySSH and OS OpenSSH. In `wk`: `UNLOCK_PORT=22457` (initrd), `OS_SSH_PORT=22456` (OS).
- **Stage detection is banner-based** (`endpoint_stage`/`host_stage`/`alias_stage`): `tinyssh`/`dropbear` → `EARLY`, `OpenSSH` → `OS`; never trust a bare TCP connect.
- **Probe rules in `wk`:** LAN uses `host_stage` (both ports); `OS_ROUTES` only `OS_SSH_PORT`; `wg-jump` checks `home-wg` (OS) then `home-unlock-wg` (TinySSH); Tailscale uses `22` for initrd and `OS_SSH_PORT` for OS; work `REMOTE_ROUTES` uses `host_stage`. Unlock connections always use `UNLOCK_PORT`; final handoff uses `home`/`work` (`22456`).
- **Installer bakes the port** into `/etc/initcpio/hooks/tinyssh` (`tcpsvd 0 <port>`) and `remote-unlock` (`{{SSH_PORT_HEX}}`), so changing it requires re-running `earlyboot-unlock.sh --yes install hybrid` and rebooting. `status` cross-checks `wk`'s `UNLOCK_PORT`.
- **Keep ports in sync:** `earlyboot-unlock.sh` default / `--port`, `wk` `UNLOCK_PORT`, and live `~/.ssh/config` (`sm`/`cf-ssh-sync`, not in repo): `home-unlock*`/`work-unlock*` → `22457`; OS aliases → `22456`.
- **Work WAN NAT (MikroTik):** `mastermind`: `217.219.149.57:22457` → `192.168.1.100:22457`; `pishgaman`: `5.202.33.161:22457` → `172.20.0.100:22457` (same targets as `22456` rules). Existing `forward accept connection-nat-state=dstnat` covers them.
- **known_hosts:** `wk`/unlock aliases use `UserKnownHostsFile=/dev/null`. If an old `[IP]:22456` entry holds a TinySSH key, `ssh-keygen -R '[IP]:22456'`.

## Change checklist

1. Update `earlyboot-unlock.sh` and `wk` port constants together.
2. Update live `~/.ssh/config` aliases; sync with `sm push`.
3. Update router `dstnat` rules (check `nat print detail where dst-port~"2245[67]"`).
4. Re-run `sudo earlyboot-unlock.sh --yes install hybrid` on home and work; reboot.
5. Verify: `status` shows port match + fresh image; `ssh -G home-unlock | grep port`; `/etc/initcpio/hooks/tinyssh`; `wk home|work`.
