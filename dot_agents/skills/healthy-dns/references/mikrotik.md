# Healthy DNS — MikroTik RouterOS

Platform-specific procedure for putting an encrypted-DNS health
workflow on a RouterOS router so every DHCP client uses it at once.
Load this file whenever the target is a MikroTik. The shared method
(references, bootstrap, health corpus, classification, verdict,
confirmation gate) lives in `../SKILL.md`.

## RouterOS constraints (the things that differ from Android/Linux)

- **DoH only.** RouterOS has **no DoT (853) client**. DNS encryption
  upstream is `/ip dns set use-doh-server=https://…` (port 443).
- **One DoH server only**, and when set it fully overrides `servers`:
  the plain `servers` list is then used **only to bootstrap-resolve
  the DoH hostname**. There is **no fallback to plain DNS** — if the
  DoH server dies, clients get SERVFAIL until someone intervenes
  (hence the watchdog below).
- `allow-remote-requests=yes` makes the router answer LAN clients;
  DHCP networks then hand out the router as `dns-server` and clients
  follow at lease renewal — no per-client work.
- ARM (non-ARM64) devices use HTTP/1.1 for DoH; pick endpoints that
  answer HTTP/1.1 (test, e.g. `curl --http1.1`).
- A hostname only works if bootstrap resolution returns the right IP:
  pin with a static entry when one of the candidate's IPs is dead
  (worked example below).

## Read current state first (read-only, SSH)

```routeros
/ip dns print
/ip dhcp-server network print detail
/certificate print count-only
/certificate settings print
/system clock print
```

Record `servers`, `use-doh-server`, `verify-doh-cert` verbatim —
the rollback. Check the clock (cert validation needs correct time)
and whether `/certificate` already holds a usable root.

## Candidate testing on the router path

Test from a host on the same direct path, per IP, on the **DoH**
transport the router will use (`--resolve host:443:<ip>` with curl,
direct, no proxy) — not just DoT. Health is per IP: one dead IP
behind a rotating hostname shows up as intermittent timeouts.

Worked example (DNS.SB, re-test before trusting):

| Endpoint / IP | Result |
|---|---|
| `doh.sb` → `45.11.45.11` | 10/10 DoH answers; full health corpus clean (no private IPs/sinkholes, NXDOMAIN ok, `dnssec-failed.org` → SERVFAIL, `AD=true` on signed names); geo-rotation diffs only |
| `doh.sb` → `185.222.222.222` | 0/10 DoH (timeouts) — dead on DoH, though its DoT answers |
| `dot.sb` via DoT, both IPs | TLS handshake + queries ok (irrelevant for RouterOS, which cannot use DoT) |

## Apply procedure (after the shared confirmation gate)

1. Backup + record rollback (`/ip dns print`, `/system backup save`).
2. Pin the DoH hostname to the verified IP (skip if both IPs pass):
   ```routeros
   /ip dns static add name=doh.sb address=45.11.45.11 comment="DoH pinned: other IP dead on DoH"
   ```
3. Enable DoH (plain `servers` stay — bootstrap only):
   ```routeros
   /ip dns set use-doh-server=https://doh.sb/dns-query verify-doh-cert=yes allow-remote-requests=yes
   /ip dns cache flush
   ```
4. Install the watchdog (below) **before** declaring done.
5. Verify: `:resolve example.com`, `:resolve digikala.com` on the
   router; `/log print where topics~"dns"` has no repeated
   `DoH server connection error`; a LAN client fingerprint matches
   `../SKILL.md` step 4 (no `10.x` for filtered domains).

### Certificate gotcha

`verify-doh-cert=yes` checks against `/certificate` plus the
built-in trust store (`/certificate settings` → `builtin-trust-anchors`;
on RouterOS 7.25 with the `dns` service in current-defaults it usually
works with **zero** imported certs). If verification fails, import the
root the server chains to (Let's Encrypt → ISRG Root X1):

```routeros
/tool fetch url=https://letsencrypt.org/certs/isrgrootx1.pem
/certificate import file-name=isrgrootx1.pem passphrase=""
```

The fetch happens before the router trusts anything — compare the
downloaded file against the publisher's checksum, or upload it from a
machine that already trusts it.

## Watchdog: auto-fallback when DoH dies (required)

Because RouterOS never falls back on its own, ship a scheduler script
that probes DoH every 15 min and, on failure, clears
`use-doh-server` so the plain `servers` take over again. It must
**not** auto re-enable DoH (anti-flap; re-enable manually after fixing
the cause). Probe via `:resolve` of a few names — mind the cache:
flush it first or probe the endpoint directly with `/tool fetch`,
otherwise a warm cache can mask a dead upstream.

Template (adapt names/interval; keep the probe failure = all probes fail):

```routeros
/system script add name=doh-watchdog source={
  :if ([/ip dns get use-doh-server] = "") do={ :return }
  :local ok true
  :foreach name in={ "example.com"; "digikala.com"; "iana.org" } do={
    :do { :local r [:resolve $name] } on-error={
      :set ok false
    }
  }
  :if (not $ok) do={
    /ip dns set use-doh-server=""
    /ip dns cache flush
    :log warning "doh-watchdog: DoH unreachable, disabled; plain fallback active"
  }
}
/system scheduler add name=doh-watchdog interval=15m on-event=doh-watchdog start-time=startup
```

Test the watchdog by simulating a dead upstream (point the static
entry at a dead IP) and confirming the next run disables DoH and DNS
recovers via plain servers. Adjust `:resolve` error handling for the
RouterOS version in use — `:on-error` semantics differ slightly
between 6.x/7.x.

## Rollback

```routeros
/ip dns set use-doh-server="" verify-doh-cert=no servers=<saved originals>
/ip dns cache flush
# remove the static pin and the watchdog script/scheduler
```

## Bypass note

Clients with hardcoded DNS, browser DoH, or Android Private DNS bypass
the router entirely. Forcing them needs a dst-nat redirect of tcp/udp
53 to the router — a separate decision, **not** part of the default
procedure.
