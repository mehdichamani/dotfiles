---
name: healthy-dns
description: Find and verify a healthy (non-poisoned) encrypted DNS for direct Iran internet on any device — phone (Android Private DNS/DoT), MikroTik RouterOS router (DoH for the whole LAN), or a Linux host. Covers proxy-bypass direct tests, two-reference ground truth, DNSSEC/NXDOMAIN/filter-poisoning health corpus, and per-platform apply/rollback. Use when user says «یه DNS سالم پیدا کن»، «DNSم مسمومه؟»، «Private DNS کار می‌کنه؟»، «شکن/dot.sb درسته؟»، «DNS رو چک کن»، «روی روتر/میکروتیک DNS ست کن»، «همهٔ سیستم‌ها از روتر DNS بگیرن» or asks to check/change DNS on a phone, router, or host.
---

# Healthy DNS (any device, direct Iran)

Find and verify a **healthy** DNS wherever it will run — a phone, a
router serving a whole LAN, or a single host. Health outranks speed —
always. A healthy resolver answers truthfully: no poisoned/filtered
fake IPs, no NXDOMAIN hijack, no ad sinkholes unless that filtering is
the explicitly requested feature, and DNSSEC validation where possible.

## 0. Detect the target platform first

Read the platform reference **before** issuing any platform command:

| Target | Reference | Transport that matters |
|---|---|---|
| Android phone (Termux/rish) | `references/android.md` | DoT hostname (Private DNS, port 853) |
| MikroTik RouterOS router | `references/mikrotik.md` | DoH URL (RouterOS has no DoT client) |
| Linux/other host, or unknown | this file only | raw DoT sockets / DoH from the host |

A future platform = one new file in `references/` + one row above.
Health is **per transport and per server IP**, not per brand: a
resolver can be alive on DoT and dead on DoH (or on one of its IPs) —
always test the exact path the target device will use.

## 1. Direct means direct

- A working proxy is needed **only** for the reference resolvers
  (step 2). Detect it from env (`https_proxy`/`HTTPS_PROXY`/`all_proxy`,
  commonly `http://localhost:10810`) and verify it really exits
  elsewhere: `curl -s -x $PROXY https://www.cloudflare.com/cdn-cgi/trace`
  (`loc` ≠ IR) vs direct `env -i ... curl --noproxy '*'` same URL
  (`loc=IR`).
- Candidate tests themselves must bypass that proxy: cleared env with
  `--noproxy '*'`, or raw sockets to IP literals. Env-proxy curl is
  never a direct test.

## 2. Reference resolvers (ground truth, inside the proxy tunnel)

Use **two** independent DoH resolvers queried *through the proxy*, so
their answers cannot be hijacked on the Iran path:

- Cloudflare: `https://1.1.1.1/dns-query?name=<n>&type=A` (`accept: application/dns-json`)
- Google: `https://dns.google/resolve?name=<n>&type=A`

Both agreeing = truth. Their answers rotate on anycast/geo domains
(Meta, Akamai, Google) — a candidate IP from a different genuine pool
of the same owner is geo-rotation, **not** poisoning. Even the two
references disagree there; classify by owner range + consistency.

## 3. Candidate discovery + bootstrap test

Never recommend from web lists. Test every candidate on the target
path itself:

Known starting candidates (re-test, never trust blindly):

| Candidate | Encrypted hostname | Known IPs |
|---|---|---|
| DNS.SB | `dot.sb` (DoT) / `doh.sb` (DoH) | 185.222.222.222, 45.11.45.11 |
| Shecan | `free.shecan.ir` | 178.22.122.100, 185.51.200.2 |
| Cloudflare | `one.one.one.one` | 1.1.1.1 |
| Quad9 | `dns.quad9.net` | 9.9.9.9 |
| Google | `dns.google` | 8.8.8.8 |
| AdGuard | `dns.adguard-dns.com` | 94.140.14.14 |

Two-step test per candidate:

1. **Bootstrap**: resolve the hostname via the *system* resolver
   (`socket.getaddrinfo`). If it returns a private/hijack IP
   (e.g. `10.10.34.35`) the encrypted endpoint can never be reached by
   name → candidate rejected for hostname-based use, whatever a direct
   IP connection does. (IP-pinned setups, e.g. a router static entry,
   are the explicit exception — see the MikroTik reference.)
2. **Direct encrypted connection**: connect to the IP literal with
   SNI = hostname, verify the TLS cert (SAN must include the hostname,
   record issuer + expiry). Failure modes to distinguish:
   `Connection refused/reset` (port blocked by DPI), timeout
   (filtered/dropped), TLS errors (hijack/MITM or wrong SNI).

## 4. Health corpus (the core test)

Compare each working candidate against both proxy references on:

- **Normal/Iranian**: example.com, wikipedia.org, github.com, cloudflare.com, iana.org, digikala.com, aparat.com, irna.ir
- **Sanctioned**: chatgpt.com, openai.com, api.openai.com, spotify.com, canva.com, gemini.google.com, adobe.com
- **Filtered**: youtube.com, www.youtube.com, instagram.com, facebook.com, x.com, t.me, telegram.org, whatsapp.com, bbc.com, reddit.com, netflix.com, discord.com
- **Ad/adult probes**: doubleclick.net, googleadservices.com, pornhub.com
- **NXDOMAIN probes** (must be NXDOMAIN, never an ad/search IP):
  `this-domain-does-not-exist-xyz98765.com`, a long random `.net`,
  `random-sub-928374.example.com`, `nonexistent-7392018.google.com`,
  `a-very-long-random-string-83920184756.invalid`
- **DNSSEC**: `dnssec-failed.org` + `www.dnssec-failed.org` must be
  `SERVFAIL` (rcode 2) from a validating resolver; signed domains
  (iana.org, cloudflare.com, example.com) queried with `DO=1` must
  return `AD=True`.
- **Other types + stability**: AAAA example.com, MX gmail.com /
  google.com, TXT google.com, and repeat example.com ×3.
  On multi-IP candidates, repeat per IP (pinned) — one dead IP behind
  a rotating hostname looks like random timeouts, not poisoning.

Classification per answer:

- **Poison**: private/block IP (`10.10.34.x`, `192.168.x`…) for a
  public domain; `0.0.0.0` sinkhole (note as intentional alteration);
  NOERROR+A for a nonexistent name; wrong rcode vs both references;
  resolving a bad-DNSSEC name.
- **Not poison (do not flag)**: correct IP but direct connection
  times out — that is SNI/IP filtering of the *connection*, DNS was
  truthful; geo-rotation IPs from the same owner; TXT token rotation.

Any shocking result (e.g. many private IPs) must be re-verified with
a **fresh connection** (and the candidate's second server IP if it
has one) before the verdict — persistent-connection parser desync
is a real failure mode.

## 5. Verdict format

Table: candidate × criteria, with counts (private-IP hits, sinkholes,
rcode mismatches, DNSSEC pass/fail, cert expiry) and latency last.
State the operator/company only from their own pages (e.g. DNS.SB =
xTom GmbH, Germany, per dns.sb/privacy) and label logging/privacy
claims as *company claims, not wire-verifiable*.

## 6. Applying a change — confirmation gate (all platforms)

Default is read-only. Change DNS **only** after the user explicitly
confirms that candidate in the same turn, and:

1. Save the current config values verbatim first — they are the rollback.
2. Apply with the platform reference's procedure.
3. Verify immediately with the platform's own read-back + a fingerprint
   probe. If it fails, **rollback now** to the exact saved values.
4. Never apply a candidate that failed its bootstrap or TLS test on
   the exact transport/IP that will be used.

## 7. Scripts

- `scripts/test_candidates.py` — platform-independent candidate
  comparison (raw DoT sockets to IP literals vs proxy references).
  `--quick` for the short corpus, `--candidates dot.sb,shecan` to
  filter, `--proxy <url>` override. Runs on Linux and Termux;
  JSON output goes to `$TMPDIR` or `/tmp/opencode`.
- `scripts/android/check_current.py` — Android current-state
  fingerprint (see `references/android.md`). `scripts/check_current.py`
  is a compatibility shim pointing at it.

Run: `python3 scripts/test_candidates.py --quick`

## Rules

- Health > speed, always. Latency is a tiebreaker, never a reason to
  pick a poisoned resolver.
- Read-only by default; no config writes, no proxy changes without
  explicit per-candidate confirmation.
- Direct tests must bypass the env proxy (raw sockets, or
  `--noproxy '*'` with cleared env).
- Two references agreeing = truth; one reference = suspicion.
- Re-verify surprising results on fresh connections before verdicts.
- Report in the user's language; keep hostnames/IPs exact in code spans.
