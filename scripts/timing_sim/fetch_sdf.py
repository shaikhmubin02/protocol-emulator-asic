# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
"""Fetch the files a timed gate-level simulation needs from a gds run's GDS_logs artifact,
without downloading all of it (about 420 MB): HTTP range requests read the zip's directory and
then just these members.
  runs/wokwi/final/sdf/<corner>/*.sdf   the SDF of each corner, from the sign-off timing analysis
  runs/wokwi/final/nl/*.nl.v            the netlist those belong to
  runs/wokwi/57-openroad-stapostpnr/summary.rpt   the sign-off timing summary
usage: python3 fetch_sdf.py <repo owner/name> <gds run id> <out dir>
Needs a GitHub token (artifacts need one even for public repositories): GH_TOKEN, or `gh`."""
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile

WANT = [r"final/sdf/[^/]+/[^/]+\.sdf$", r"final/nl/[^/]+\.nl\.v$", r"stapostpnr/summary\.rpt$"]


def token():
    t = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    return t or subprocess.run(["gh", "auth", "token"], capture_output=True, text=True, check=True).stdout.strip()


def api(path):
    req = urllib.request.Request("https://api.github.com/" + path,
                                 headers={"Authorization": "Bearer " + token(),
                                          "Accept": "application/vnd.github+json"})
    return urllib.request.urlopen(req, timeout=60)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def blob_url(repo, art):
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/actions/artifacts/{art}/zip",
                                 headers={"Authorization": "Bearer " + token()})
    try:
        urllib.request.build_opener(NoRedirect).open(req, timeout=60)
    except urllib.error.HTTPError as e:
        if e.code in (301, 302, 303, 307, 308):
            return e.headers["Location"]
        raise
    raise RuntimeError("no download address for the artifact")


class RangeFile:
    """A read-only, seekable file over HTTP range requests, 1 MB at a time."""
    BLOCK = 1 << 20

    def __init__(self, repo, art):
        self.repo, self.art = repo, art
        self.url = blob_url(repo, art)
        self.pos, self.cache, self.fetched = 0, {}, 0
        self.size = self._get(0, 0)[1]

    def _get(self, a, b):
        for attempt in range(8):
            try:
                req = urllib.request.Request(self.url, headers={"Range": f"bytes={a}-{b}"})
                with urllib.request.urlopen(req, timeout=120) as r:
                    data, cr = r.read(), r.headers.get("Content-Range", "")
                self.fetched += len(data)
                return data, int(cr.rsplit("/", 1)[1])
            except (urllib.error.URLError, OSError) as e:
                print(f"  retrying bytes {a}-{b}: {e}", file=sys.stderr)
                time.sleep(3)
                if isinstance(e, urllib.error.HTTPError) and e.code in (401, 403, 404):
                    self.url = blob_url(self.repo, self.art)  # the address expires
        raise RuntimeError("range request failed")

    def _block(self, i):
        if i not in self.cache:
            a = i * self.BLOCK
            self.cache[i] = self._get(a, min(self.size, a + self.BLOCK) - 1)[0]
            if len(self.cache) > 64:
                self.cache.pop(next(iter(self.cache)))
        return self.cache[i]

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, off, whence=0):
        self.pos = off if whence == 0 else self.pos + off if whence == 1 else self.size + off
        return self.pos

    def read(self, n=-1):
        n = self.size - self.pos if n is None or n < 0 else min(n, self.size - self.pos)
        out = bytearray()
        while n > 0:
            i, o = divmod(self.pos, self.BLOCK)
            part = self._block(i)[o:o + n]
            out += part
            self.pos += len(part)
            n -= len(part)
        return bytes(out)


def main():
    repo, run, out = sys.argv[1:4]
    import json
    arts = json.load(api(f"repos/{repo}/actions/runs/{run}/artifacts"))["artifacts"]
    art = next(a for a in arts if a["name"] == "GDS_logs")
    if art["expired"]:
        sys.exit("the GDS_logs artifact of this run has expired")
    f = RangeFile(repo, art["id"])
    z = zipfile.ZipFile(f)
    for m in z.infolist():
        if any(re.search(p, m.filename) for p in WANT):
            z.extract(m, out)
            print(f"{m.filename} ({m.file_size} bytes)")
    print(f"read {f.fetched} of {f.size} bytes")


main()
