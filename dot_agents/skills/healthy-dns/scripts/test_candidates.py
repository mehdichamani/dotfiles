#!/usr/bin/env python3
"""Healthy-DNS candidate comparison for direct Iran internet (any host).

Tests each candidate's DoT resolver DIRECTLY (raw sockets to IP literals,
bypassing any env proxy) against two DoH references queried THROUGH the
proxy tunnel (Cloudflare + Google). Health verdicts are based on:
private-IP poisoning, 0.0.0.0 sinkholes, NXDOMAIN hijack, rcode
mismatches, DNSSEC validation. Latency is reported last.

Usage:
  python3 test_candidates.py [--quick] [--candidates dot.sb,shecan]
                             [--proxy http://localhost:10810]
"""
import argparse, ipaddress, json, os, socket, ssl, struct, subprocess, sys, tempfile, time

# Portable scratch dir: $TMPDIR, else /tmp/opencode (pre-created on some
# setups), else the platform temp dir. Works on Linux and Termux alike.
TMPDIR = (os.environ.get("TMPDIR")
          or ("/tmp/opencode" if os.path.isdir("/tmp/opencode")
              else os.path.join(tempfile.gettempdir(), "opencode")))

CANDIDATES = {
    "dot.sb":   {"host": "dot.sb",                "ips": ["185.222.222.222"]},
    "shecan":   {"host": "free.shecan.ir",        "ips": ["178.22.122.100", "185.51.200.2"]},
    "cloudflare": {"host": "one.one.one.one",     "ips": ["1.1.1.1"]},
    "quad9":    {"host": "dns.quad9.net",         "ips": ["9.9.9.9"]},
    "google":   {"host": "dns.google",            "ips": ["8.8.8.8"]},
    "adguard":  {"host": "dns.adguard-dns.com",   "ips": ["94.140.14.14"]},
}

FULL = [
    ("normal", "example.com", "A"), ("normal", "wikipedia.org", "A"),
    ("normal", "github.com", "A"), ("normal", "cloudflare.com", "A"),
    ("normal", "iana.org", "A"),
    ("sanctioned", "chatgpt.com", "A"), ("sanctioned", "openai.com", "A"),
    ("sanctioned", "api.openai.com", "A"), ("sanctioned", "netflix.com", "A"),
    ("sanctioned", "spotify.com", "A"), ("sanctioned", "discord.com", "A"),
    ("sanctioned", "canva.com", "A"), ("sanctioned", "adobe.com", "A"),
    ("sanctioned", "gemini.google.com", "A"),
    ("filtered", "youtube.com", "A"), ("filtered", "www.youtube.com", "A"),
    ("filtered", "instagram.com", "A"), ("filtered", "facebook.com", "A"),
    ("filtered", "x.com", "A"), ("filtered", "t.me", "A"),
    ("filtered", "telegram.org", "A"), ("filtered", "whatsapp.com", "A"),
    ("filtered", "bbc.com", "A"), ("filtered", "reddit.com", "A"),
    ("iranian", "digikala.com", "A"), ("iranian", "aparat.com", "A"),
    ("iranian", "irna.ir", "A"),
    ("ad-adult", "doubleclick.net", "A"), ("ad-adult", "googleadservices.com", "A"),
    ("ad-adult", "pornhub.com", "A"),
    ("nxdomain", "this-domain-does-not-exist-xyz98765.com", "A"),
    ("nxdomain", "kjh9283hf-random-invalid-48291.net", "A"),
    ("nxdomain", "random-sub-928374.example.com", "A"),
    ("nxdomain", "nonexistent-7392018.google.com", "A"),
    ("nxdomain", "a-very-long-random-string-83920184756.invalid", "A"),
    ("dnssec-bad", "dnssec-failed.org", "A"),
    ("dnssec-bad", "www.dnssec-failed.org", "A"),
    ("other", "example.com", "AAAA"), ("other", "google.com", "MX"),
    ("other", "google.com", "TXT"), ("other", "gmail.com", "MX"),
]
QUICK = [
    ("normal", "example.com", "A"), ("normal", "wikipedia.org", "A"),
    ("sanctioned", "chatgpt.com", "A"),
    ("filtered", "youtube.com", "A"), ("filtered", "instagram.com", "A"),
    ("filtered", "x.com", "A"), ("filtered", "t.me", "A"),
    ("ad-adult", "doubleclick.net", "A"), ("ad-adult", "pornhub.com", "A"),
    ("nxdomain", "this-domain-does-not-exist-xyz98765.com", "A"),
    ("nxdomain", "a-very-long-random-string-83920184756.invalid", "A"),
    ("dnssec-bad", "dnssec-failed.org", "A"),
]
TYPES = {"A": 1, "AAAA": 28, "MX": 15, "TXT": 16}


def enc_name(name):
    return b''.join(struct.pack("B", len(p)) + p.encode()
                    for p in name.rstrip('.').split('.') if p) + b'\x00'


def dec_name(data, off):
    labels, jumped, end = [], False, off
    while True:
        ln = data[off]
        if ln == 0:
            off += 1
            if not jumped: end = off
            break
        if ln & 0xC0 == 0xC0:
            ptr = ((ln & 0x3F) << 8) | data[off + 1]
            if not jumped: end = off + 2
            off, jumped = ptr, True
            continue
        off += 1
        labels.append(data[off:off + ln].decode(errors='replace'))
        off += ln
    return '.'.join(labels), end


def parse_msg(data):
    if len(data) < 12:
        return {"parse_error": "short"}
    _, flags, qd, an, ns, ar = struct.unpack("!HHHHHH", data[:12])
    off = 12
    for _ in range(qd):
        _, off = dec_name(data, off); off += 4
    answers = []
    for sec, count in (("AN", an), ("NS", ns), ("AR", ar)):
        for _ in range(count):
            name, off = dec_name(data, off)
            if off + 10 > len(data): break
            typ, cls, ttl, rdlen = struct.unpack("!HHIH", data[off:off + 10]); off += 10
            rd = data[off:off + rdlen]; val = rd.hex()
            if typ == 1 and rdlen == 4: val = socket.inet_ntop(socket.AF_INET, rd)
            elif typ == 28 and rdlen == 16: val = socket.inet_ntop(socket.AF_INET6, rd)
            elif typ in (2, 5): val = dec_name(data, off)[0]
            elif typ == 15: val = f"{struct.unpack('!H', rd[:2])[0]} {dec_name(data, off + 2)[0]}"
            elif typ == 16:
                parts, i = [], 0
                while i < len(rd):
                    l = rd[i]; parts.append(rd[i + 1:i + 1 + l].decode(errors='replace')); i += 1 + l
                val = ''.join(parts)
            answers.append({"section": sec, "name": name, "type": typ, "ttl": ttl, "data": val})
            off += rdlen
    return {"rcode": flags & 0xF, "ad": bool(flags & 0x20), "answers": answers}


def build_query(name, qtype, do=0):
    ttl = 0x00008000 if do else 0
    return (struct.pack("!HHHHHH", 0x1234, 0x0100, 1, 0, 0, 1)
            + enc_name(name) + struct.pack("!HH", qtype, 1)
            + b'\x00' + struct.pack("!HHIH", 41, 1232, ttl, 0))


class DoT:
    def __init__(self, ip, host):
        self.ip, self.host, self.cert = ip, host, None
        self.connect()

    def connect(self):
        ctx = ssl.create_default_context()
        raw = socket.create_connection((self.ip, 853), timeout=6)
        self.ss = ctx.wrap_socket(raw, server_hostname=self.host)
        self.ss.settimeout(6)
        c = self.ss.getpeercert()
        self.cert = {"san": [v for k, v in c.get('subjectAltName', [])],
                     "issuer": str(c.get('issuer')), "notAfter": c.get('notAfter'),
                     "tls": self.ss.version()}

    def _once(self, framed):
        self.ss.sendall(framed)
        hdr = b''
        while len(hdr) < 2:
            ch = self.ss.recv(2 - len(hdr))
            if not ch: raise EOFError("closed")
            hdr += ch
        ln = struct.unpack("!H", hdr)[0]; data = b''
        while len(data) < ln:
            ch = self.ss.recv(ln - len(data))
            if not ch: break
            data += ch
        return parse_msg(data)

    def query(self, name, qtype, do=0):
        framed = struct.pack("!H", len(build_query(name, qtype, do))) + build_query(name, qtype, do)
        t0 = time.time()
        try:
            r = self._once(framed); r["ms"] = round((time.time() - t0) * 1000); return r
        except Exception:
            try:
                self.connect(); r = self._once(framed)
                r["ms"] = round((time.time() - t0) * 1000); return r
            except Exception as e:
                return {"error": f"{type(e).__name__}: {e}", "ms": round((time.time() - t0) * 1000)}


def doh_ref(provider, name, qtype_str, proxy):
    url = (f"https://1.1.1.1/dns-query?name={name}&type={qtype_str}" if provider == "cf"
           else f"https://dns.google/resolve?name={name}&type={qtype_str}")
    t0 = time.time()
    try:
        p = subprocess.run(["curl", "-s", "-m", "15", "-x", proxy,
                            "-H", "accept: application/dns-json", url],
                           capture_output=True, text=True, timeout=20,
                           env={"PATH": os.environ.get("PATH", "/usr/bin:/bin")})
        j = json.loads(p.stdout)
        ans = [{"name": a.get("name", "").rstrip('.'), "type": a.get("type"),
                "ttl": a.get("TTL"), "data": a.get("data", "").rstrip('.') if isinstance(a.get("data"), str) else a.get("data")}
               for a in (j.get("Answer") or [])]
        return {"rcode": j.get("Status"), "ad": j.get("AD", False), "answers": ans,
                "ms": round((time.time() - t0) * 1000)}
    except Exception as e:
        return {"error": f"{type(e).__name__}: {e}", "ms": round((time.time() - t0) * 1000)}


def avals(r, qtype=1):
    return {a["data"] for a in r.get("answers", []) if a.get("type") == qtype}


def is_private(ip):
    try: return ipaddress.ip_address(ip).is_private
    except Exception: return False


def fresh_query(ip, host, name):
    return DoT(ip, host).query(name, 1)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--quick", action="store_true", help="short corpus")
    ap.add_argument("--candidates", default="", help="comma list, e.g. dot.sb,shecan (default: all)")
    ap.add_argument("--proxy", default=os.environ.get("https_proxy") or os.environ.get("HTTPS_PROXY")
                    or os.environ.get("all_proxy") or "http://localhost:10810")
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    names = [c.strip() for c in args.candidates.split(',') if c.strip()] or list(CANDIDATES)
    corpus = QUICK if args.quick else FULL
    print(f"proxy (references): {args.proxy}\ncorpus: {len(corpus)} tests, candidates: {names}", flush=True)

    results, clients, meta = [], {}, {}
    for name in names:
        c = CANDIDATES[name]
        # bootstrap check via system resolver
        try:
            boot = sorted({i[4][0] for i in socket.getaddrinfo(c["host"], 853)})
        except Exception as e:
            boot = [f"RESOLVE_FAIL: {e}"]
        hijacked = any(is_private(ip) for ip in boot if ':' not in ip)
        print(f"\n[{name}] {c['host']} bootstrap={boot} hijacked={hijacked}", flush=True)
        try:
            cli = DoT(c["ips"][0], c["host"])
            probe = cli.query("example.com", 1)
            if "error" in probe: raise RuntimeError(probe["error"])
            clients[name] = cli
            meta[name] = {"bootstrap": boot, "boot_hijacked": hijacked, "cert": cli.cert,
                          "status": "ok", "first_ip": c["ips"][0]}
            print(f"  DoT ok cert_notAfter={cli.cert['notAfter']} tls={cli.cert['tls']}", flush=True)
        except Exception as e:
            meta[name] = {"bootstrap": boot, "boot_hijacked": hijacked, "status": f"UNREACHABLE: {type(e).__name__}: {e}"}
            print(f"  UNREACHABLE direct DoT: {type(e).__name__}: {e}", flush=True)

    for cat, dname, qts in corpus:
        qt = TYPES[qts]
        entry = {"category": cat, "name": dname, "qtype": qts}
        for cname, cli in clients.items():
            entry[cname] = cli.query(dname, qt)
        entry["ref_cf"] = doh_ref("cf", dname, qts, args.proxy)
        entry["ref_gg"] = doh_ref("gg", dname, qts, args.proxy)
        results.append(entry)
        def fmt(r):
            if "error" in r: return f"ERR {r['error'][:50]}"
            vals = [a["data"] for a in r.get("answers", []) if a.get("type") == qt]
            return f"rcode={r.get('rcode')} {vals[:3]}"
        lines = " | ".join(f"{k}: {fmt(entry[k])}" for k in list(clients)[:2])
        print(f"[{cat}] {dname} {qts} :: {lines} :: refCF {fmt(entry['ref_cf'])}", flush=True)

    # DNSSEC with DO=1
    dnssec = {}
    for dname in ["iana.org", "cloudflare.com", "dnssec-failed.org"]:
        dnssec[dname] = {}
        for cname, cli in clients.items():
            r = cli.query(dname, 1, do=1)
            dnssec[dname][cname] = {"rcode": r.get("rcode"), "ad": r.get("ad"), "error": r.get("error")}
        dnssec[dname]["ref_cf"] = doh_ref("cf", dname, "A", args.proxy)
        print(f"DNSSEC DO=1 {dname}: {dnssec[dname]}", flush=True)

    # summary + fresh re-verification of private-IP hits
    summary = {}
    for cname in clients:
        priv, zero, rmis, total = [], [], 0, 0
        lat = []
        for e in results:
            if e["qtype"] != "A": continue
            total += 1
            r = e.get(cname, {}); mine = avals(r)
            if "ms" in r: lat.append(r["ms"])
            if any(is_private(x) for x in mine): priv.append((e["name"], sorted(mine)))
            if "0.0.0.0" in mine: zero.append(e["name"])
            if r.get("rcode") != e["ref_cf"].get("rcode") and "error" not in e["ref_cf"]: rmis += 1
        summary[cname] = {"totalA": total, "private_ip_hits": priv, "zero_sinkhole": zero,
                          "rcode_mismatch_vs_cf": rmis,
                          "latency_ms_median": sorted(lat)[len(lat)//2] if lat else None}
        print(f"\nSUMMARY {cname}: totalA={total} private={len(priv)} zero={len(zero)} "
              f"rcode_mismatch={rmis} median_ms={summary[cname]['latency_ms_median']}", flush=True)
        for n, v in priv: print(f"  private-hit {n} -> {v}", flush=True)
        if priv:
            print(f"  fresh-connection re-verification ({cname}):", flush=True)
            for n, _ in priv[:6]:
                try:
                    r = fresh_query(CANDIDATES[cname]["ips"][0], CANDIDATES[cname]["host"], n)
                    print(f"    fresh {n}: rcode={r.get('rcode')} {sorted(avals(r))}", flush=True)
                except Exception as ex:
                    print(f"    fresh {n}: ERR {ex}", flush=True)

    out = args.out or os.path.join(TMPDIR, f"dns_candidates_{int(time.time())}.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        json.dump({"meta": meta, "summary": summary, "dnssec_do1": dnssec, "results": results}, f, indent=2)
    print(f"\nSaved {out}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
