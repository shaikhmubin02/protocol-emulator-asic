#!/usr/bin/env python3
"""The blind draw of docs/post-freeze/pool.md.

    scripts/blind_draw.py <randomness-hex>     draw with a given beacon value
    scripts/blind_draw.py --fetch              fetch round 6725846 from drand and draw
    scripts/blind_draw.py --fetch <round>      the same with another round: a dry run, not the draw

The rule, as written in pool.md before the freeze: for each ID of the not-planned pool, compute
SHA-256(randomness + ":" + ID) with the randomness in lowercase hex; sort by that hash as a hex
string, smallest first; take the first eight.

With --fetch the beacon is not taken on trust. The script asks several drand relays and stops
unless they agree, checks that each relay serves the default chain (its hash and public key are
written below), and checks that the randomness is SHA-256 of the signature. If the py_ecc package
is installed (pip install py_ecc) it also checks the BLS signature against the chain's public key:
on this chain the signed message is SHA-256(previous signature + the round as 8 bytes, big end
first). Then nobody has to trust a relay at all.
"""
import hashlib
import json
import os
import re
import sys
import urllib.request

ROUND = 6725846
COUNT = 8
POOL = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "docs", "post-freeze", "pool.md")

# drand's default (mainnet) chain, from https://api.drand.sh/info
CHAIN_HASH = "8990e7a9aaed2ffed73dbd7092123d6f289930540d7651336225dc172e51b2ce"
PUBLIC_KEY = (
    "868f005eb8e6e4ca0a47c8a77ceaa5309a47978a7c71bc5cce96366b5d7a5699"
    "37c529eeda66c7293784a9402801af31"
)
RELAYS = ["https://api.drand.sh", "https://api2.drand.sh", "https://api3.drand.sh", "https://drand.cloudflare.com"]


def pool_ids():
    ids = re.findall(r"^\| (U\d\d) \| ([^|]+) \|", open(POOL).read(), re.M)
    if not ids:
        sys.exit("no IDs found in " + POOL)
    return ids


def draw(randomness):
    randomness = randomness.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", randomness):
        sys.exit("randomness must be 64 hex digits")
    scored = sorted(
        (hashlib.sha256(f"{randomness}:{i}".encode()).hexdigest(), i, name.strip())
        for i, name in pool_ids()
    )
    return scored[:COUNT]


def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "blind_draw.py"})
    return json.load(urllib.request.urlopen(req, timeout=30))


def fetch(rnd):
    seen = {}
    for relay in RELAYS:
        try:
            info = get(f"{relay}/info")
            beacon = get(f"{relay}/public/{rnd}")
        except Exception as e:
            print(f"{relay}: not reachable ({e})")
            continue
        if info.get("hash") != CHAIN_HASH or info.get("public_key") != PUBLIC_KEY:
            sys.exit(f"{relay} does not serve the default chain: {info}")
        if beacon.get("round") != rnd:
            sys.exit(f"{relay}: unexpected beacon {beacon}")
        sig = beacon["signature"]
        randomness = hashlib.sha256(bytes.fromhex(sig)).hexdigest()
        if beacon.get("randomness", randomness) != randomness:
            sys.exit(f"{relay}: the randomness is not SHA-256 of the signature")
        seen[relay] = (sig, beacon["previous_signature"])
        print(f"{relay}: round {rnd}, signature {sig[:16]}...")
    if len(seen) < 2:
        sys.exit("fewer than two relays answered; try again later")
    if len(set(seen.values())) != 1:
        sys.exit("the relays disagree")
    sig, prev = next(iter(seen.values()))
    try:
        from py_ecc.bls import G2Basic
    except ImportError:
        print("py_ecc is not installed: the BLS signature was not checked (pip install py_ecc)")
    else:
        msg = hashlib.sha256(bytes.fromhex(prev) + rnd.to_bytes(8, "big")).digest()
        if not G2Basic.Verify(bytes.fromhex(PUBLIC_KEY), msg, bytes.fromhex(sig)):
            sys.exit("the BLS signature does not verify")
        print("BLS signature verified against the chain's public key")
    return hashlib.sha256(bytes.fromhex(sig)).hexdigest()


def main():
    args = sys.argv[1:]
    if args[:1] == ["--fetch"] and len(args) <= 2:
        rnd = int(args[1]) if len(args) == 2 else ROUND
        randomness = fetch(rnd)
        print(f"drand round {rnd}: randomness {randomness}")
        if rnd != ROUND:
            print(f"DRY RUN: round {rnd} is not round {ROUND}, so this is not the draw")
    elif len(args) == 1 and not args[0].startswith("-"):
        randomness = args[0]
    else:
        sys.exit(__doc__)
    for h, i, name in draw(randomness):
        print(f"{i}  {h[:16]}  {name}")


if __name__ == "__main__":
    main()
