"""Collect license notices for every Go package actually linked into the given binaries.

usage: notices.py OUT BINARY...

For each binary, `go version -m` gives the main package, build settings and module
versions; `go list -deps` with the same settings gives the linked packages. Every
LICENSE/NOTICE/COPYING/PATENTS file from each package directory up to its module
root (GOROOT for the standard library, which covers its vendored golang.org/x code)
is included, so nested licenses of forked or vendored code are kept.
"""
import json, os, subprocess, sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
NAMES = ("LICENSE", "LICENCE", "NOTICE", "COPYING", "PATENTS")


def go(*args, cwd=None, env=None):
    return subprocess.check_output(["go", *args], text=True, cwd=cwd, env=env)


def info(binary):
    """Parse `go version -m` into (go version, main package, main module, deps, settings)."""
    lines = go("version", "-m", binary).splitlines()
    toolchain = lines[0].split()[-1]
    path = main = None
    deps, settings = {}, {}
    for row in lines[1:]:
        f = row.split("\t")[1:]
        if f[0] == "path": path = f[1]
        elif f[0] == "mod": main = (f[1], f[2])
        elif f[0] == "dep": last = f[1]; deps[last] = f[2]
        elif f[0] == "=>": deps[last] = f[1] + "@" + f[2]  # replaced module
        elif f[0] == "build" and "=" in f[1]: k, v = f[1].split("=", 1); settings[k] = v
    return toolchain, path, main, deps, settings


def main_module(path, version):
    """Directory and pinned version of a binary's main module."""
    if go("list", "-m", cwd=REPO).strip() == path:
        return REPO, None
    if version != "(devel)":
        return Path(go("env", "GOMODCACHE").strip()) / escape(f"{path}@{version}"), version
    # Tailscale is built inside its module cache dir, so its version reads (devel); use the pin.
    pinned = json.loads((REPO / "build/tailscale-module.json").read_text())
    if pinned["Path"] != path:
        sys.exit(f"notices: cannot locate main module {path}")
    return Path(pinned["Dir"]), pinned["Version"]


def escape(module):
    return "".join("!" + c.lower() if c.isupper() else c for c in module)


def packages(binary):
    toolchain, path, (mod, version), deps, settings = info(binary)
    if toolchain != go("env", "GOVERSION").strip():
        sys.exit(f"notices: {binary} built with {toolchain}, have {go('env', 'GOVERSION').strip()}")
    root, version = main_module(mod, version)
    env = dict(os.environ)
    for k in ("GOOS", "GOARCH", "CGO_ENABLED", "GOARM64", "GOAMD64", "GOEXPERIMENT"):
        if k in settings: env[k] = settings[k]
    tags = ["-tags=" + settings["-tags"]] if settings.get("-tags") else []
    raw, pkgs, i = go("list", "-deps", *tags, "-json=ImportPath,Dir,Standard,Module", path, cwd=root, env=env), [], 0
    while raw[i:].strip():
        p, i = json.JSONDecoder().raw_decode(raw, len(raw) - len(raw[i:].lstrip()))
        pkgs.append(p)
    linked = {}
    for p in pkgs:
        m = p.get("Module")
        if not m or m["Path"] == mod: continue
        r = m.get("Replace")
        linked[m["Path"]] = r["Path"] + "@" + r["Version"] if r else m["Version"]
    if linked != deps:  # go list must agree with what the linker recorded
        sys.exit(f"notices: {binary}: go list modules differ from binary:\n{sorted(set(linked.items()) ^ set(deps.items()))}")
    goroot = Path(go("env", "GOROOT").strip())
    for p in pkgs:
        m = p.get("Module")
        if p.get("Standard"):
            yield f"Go standard library {toolchain}", goroot, Path(p["Dir"])
        elif m["Path"] == mod:
            if root != REPO: yield f"{mod}@{version}", root, Path(p["Dir"])
        else:
            yield f"{m['Path']}@{linked[m['Path']]}", Path(m["Dir"]), Path(p["Dir"])


def notices(directory):
    return [f for f in sorted(directory.iterdir()) if f.is_file() and f.suffix != ".go" and f.name.upper().startswith(NAMES)]


def collect(binaries):
    sections = {}
    for binary in binaries:
        for name, root, d in packages(binary):
            files = sections.setdefault(name, {})
            files.setdefault("", root)
            while True:
                for f in notices(d): files[str(f.relative_to(root))] = f
                if d == root or root not in d.parents: break
                d = d.parent
    for name, files in sections.items():
        root = files.pop("")
        if name.startswith("Go standard library") and "LICENSE" not in files:
            for f in notices(root.parent):  # Homebrew keeps Go's LICENSE beside libexec/
                files[f.name] = f
        if not any(Path(k).name.upper().startswith(("LICENSE", "LICENCE", "COPYING")) for k in files):
            sys.exit(f"notices: no license found for {name}")
    return sections


def main(out, *binaries):
    sections = collect(binaries)
    with open(out, "w") as w:
        w.write("Third-party notices for Go code linked into TailDeck binaries.\n")
        for name in sorted(sections):
            w.write(f"\n==== {name} ====\n")
            for rel, f in sorted(sections[name].items()):
                w.write(f"\n---- {rel} ----\n{f.read_text(errors='replace').rstrip()}\n")


if __name__ == "__main__":
    if len(sys.argv) < 3: sys.exit(__doc__)
    main(*sys.argv[1:])
