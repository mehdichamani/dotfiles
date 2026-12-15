#!/usr/bin/env python3
"""subx - extract a soft text subtitle track from a remote MKV over HTTP Range.

Nothing but the Matroska index and the subtitle blocks is downloaded:

    SeekHead -> Tracks -> Cues -> one tiny range per subtitle block -> .srt

The video/audio packets are never touched, so a 2 GB movie costs a couple of
megabytes of traffic. Only the Python standard library is required.

Region-locked mirrors only accept a direct connection, so subx deliberately
ignores http_proxy / https_proxy / all_proxy and talks to the mirror itself.
If a VPN/TUN app is active, the exit IP becomes foreign and the mirror answers
403/503 with an IP-restriction page; subx detects that and explains the fix.

Requirements:
  * MKV with Cues (mkvmerge output has them; live/streamed files usually not)
  * HTTP Range support on the server (206 Partial Content)
  * a soft text subtitle track (S_TEXT/...); hardsubs cannot be extracted

Usage:
    subx <URL> [-o OUT.srt] [-t N] [-c] [--list]

Examples:
    subx https://cdn.example.com/movie.mkv --check
    subx https://cdn.example.com/movie.mkv --list
    subx https://cdn.example.com/movie.mkv -o movie.srt
    subx https://cdn.example.com/movie.mkv -t 3 -o movie.fa.srt
"""

from __future__ import annotations

import argparse
import html
import http.client
import os
import re
import ssl
import struct
import sys
import time
from dataclasses import dataclass
from pathlib import PurePosixPath
from typing import Dict, List, Optional, Tuple
from urllib.parse import urljoin, urlparse

VERSION = "1.1.0"

DEFAULT_TIMEOUT = 30.0
DEFAULT_RETRIES = 4
USER_AGENT = "Mozilla/5.0 (subx)"
MAX_ELEMENT = 64 * 1024 * 1024  # refuse absurd element sizes (corrupt index guard)

PROXY_VARS = ("http_proxy", "https_proxy", "all_proxy",
              "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")

# Markers of an "IP/region not allowed" page, in English and Persian.
GEO_MARKERS = re.compile(
    r"your ip|ip address|ip address is|vpn|region|country|geo|"
    # Persian equivalents: filter-breaker (VPN), Iran, available
    r"\u0641\u06cc\u0644\u062a\u0631\u0634\u06a9\u0646|\u0627\u06cc\u0631\u0627\u0646|\u062f\u0633\u062a\u0631\u0633",
    re.I,
)

UNSET_PROXIES = ("http_proxy https_proxy all_proxy "
                 "HTTP_PROXY HTTPS_PROXY ALL_PROXY")

EBML_HEADER = 0x1A45DFA3
SEGMENT = 0x18538067
SEEK_HEAD = 0x114D9B74
SEEK = 0x4DBB
SEEK_ID = 0x53AB
SEEK_POSITION = 0x53AC
TRACKS = 0x1654AE6B
TRACK_ENTRY = 0xAE
TRACK_NUMBER = 0xD7
TRACK_TYPE = 0x83
CODEC_ID = 0x86
LANGUAGE = 0x22B59C
CUES = 0x1C53BB6B
CUE_POINT = 0xBB
CUE_TIME = 0xB3
CUE_TRACK_POSITIONS = 0xB7
CUE_TRACK = 0xF7
CUE_CLUSTER_POSITION = 0xF1
CUE_RELATIVE_POSITION = 0xF0
CUE_DURATION = 0xB2
CLUSTER = 0x1F43B675
BLOCK_GROUP = 0xA0
BLOCK = 0xA1
BLOCK_DURATION = 0x9B
SIMPLE_BLOCK = 0xA3

TRACK_TYPE_SUBTITLE = 17
PREFERRED_LANGS = ("fa", "per", "fas")

MIRROR_HINT = (
    "  The mirror answered with an IP/region restriction notice, so it only\n"
    "  serves specific countries and your current exit IP is outside them.\n"
    "  A VPN/TUN app (Karing, WireGuard, OpenVPN, ...) changes the exit IP\n"
    "  even when a shell proxy is configured.\n"
    "  Fix:\n"
    "    1. Turn the VPN/TUN app off.\n"
    "    2. Unset shell proxies for the other tools as well:\n"
    f"         unset {UNSET_PROXIES}\n"
    "    3. Verify the mirror without downloading a subtitle:\n"
    "         subx \"<URL>\" --check\n"
)


# --------------------------------------------------------------------------
# Errors and diagnostics
# --------------------------------------------------------------------------
class SubxError(RuntimeError):
    """Fatal, user-facing failure."""


class GeoBlockedError(SubxError):
    """The mirror refuses this IP address (VPN/proxy/region)."""


class RangeUnsupportedError(SubxError):
    """The server ignores Range and would stream the whole file."""


def shell_proxies() -> Dict[str, str]:
    """Proxy variables exported in this shell (subx itself ignores them)."""
    found: Dict[str, str] = {}
    for name in PROXY_VARS:
        value = os.environ.get(name, "").strip()
        if value:
            found[name] = value
    return found


def proxy_summary() -> Optional[str]:
    """Unique proxy endpoints from the environment, for messages."""
    values = sorted(set(shell_proxies().values()))
    return ", ".join(values) if values else None


def body_text(body: bytes, limit: int = 8192) -> str:
    """HTML response -> single line of visible text (ASCII only)."""
    text = body[:limit].decode("utf-8", "replace")
    text = re.sub(r"(?is)<(script|style)[^>]*>.*?</\1>", " ", text)
    text = re.sub(r"(?s)<[^>]+>", " ", text)
    text = re.sub(r"\s+", " ", html.unescape(text)).strip()
    text = "".join(ch for ch in text if 32 <= ord(ch) < 127)
    return re.sub(r"\s+", " ", text).strip()


def looks_ip_restricted(status: int, body: bytes) -> bool:
    """True when a 403/451/503 page looks like an IP or region block."""
    if status not in (403, 451, 503):
        return False
    raw = body[:8192].decode("utf-8", "replace")
    raw = re.sub(r"(?is)<(script|style)[^>]*>.*?</\1>", " ", raw)
    raw = re.sub(r"(?s)<[^>]+>", " ", raw)
    return bool(GEO_MARKERS.search(raw))


def geo_block_error(status: int, reason: str, host: str) -> GeoBlockedError:
    """Readable error for a region-locked mirror."""
    detail = f"the mirror refused this IP address (HTTP {status} {reason})"
    if host:
        detail += f"\n  host: {host}"
    proxies = proxy_summary()
    if proxies:
        detail += f"\n  shell proxy: {proxies} (ignored - subx connects directly)"
    return GeoBlockedError(detail + "\n" + MIRROR_HINT)


# --------------------------------------------------------------------------
# EBML primitives
# --------------------------------------------------------------------------
def rid(d: bytes, p: int) -> Tuple[int, int]:
    """EBML element ID at p -> (id_int, id_length). Marker bits kept."""
    if p >= len(d):
        raise SubxError("truncated EBML: element ID past end of buffer")
    b = d[p]
    length, mask = 1, 0x80
    while not (b & mask):
        length += 1
        mask >>= 1
        if length > 4:
            raise SubxError(f"invalid EBML element ID at {p}")
    if p + length > len(d):
        raise SubxError(f"truncated EBML element ID at {p}")
    return int.from_bytes(d[p:p + length], "big"), length


def rsz(d: bytes, p: int) -> Tuple[int, int, bool]:
    """EBML vint size at p -> (value, length, is_unknown)."""
    if p >= len(d):
        raise SubxError("truncated EBML: size past end of buffer")
    b = d[p]
    length, mask = 1, 0x80
    while not (b & mask):
        length += 1
        mask >>= 1
        if length > 8:
            raise SubxError(f"invalid EBML size at {p}")
    if p + length > len(d):
        raise SubxError(f"truncated EBML size at {p}")
    value = b & (0xFF >> length)
    for i in range(1, length):
        value = (value << 8) | d[p + i]
    return value, length, value == (1 << (7 * length)) - 1


def children(d: bytes, start: int, end: int):
    """Yield (id, element_pos, content_start, content_end) for direct children."""
    end = min(end, len(d))
    p = start
    while p < end:
        eid, idl = rid(d, p)
        size, szl, unknown = rsz(d, p + idl)
        if unknown:  # only Segment/Cluster may use unknown size; not our children
            raise SubxError(f"unknown-size element {eid:08x} at {p}")
        cs = p + idl + szl
        yield eid, p, cs, cs + size
        p = cs + size


def uint(d: bytes, cs: int, ce: int) -> int:
    return int.from_bytes(d[cs:ce], "big")


# --------------------------------------------------------------------------
# Remote file over HTTP Range
# --------------------------------------------------------------------------
class Remote:
    """Random-access reader for one remote file using byte ranges."""

    def __init__(self, url: str, timeout: float = DEFAULT_TIMEOUT,
                 retries: int = DEFAULT_RETRIES) -> None:
        self.timeout = timeout
        self.retries = max(1, retries)
        self.ctx = ssl.create_default_context()
        self.bytes_received = 0
        self.requests = 0
        self.total_size: Optional[int] = None
        self.conn: Optional[http.client.HTTPConnection] = None

        final = self._resolve(url)
        u = urlparse(final)
        self.scheme = u.scheme or "https"
        self.host = u.hostname or ""
        if not self.host:
            raise SubxError(f"could not resolve a host from {final!r}")
        self.port = u.port or (443 if self.scheme == "https" else 80)
        self.path = (u.path or "/") + (f"?{u.query}" if u.query else "")
        self.final_url = final

    # -- connection plumbing ------------------------------------------------
    def _new_conn(self, scheme: str, host: str, port: int):
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=self.timeout,
                                               context=self.ctx)
        return http.client.HTTPConnection(host, port, timeout=self.timeout)

    def _drop(self) -> None:
        if self.conn is not None:
            try:
                self.conn.close()
            except Exception:
                pass
            self.conn = None

    def _resolve(self, url: str) -> str:
        """Follow the (often rotating) mirror redirect once and keep the final URL."""
        u = urlparse(url)
        if u.scheme not in ("http", "https"):
            raise SubxError(f"unsupported URL scheme: {u.scheme or '(none)'!r}")
        if not u.hostname:
            raise SubxError(f"invalid URL: {url!r}")
        port = u.port or (443 if u.scheme == "https" else 80)
        conn = self._new_conn(u.scheme, u.hostname, port)
        try:
            path = (u.path or "/") + (f"?{u.query}" if u.query else "")
            conn.request("GET", path, headers={
                "Range": "bytes=0-0",
                "User-Agent": USER_AGENT,
                "Accept-Encoding": "identity",
            })
            resp = conn.getresponse()
            status, reason = resp.status, resp.reason
            location = resp.getheader("Location")
            if status in (301, 302, 303, 307, 308) and location:
                return urljoin(url, location)
            if status in (200, 206):
                return url
            body = resp.read(8192)
            if looks_ip_restricted(status, body):
                raise geo_block_error(status, reason, u.hostname)
            detail = f"cannot open the link: HTTP {status} {reason}"
            snippet = body_text(body)
            if snippet:
                detail += f"\n  server said: {snippet[:160]}"
            if status == 404:
                detail += "\n  the direct link probably expired - refresh it."
            raise SubxError(detail)
        except (SubxError, GeoBlockedError):
            raise
        except Exception as exc:
            raise SubxError(
                f"cannot reach {u.hostname}:{port} - {exc}\n"
                "  Check the network/VPN and that the direct link still works."
            ) from exc
        finally:
            try:
                conn.close()
            except Exception:
                pass

    # -- ranged reads -------------------------------------------------------
    def fetch(self, start: int, end: int) -> bytes:
        """Inclusive byte range -> bytes. Retries on a fresh connection."""
        if end < start:
            raise SubxError(f"bad range {start}-{end}")
        last: Optional[str] = None
        for attempt in range(self.retries):
            try:
                if self.conn is None:
                    self.conn = self._new_conn(self.scheme, self.host, self.port)
                self.conn.request("GET", self.path, headers={
                    "Range": f"bytes={start}-{end}",
                    "User-Agent": USER_AGENT,
                    "Accept-Encoding": "identity",
                })
                resp = self.conn.getresponse()
                self.requests += 1

                if resp.status == 206:
                    body = resp.read()
                    self.bytes_received += len(body)
                    self._remember_size(resp)
                    return body

                # Never read a 200 body: that would download the whole movie.
                snippet = resp.read(8192)
                self.bytes_received += len(snippet)
                if resp.status == 200:
                    self._drop()
                    raise RangeUnsupportedError(
                        f"{self.host} does not support HTTP Range requests\n"
                        "  It answered 200 with the whole file, so subx stopped\n"
                        "  before downloading anything.\n"
                        "  Without Range support this method cannot work.\n"
                        "  Download the file once and extract locally:\n"
                        "      mkvextract tracks movie.mkv 2:movie.srt"
                    )
                if looks_ip_restricted(resp.status, snippet):
                    self._drop()
                    raise geo_block_error(resp.status, resp.reason, self.host)
                if resp.status in (404, 410):
                    self._drop()
                    raise SubxError(
                        f"not found on {self.host} (HTTP {resp.status} {resp.reason})\n"
                        "  The direct link expired or the file moved - refresh it."
                    )
                if resp.status == 416:
                    self._drop()
                    raise SubxError(
                        f"range {start}-{end} is outside the file (HTTP 416)\n"
                        "  The file may have changed since the index was read."
                    )
                detail = f"HTTP {resp.status} {resp.reason}"
                text = body_text(snippet)
                if text:
                    detail += f" - {text[:160]}"
                last = detail
                self._drop()
                time.sleep(min(0.5 * (2 ** attempt), 4.0))
            except (GeoBlockedError, RangeUnsupportedError):
                raise
            except SubxError:
                self._drop()
                raise
            except Exception as exc:  # dropped keep-alive, timeout, TLS hiccup
                last = repr(exc)
                self._drop()
                time.sleep(min(0.5 * (2 ** attempt), 4.0))

        raise SubxError(
            f"cannot read bytes {start}-{end} from {self.host}:{self.port} "
            f"after {self.retries} attempts\n"
            f"  last error: {last}\n"
            "  - the mirror may be down or the link may have expired\n"
            "  - a VPN/firewall that allows the first request but drops\n"
            "    keep-alive connections behaves the same way\n"
            "  - test the link alone with: subx \"<URL>\" --check"
        )

    def _remember_size(self, resp: http.client.HTTPResponse) -> None:
        if self.total_size is not None:
            return
        content_range = resp.getheader("Content-Range") or ""
        if "/" in content_range:
            total = content_range.rsplit("/", 1)[1].strip()
            if total.isdigit():
                self.total_size = int(total)

    def fetch_element(self, abs_pos: int, first: int = 2048):
        """Read one whole EBML element -> (id, buffer, header_len, total_len)."""
        body = self.fetch(abs_pos, abs_pos + first - 1)
        eid, idl = rid(body, 0)
        size, szl, unknown = rsz(body, idl)
        if unknown:
            raise SubxError(f"element {eid:08x} at {abs_pos} has unknown size")
        total = idl + szl + size
        if total > MAX_ELEMENT:
            raise SubxError(f"element {eid:08x} at {abs_pos} is implausibly large ({total} B)")
        if total > len(body):
            body += self.fetch(abs_pos + len(body), abs_pos + total - 1)
        return eid, body, idl + szl, total

    def close(self) -> None:
        self._drop()


# --------------------------------------------------------------------------
# Matroska structure
# --------------------------------------------------------------------------
@dataclass
class Track:
    number: int
    codec: str
    language: Optional[str]


@dataclass
class Cue:
    time_ms: int
    cluster_abs: int
    relative: int
    duration_ms: Optional[int]


def parse_head(remote: Remote) -> Tuple[int, Dict[bytes, int]]:
    """Return (segment_content_start, {element_id_bytes: segment_relative_pos})."""
    head = remote.fetch(0, 65535)
    eid, idl = rid(head, 0)
    if eid != EBML_HEADER:
        raise SubxError("not a Matroska/WebM file (no EBML header)")
    size, szl, _ = rsz(head, idl)
    seg_pos = idl + szl + size
    sid, sidl = rid(head, seg_pos)
    if sid != SEGMENT:
        raise SubxError("EBML header is not followed by a Segment")
    _ssz, sszl, _ = rsz(head, seg_pos + sidl)
    seg_start = seg_pos + sidl + sszl  # Seek positions are relative to this

    seek_abs: Optional[int] = None
    try:
        for cid, cpos, _cs, _ce in children(head, seg_start, len(head)):
            if cid == SEEK_HEAD:
                seek_abs = cpos
                break
            if cid == CLUSTER:  # clusters first => no index at the front
                break
    except SubxError:
        pass
    if seek_abs is None:
        raise SubxError("no SeekHead in front of the Segment (unindexed stream?)")

    _eid, sbody, scs, _total = remote.fetch_element(seek_abs, first=65536)
    seek: Dict[bytes, int] = {}
    for eid, _p, cs, ce in children(sbody, scs, len(sbody)):
        if eid != SEEK:
            continue
        target = None
        pos = None
        for e2, _p2, cs2, ce2 in children(sbody, cs, ce):
            if e2 == SEEK_ID:
                target = sbody[cs2:ce2]
            elif e2 == SEEK_POSITION:
                pos = uint(sbody, cs2, ce2)
        if target is not None and pos is not None:
            seek[target] = pos
    return seg_start, seek


def parse_tracks(remote: Remote, seg_start: int, seek: Dict[bytes, int]) -> List[Track]:
    key = TRACKS.to_bytes(4, "big")
    if key not in seek:
        raise SubxError("no Tracks element in SeekHead")
    _eid, data, cs, _total = remote.fetch_element(seg_start + seek[key], first=65536)
    tracks: List[Track] = []
    for eid, _p, cs2, ce2 in children(data, cs, len(data)):
        if eid != TRACK_ENTRY:
            continue
        number = ttype = None
        codec = lang = None
        for e2, _p2, cs3, ce3 in children(data, cs2, ce2):
            if e2 == TRACK_NUMBER:
                number = uint(data, cs3, ce3)
            elif e2 == TRACK_TYPE:
                ttype = uint(data, cs3, ce3)
            elif e2 == CODEC_ID:
                codec = data[cs3:ce3].decode("ascii", "replace")
            elif e2 == LANGUAGE:
                lang = data[cs3:ce3].decode("utf-8", "replace")
        if ttype == TRACK_TYPE_SUBTITLE and codec and codec.startswith("S_TEXT") and number:
            tracks.append(Track(number, codec, lang))
    return tracks


def parse_cues(remote: Remote, seg_start: int, seek: Dict[bytes, int],
               track_number: int) -> List[Cue]:
    key = CUES.to_bytes(4, "big")
    if key not in seek:
        raise SubxError(
            "no Cues in SeekHead: block positions are unknown without a full scan.\n"
            "  Remux locally first (mkvmerge -o fixed.mkv broken.mkv)."
        )
    _eid, body, cs, _total = remote.fetch_element(seg_start + seek[key], first=65536)
    cues: List[Cue] = []
    for eid, _p, cs2, ce2 in children(body, cs, len(body)):
        if eid != CUE_POINT:
            continue
        time_ms = None
        positions = []
        for e2, _p2, cs3, ce3 in children(body, cs2, ce2):
            if e2 == CUE_TIME:
                time_ms = uint(body, cs3, ce3)
            elif e2 == CUE_TRACK_POSITIONS:
                entry = {}
                for e3, _p3, cs4, ce4 in children(body, cs3, ce3):
                    entry[e3] = uint(body, cs4, ce4)
                positions.append(entry)
        if time_ms is None:
            continue
        for entry in positions:
            if entry.get(CUE_TRACK) != track_number:
                continue
            cluster = entry.get(CUE_CLUSTER_POSITION)
            if cluster is None:
                continue
            cues.append(Cue(time_ms, seg_start + cluster,
                            entry.get(CUE_RELATIVE_POSITION, 0),
                            entry.get(CUE_DURATION)))
    cues.sort(key=lambda c: (c.time_ms, c.cluster_abs, c.relative))
    return cues


def parse_block_payload(b: bytes) -> Tuple[int, int, int, bytes]:
    ln, mask = 1, 0x80
    while not (b[0] & mask):
        ln += 1
        mask >>= 1
        if ln > 8:
            raise SubxError("invalid block track vint")
    track = int.from_bytes(b[:ln], "big") & ((1 << (7 * ln)) - 1)
    ts_rel = struct.unpack(">h", b[ln:ln + 2])[0]
    flags = b[ln + 2]
    return track, ts_rel, flags, b[ln + 3:]


# --------------------------------------------------------------------------
# Extraction
# --------------------------------------------------------------------------
def extract_events(remote: Remote, cues: List[Cue], verbose: bool = True, stream=None):
    """Walk the cues and pull only the subtitle blocks -> [(start, end|None, text)]."""
    stream = stream or sys.stdout
    cluster_hdr_len: Dict[int, int] = {}
    events: List[List[object]] = []
    total = len(cues)
    for i, cue in enumerate(cues):
        # CueRelativePosition counts from the Cluster *data* start, i.e. after
        # ID (4 B) + size vint. Parse and cache that header length per cluster.
        if cue.cluster_abs not in cluster_hdr_len:
            hdr = remote.fetch(cue.cluster_abs, cue.cluster_abs + 15)
            _e, il = rid(hdr, 0)
            _s, sl, _u = rsz(hdr, il)
            cluster_hdr_len[cue.cluster_abs] = il + sl
        block_abs = cue.cluster_abs + cluster_hdr_len[cue.cluster_abs] + cue.relative
        eid, body, cs, ce = remote.fetch_element(block_abs)

        text: Optional[bytes] = None
        duration = cue.duration_ms
        flags = 0
        if eid == BLOCK_GROUP:
            for e2, _p, cs2, ce2 in children(body, cs, ce):
                if e2 == BLOCK:
                    _tr, _ts, flags, text = parse_block_payload(body[cs2:ce2])
                elif e2 == BLOCK_DURATION:  # overrides CueDuration
                    duration = uint(body, cs2, ce2)
        elif eid == SIMPLE_BLOCK:
            _tr, _ts, flags, text = parse_block_payload(body[cs:ce])
        else:
            print(f"  cue {i}: unexpected element {eid:08x} at {block_abs}",
                  file=sys.stderr)
            continue

        if (flags >> 1) & 0x3:
            print(f"  cue {i}: lacing not supported, skipped", file=sys.stderr)
            continue
        if text is None:
            print(f"  cue {i}: no block payload at {block_abs}", file=sys.stderr)
            continue

        start = cue.time_ms
        end = start + duration if duration else None
        events.append([start, end, text.decode("utf-8", "replace")])
        if verbose and (i + 1) % 200 == 0:
            print(f"  {i + 1}/{total}  requests={remote.requests} "
                  f"bytes={remote.bytes_received}", file=stream, flush=True)
    return events


def fill_missing_durations(events) -> None:
    """A cue without BlockDuration/CueDuration borrows the next cue's start."""
    for i, event in enumerate(events):
        if event[1] is not None:
            continue
        nxt = next((e[0] for e in events[i + 1:] if e[0] > event[0]), None)
        if nxt is not None and nxt - event[0] <= 15000:
            event[1] = nxt
        else:
            event[1] = event[0] + 3000


# --------------------------------------------------------------------------
# SRT output
# --------------------------------------------------------------------------
def clean_text(txt: str) -> str:
    txt = re.sub(r"\{[^}]*\}", "", txt)                   # ASS override tags {\c...}
    txt = re.sub(r"<font[^>]*>", "", txt, flags=re.I)     # <font ...> (keep <b>/<i>)
    txt = txt.replace("</font>", "")
    txt = txt.replace("\r\n", "\n").replace("\r", "\n")
    return "\n".join(line.rstrip() for line in txt.split("\n")).strip("\n")


def srt_ts(ms: int) -> str:
    h, ms = divmod(int(ms), 3600000)
    m, ms = divmod(ms, 60000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def render_srt(events) -> str:
    blocks: List[str] = []
    for start, end, raw in events:
        txt = clean_text(raw)
        if not txt.strip():
            continue
        blocks.append(f"{len(blocks) + 1}\n{srt_ts(start)} --> {srt_ts(end)}\n{txt}\n")
    return "\n".join(blocks)


def human_size(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024.0
    return f"{n:.1f} GB"


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------
def default_output(url: str) -> str:
    name = PurePosixPath(urlparse(url).path).name
    stem = name.rsplit(".", 1)[0] if "." in name else name
    return (stem or "subtitles") + ".srt"


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="subx",
        description="Extract a soft text subtitle track from a remote MKV over HTTP Range.",
        epilog=__doc__.split("Usage:")[1].strip() if "Usage:" in __doc__ else None,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("url", help="direct http(s) link to the .mkv file")
    ap.add_argument("-o", "--output", metavar="FILE",
                    help="output .srt path, or '-' for stdout "
                         "(default: <video name>.srt in the current directory)")
    ap.add_argument("-t", "--track", type=int, metavar="N",
                    help="force a subtitle TrackNumber (see --list)")
    ap.add_argument("-l", "--list", action="store_true",
                    help="list soft text subtitle tracks and exit")
    ap.add_argument("-c", "--check", action="store_true",
                    help="probe the link (redirect, Range support, size) and exit")
    ap.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT, metavar="SEC",
                    help=f"per-request timeout (default: {DEFAULT_TIMEOUT:g})")
    ap.add_argument("--retries", type=int, default=DEFAULT_RETRIES, metavar="N",
                    help=f"attempts per range request (default: {DEFAULT_RETRIES})")
    ap.add_argument("--version", action="version", version=f"subx {VERSION}")
    return ap


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    output = args.output or default_output(args.url)
    # `-o -` writes the SRT to stdout, so every status line must go to stderr.
    log = sys.stderr if output == "-" else sys.stdout

    proxies = proxy_summary()
    if proxies:
        print(f"note: shell proxy {proxies} is ignored; subx connects directly",
              file=log)

    remote: Optional[Remote] = None
    try:
        remote = Remote(args.url, timeout=args.timeout, retries=args.retries)
        if args.check:
            print(f"final URL: {remote.final_url}", file=log)
            remote.fetch(0, 0)
            print("range support: yes (HTTP 206)", file=log)
            if remote.total_size:
                print(f"file size: {human_size(remote.total_size)} "
                      f"({remote.total_size} bytes)", file=log)
            print(f"traffic: {remote.requests} requests, "
                  f"{human_size(remote.bytes_received)}", file=log)
            print("link is usable", file=log)
            return 0

        seg_start, seek = parse_head(remote)
        tracks = parse_tracks(remote, seg_start, seek)

        print(f"text subtitle tracks ({len(tracks)}):", file=log)
        for t in tracks:
            print(f"  track {t.number}: {t.codec}  lang={t.language or '-'}", file=log)
        if not tracks:
            raise SubxError("no S_TEXT subtitle track (hardsubbed or no subtitles?)")
        if args.list:
            return 0

        if args.track is not None:
            if not any(t.number == args.track for t in tracks):
                raise SubxError(
                    f"track {args.track} is not a text subtitle track; "
                    f"available: {', '.join(str(t.number) for t in tracks)}"
                )
            chosen = args.track
        else:
            pick = next((t for t in tracks if (t.language or "").lower() in PREFERRED_LANGS),
                        tracks[0])
            chosen = pick.number
        print(f"chosen track: {chosen}", file=log)

        cues = parse_cues(remote, seg_start, seek, chosen)
        print(f"subtitle cues: {len(cues)}", file=log)
        if not cues:
            raise SubxError("track has no cues (empty subtitle track?)")

        events = extract_events(remote, cues, stream=log)
        fill_missing_durations(events)

        srt = render_srt(events)
        if output == "-":
            sys.stdout.write(srt)
        else:
            with open(output, "w", encoding="utf-8", newline="\n") as fh:
                fh.write(srt)
            print(f"done: {srt.count(' --> ')} cues -> {output}", file=log)

        share = ""
        if remote.total_size:
            percent = remote.bytes_received / remote.total_size * 100
            share = f" ({percent:.2f}% of {human_size(remote.total_size)})"
        print(f"traffic: {remote.requests} requests, "
              f"{human_size(remote.bytes_received)}{share}", file=log)
        return 0
    except GeoBlockedError as exc:
        print(f"subx: error: {exc}", file=sys.stderr)
        return 3
    except RangeUnsupportedError as exc:
        print(f"subx: error: {exc}", file=sys.stderr)
        return 4
    except SubxError as exc:
        print(f"subx: error: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("\nsubx: interrupted", file=sys.stderr)
        return 130
    finally:
        if remote is not None:
            remote.close()


if __name__ == "__main__":
    sys.exit(main())
