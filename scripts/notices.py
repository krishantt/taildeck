"""Collect notices for dependencies actually linked into the release."""
import pathlib, subprocess
from pathlib import Path
import sys
def go(*args):
    return subprocess.check_output(["go",*args],text=True).strip()
cache=Path(go("env","GOMODCACHE"))
seen=set()
with open(sys.argv[1],"w") as out:
    def include(module, root):
        out.write("\n==== "+module+" ====\n")
        for file in sorted(root.iterdir()):
            if file.is_file() and file.name.upper().startswith(("LICENSE","NOTICE","COPYING","PATENTS")) and file.suffix != ".go":
                out.write(file.read_text(errors="replace")+"\n")
    include("Go",Path(go("env","GOROOT")))
    for binary in sys.argv[2:]:
        for row in go("version","-m",binary).splitlines():
            fields=row.split()
            if len(fields)<3 or fields[0]!="dep": continue
            module=fields[1]+"@"+fields[2]
            if module in seen:continue
            seen.add(module)
            root=cache/"".join("!"+c.lower() if c.isupper() else c for c in module)
            include(module,root)
