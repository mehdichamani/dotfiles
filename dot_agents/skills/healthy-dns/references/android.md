# Healthy DNS — Android (Termux + rish)

Platform-specific procedures for an Android phone. Load this file
whenever the target is the phone. The shared method (references,
bootstrap, health corpus, classification, verdict, confirmation gate)
lives in `../SKILL.md` — this file only adds what is Android-specific.

## Privileged shell: rish, not adb

User calls the privileged shell "adb" — here it is **rish**
(ADB-privileged shell via Shizuku). Do not look for an `adb` binary;
`rish -c '...'` is the tool. Verified on this device: `uid=2000(shell)`.

- Sanity: `timeout 15 rish -c 'id'` → expect `uid=2000(shell)`.
- Plain Termux `settings get` is permission-denied (app uid) — always
  read/write Private DNS through `rish`.
- Quote for fish, always `timeout`, non-interactive.
- From Python, inherit the FULL Termux env for rish calls — a stripped
  env (no `LD_PRELOAD`) makes it exit silently with empty output.
- Its first stdout line is a banner (`Entering shell...`); skip it when
  parsing. When capturing rish output from Python, merge stderr into
  stdout — the loader forwards the streams on separate threads and
  lines otherwise arrive shuffled/split between pipes.

## Prerequisites (Android additions)

- `python3` (stdlib only: `socket`/`ssl`/`struct`/`subprocess`), `curl`.
- `rish` on PATH (sanity above).
- Direct means direct here too: clear the Termux proxy env for tests
  (`env -i PATH=... curl --noproxy '*'`) or use raw sockets.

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

## 2. Android-specific apply procedure

After the shared confirmation gate (`../SKILL.md` step 6):

1. Show candidate + saved old mode/specifier (rollback values).
2. Apply via rish:
   ```bash
   rish -c 'settings put global private_dns_mode hostname'
   rish -c 'settings put global private_dns_specifier <hostname>'
   ```
3. Verify immediately: re-read with rish (step 1 above), then run
   `scripts/android/check_current.py`. Strict mode has no fallback —
   if the fingerprint fails or resolution dies, **rollback now**: put
   back the exact saved mode/specifier strings (`settings delete
   global private_dns_specifier` if the old specifier was null).
4. If rish write is denied, give manual Settings steps instead
   (Settings → Network & internet → Private DNS → provider hostname).

Never set a candidate that failed bootstrap or TLS (port 853 with
SNI = the Private DNS hostname — see `../SKILL.md` step 3).

## 3. Recheck ("will it still work tomorrow?")

Run `python3 scripts/android/check_current.py`: rish state +
system-resolver fingerprint (filtered/adult/NX/DNSSEC probes) +
direct curl checks (example/google/chatgpt 200 direct; youtube
timeout direct is expected SNI filtering, not DNS failure) + direct
egress trace (`loc=IR` proves no proxy). `--no-dumpsys` skips the slow
connectivity dump.

Alarm signs: specifier changed, filtered domain → `10.x`,
`dnssec-failed.org` resolves, everything fails (cert expiry — check
the DoT cert — or 853 newly blocked).
