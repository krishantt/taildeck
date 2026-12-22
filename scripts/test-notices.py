"""Regression test for scripts/notices.py against built release binaries.

usage: test-notices.py [BINARY...]   (default: the binaries build.sh puts in build/release)
"""
import re, subprocess, sys, tempfile
from pathlib import Path

repo = Path(__file__).resolve().parent.parent
app = repo / "build/release/TailDeck.app/Contents/MacOS"
binaries = sys.argv[1:] or [app / "router", app / "tailscale", app / "tailscaled", repo / "build/release/np.com.krishant.taildeck.helper"]

with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / "notices.txt"
    subprocess.run([sys.executable, repo / "scripts/notices.py", out, *binaries], check=True)
    text = out.read_text()
    if not sys.argv[1:]:
        resources = app.parent / "Resources"
        assert text == (resources / "ThirdPartyNotices.txt").read_text()
        assert (repo / "LICENSE").read_bytes() == (resources / "TailDeck-LICENSE").read_bytes()

sections = dict(re.findall(r"^==== (.+?) ====\n(.*?)(?=^==== |\Z)", text, re.M | re.S))
expected = set()
for b in binaries:
    for row in subprocess.check_output(["go", "version", "-m", b], text=True).splitlines():
        f = row.split("\t")[1:]
        if f and f[0] == "dep": expected.add(f"{f[1]}@{f[2]}")
missing = expected - sections.keys()
assert not missing, f"linked modules without notices: {sorted(missing)}"
for name, body in sections.items():
    assert re.search(r"^---- (.*/)?(LICEN[CS]E|COPYING)[^/]* ----$", body, re.M), f"{name}: no license file"

go = next(s for s in sections if s.startswith("Go standard library"))
checks = {
    go: ["---- LICENSE ----", "Copyright 2009 The Go Authors", "---- src/vendor/golang.org/x/net/LICENSE ----"],
    "tailscale.com@v1.106.7": ["---- LICENSE ----", "---- PATENTS ----", "Tailscale Inc"],
}
for name, body in sections.items():
    if name.startswith("github.com/klauspost/compress@"):
        checks[name] = ["---- zstd/internal/xxhash/LICENSE.txt ----", "Copyright (c) 2016 Caleb Spare"]
    if name.startswith(("github.com/aws/aws-sdk-go-v2@", "github.com/aws/smithy-go@")):
        checks[name] = ["---- internal/sync/singleflight/LICENSE ----", "---- NOTICE"]
assert any(k.startswith("github.com/klauspost/compress@") for k in checks), "xxhash (Caleb Spare) module not linked"
assert any(k.startswith("github.com/aws/") for k in checks), "AWS singleflight module not linked"
for name, needles in checks.items():
    assert name in sections, f"missing section {name}"
    for n in needles:
        assert n in sections[name], f"{name}: missing {n!r}"
print(f"ok: {len(sections)} sections, {len(expected)} linked modules covered")
