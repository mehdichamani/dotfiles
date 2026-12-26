---
name: healthy-dns
description: Find and verify a healthy (non-poisoned) encrypted DNS for direct Iran internet on Android — DoT/Private DNS (853), DoH reference via proxy, DNSSEC/NXDOMAIN/filter-poisoning tests, rish status checks. Use when user says «یه DNS سالم پیدا کن»، «DNSم مسمومه؟»، «Private DNS کار می‌کنه؟»، «شکن/dot.sb درسته؟»، «DNS رو چک کن» or asks to check/change Android Private DNS.
---

# Healthy DNS (Android Private DNS, direct Iran)

Find and verify a **healthy** DNS for this phone on direct Iranian
internet. Health outranks speed — always. A healthy resolver answers
truthfully: no poisoned/filtered fake IPs, no NXDOMAIN hijack, no ad
sinkholes unless that filtering is the explicitly requested feature,
and DNSSEC validation where possible.

User calls the privileged shell "adb" — here it is **rish**
(ADB-privileged shell via Shizuku). Do not look for an `adb` binary;
`rish -c '...'` is the tool. Verified on this device: `uid=2000(shell)`.

## Prerequisites

- `python3` (stdlib only: `socket`/`ssl`/`struct`/`subprocess`), `curl`.
- `rish` on PATH. Sanity: `timeout 15 rish -c 'id'` → expect `uid=2000(shell)`.
- A working proxy for the reference resolvers: detect from env
  (`https_proxy`/`HTTPS_PROXY`/`all_proxy`, currently
  `http://localhost:10810`). Verify it really exits elsewhere:
  `curl -s -x $PROXY https://www.cloudflare.com/cdn-cgi/trace` (`loc` ≠ IR,
  colo ≠ FRA) vs direct `env -i ... curl --noproxy '*'` same URL (`loc=IR`).
- Plain Termux `settings get` is permission-denied (app uid) — always
  read/write Private DNS through `rish`.
- Direct means direct: clear the Termux proxy env for tests
  (`env -i PATH=... curl --noproxy '*'`) or use raw sockets to IP
  literals. Env-proxy curl is never a direct test.

## 1. Read current state first (read-only, rish)

```bash
timeout 15 rish -c 'settings get global private_dns_mode; settings get global private_dns_specifier'
```

Interpretation: mode `hostname` + specifier = strict Private DNS with
that hostname (no fallback — if it dies, all resolution dies);
`opportunistic` = try DoT, fall back to plain; `off`/`null` = plain ISP DNS.

Save both values verbatim before any later change — they are the rollback.

Optional detail (bounded, may be slow):
`timeout 25 rish -c 'dumpsys connectivity'` and search for
PrivateDns / DnsAddresses lines. Skip silently if unavailable.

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

Never recommend from web lists. Test every candidate on this device:

Known starting candidates (re-test, never trust blindly):

| Candidate | Private DNS hostname | Direct DoT IPs |
|---|---|---|
| DNS.SB | `dot.sb` | 185.222.222.222, 45.11.45.11 |
| Shecan | `free.shecan.ir` | 178.22.122.100, 185.51.200.2 |
| Cloudflare | `one.one.one.one` | 1.1.1.1 |
| Quad9 | `dns.quad9.net` | 9.9.9.9 |
| Google | `dns.google` | 8.8.8.8 |
| AdGuard | `dns.adguard-dns.com` | 94.140.14.14 |

Two-step test per candidate:

1. **Bootstrap**: resolve the hostname via the *system* resolver
   (`socket.getaddrinfo`). If it returns a private/hijack IP
   (e.g. `10.10.34.35`) Android Private DNS can never reach it →
   candidate rejected for Private DNS use, whatever direct-IP does.
2. **Direct DoT**: connect to the IP literal on port 853 with SNI =
   hostname, verify the TLS cert (SAN must include the hostname,
   record issuer + expiry). Failure modes to distinguish:
   `Connection refused/reset` (853 blocked by DPI), timeout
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

## 6. Applying a change — confirmation gate

Default is read-only. Change Private DNS **only** after the user
explicitly confirms that candidate in the same turn:

1. Show candidate + saved old mode/specifier (rollback values).
2. Apply via rish:
   ```bash
   rish -c 'settings put global private_dns_mode hostname'
   rish -c 'settings put global private_dns_specifier <hostname>'
   ```
3. Verify immediately: re-read with rish (step 1), then run
   `scripts/check_current.py`. Strict mode has no fallback — if the
   fingerprint fails or resolution dies, **rollback now**: put back
   the exact saved mode/specifier strings (`settings delete global
   private_dns_specifier` if the old specifier was null).
4. If rish write is denied, give manual Settings steps instead
   (Settings → Network & internet → Private DNS → provider hostname).

Never set a candidate that failed bootstrap or TLS.

## 7. Recheck ("will it still work tomorrow?")

Run `scripts/check_current.py`: rish state + system-resolver
fingerprint (filtered/adult/NX/DNSSEC probes) + direct curl checks
(example/google/chatgpt 200 direct; youtube timeout direct is
expected SNI filtering, not DNS failure) + direct egress trace
(`loc=IR` proves no proxy). Alarm signs: specifier changed,
filtered domain → `10.x`, `dnssec-failed.org` resolves, everything
fails (cert expiry — check DoT cert — or 853 newly blocked).

## 8. Scripts

- `scripts/test_candidates.py` — full candidate comparison vs proxy
  references. `--quick` for the short corpus, `--candidates dot.sb,shecan`
  to filter, `--proxy <url>` override. Writes JSON to
  `/data/data/com.termux/files/usr/tmp/opencode/`.
- `scripts/check_current.py` — read-only current-state fingerprint.
  `--no-dumpsys` skips the slow connectivity dump.

Run: `python3 scripts/test_candidates.py --quick`
     `python3 scripts/check_current.py`

## Rules

- Health > speed, always. Latency is a tiebreaker, never a reason to
  pick a poisoned resolver.
- Read-only by default; no `settings put`, no proxy changes without
  explicit per-candidate confirmation.
- Direct tests must bypass the Termux env proxy (raw sockets or
  `--noproxy '*'` with cleared env).
- Two references agreeing = truth; one reference = suspicion.
- Re-verify surprising results on fresh connections before verdicts.
- rish commands: quote for fish, always `timeout`, non-interactive.
  `rish -c '...'` runs as shell (uid 2000) — that is the "adb" path;
  do not hunt for an `adb` binary. From Python, inherit the FULL
  Termux env for rish calls — a stripped env (no `LD_PRELOAD`) makes
  it exit silently with empty output. Its first stdout line is a
  banner (`Entering shell...`); skip it when parsing. When capturing
  rish output from Python, merge stderr into stdout — the loader
  forwards the streams on separate threads and lines otherwise
  arrive shuffled/split between pipes.
- Report in the user's language; keep hostnames/IPs exact in code spans.
