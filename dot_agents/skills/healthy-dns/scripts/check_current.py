#!/usr/bin/env python3
"""Read-only fingerprint of the phone's CURRENT system/Private DNS.

1) Reads Android Private DNS mode/specifier via rish (shell uid 2000;
   plain Termux settings is permission-denied). Never writes.
2) Fingerprints the system resolver (socket.getaddrinfo -> netd, which
   honors Private DNS) on poison-sensitive domains.
3) Direct HTTPS checks with proxy env cleared (example/google/chatgpt
   should work direct; youtube timing out direct is expected SNI
   filtering, not DNS failure when its IP is the real Google IP).
4) Direct egress trace (loc=IR proves traffic bypasses the proxy).

Usage: python3 check_current.py [--no-dumpsys]
"""
import argparse, ipaddress, os, socket, subprocess, sys, time

PATH_ENV = {"PATH": "/data/data/com.termux/files/usr/bin:/usr/bin:/bin"}

DOMAINS = [
    ("normal", "example.com"), ("normal", "wikipedia.org"),
    ("sanctioned", "chatgpt.com"), ("sanctioned", "openai.com"),
    ("filtered", "youtube.com"), ("filtered", "instagram.com"),
    ("filtered", "facebook.com"), ("filtered", "x.com"),
    ("filtered", "t.me"), ("filtered", "bbc.com"),
    ("iranian", "digikala.com"), ("iranian", "aparat.com"),
    ("ad", "doubleclick.net"), ("ad", "googleadservices.com"),
    ("adult", "pornhub.com"),
    ("dnssec-bad", "dnssec-failed.org"),
    ("nx", "this-domain-does-not-exist-xyz98765.com"),
    ("nx", "a-very-long-random-string-83920184756.invalid"),
]


def is_private(ip):
    try: return ipaddress.ip_address(ip).is_private
    except Exception: return False


def _rish(cmd, timeout_s=25):
    # Inherit the FULL Termux env: rish is a /system/bin/sh script that
    # shells out to app_process/dex and needs LD_PRELOAD & friends.
    # A stripped env makes it exit silently with empty output.
    # Merge stderr into stdout: ShizukuShellLoader forwards the two
    # streams on separate threads, so with separate pipes the lines of
    # sequential commands arrive shuffled/split between streams.
    return subprocess.run(["timeout", str(timeout_s), "rish", "-c", cmd],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, timeout=timeout_s + 10,
                          env=dict(os.environ))


def rish_settings():
    print("=== Private DNS state (rish, read-only) ===", flush=True)
    try:
        p = _rish("settings get global private_dns_mode; "
                  "settings get global private_dns_specifier")
        # rish prints a banner line ("Entering shell...") before output.
        lines = [l.strip() for l in p.stdout.splitlines()
                 if l.strip() and not l.startswith("Entering") and not l.startswith("uid=")]
        mode = lines[0] if len(lines) > 0 else "?"
        spec = lines[1] if len(lines) > 1 else "?"
        print(f"  private_dns_mode     = {mode}")
        print(f"  private_dns_specifier= {spec}")
        if mode == "?" or p.returncode != 0:
            print(f"  (rish output: rc={p.returncode} out={p.stdout[:200]!r} err={p.stderr[:200]!r})")
        return mode, spec
    except Exception as e:
        print(f"  rish unavailable: {e}")
        return None, None


def rish_dumpsys():
    print("\n=== dumpsys connectivity (PrivateDns/Dns lines, bounded) ===", flush=True)
    try:
        p = _rish("dumpsys connectivity", timeout_s=25)
        hits = [l.strip() for l in p.stdout.splitlines()
                if any(k in l for k in ("PrivateDns", "private_dns", "DnsAddresses", "DNS"))][:20]
        for h in hits: print(f"  {h[:220]}")
        if not hits: print(f"  (no DNS lines; rc={p.returncode})")
    except Exception as e:
        print(f"  dumpsys unavailable: {e}")


def system_fingerprint():
    print("\n=== System resolver fingerprint (via Android Private DNS) ===", flush=True)
    flags = []
    for cat, name in DOMAINS:
        t0 = time.time()
        try:
            infos = socket.getaddrinfo(name, 443, proto=socket.IPPROTO_TCP)
            ips = sorted({i[4][0] for i in infos})
            v4 = [x for x in ips if ':' not in x]
            dt = round((time.time() - t0) * 1000)
            print(f"[{cat}] {name:45} {dt}ms IPv4={v4}", flush=True)
            if any(is_private(x) for x in v4):
                flags.append(f"PRIVATE-IP for {name}: {v4}")
            if "0.0.0.0" in v4:
                flags.append(f"0.0.0.0 SINKHOLE for {name}")
            if name == "dnssec-failed.org":
                flags.append("dnssec-failed.org RESOLVED (DNSSEC not validating!)")
        except Exception as e:
            dt = round((time.time() - t0) * 1000)
            print(f"[{cat}] {name:45} {dt}ms FAIL {type(e).__name__}: {e}", flush=True)
            if name == "dnssec-failed.org":
                print("  ^ expected for a validating resolver (SERVFAIL -> gaierror)")
        time.sleep(0.15)
    return flags


def direct_curl(url):
    try:
        p = subprocess.run(["curl", "-s", "-I", "-m", "10", "--noproxy", "*", "-o", "/dev/null",
                            "-w", "code=%{http_code} remote_ip=%{remote_ip} time=%{time_total}s err=%{errormsg}", url],
                           capture_output=True, text=True, timeout=15,
                           env={"PATH": PATH_ENV["PATH"], "HOME": "/data/data/com.termux/files/home"})
        return p.stdout.strip()
    except Exception as e:
        return f"EXC {e}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--no-dumpsys", action="store_true", help="skip dumpsys connectivity")
    args = ap.parse_args()

    rish_settings()
    if not args.no_dumpsys:
        rish_dumpsys()
    flags = system_fingerprint()

    print("\n=== Direct HTTPS (proxy env cleared) ===", flush=True)
    for url in ["https://example.com/", "https://www.google.com/",
                "https://chatgpt.com/", "https://www.youtube.com/"]:
        print(f"{url} -> {direct_curl(url)}", flush=True)
    print("  (youtube timing out here with a real Google remote_ip = SNI filtering, not DNS)")

    print("\n=== Direct egress (no proxy) ===", flush=True)
    try:
        p = subprocess.run(["curl", "-s", "-m", "15", "--noproxy", "*",
                            "https://www.cloudflare.com/cdn-cgi/trace"],
                           capture_output=True, text=True, timeout=20, env=PATH_ENV)
        keep = [l for l in p.stdout.splitlines() if l.startswith(("ip=", "loc=", "colo="))]
        print("  " + ", ".join(keep) + "   (loc=IR = truly direct)")
    except Exception as e:
        print(f"  ERR {e}")

    print("\n=== Flags ===", flush=True)
    if flags:
        for f in flags: print(f"  ! {f}")
    else:
        print("  none on the fingerprint probes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
