"""Make a Swift response file for probes that supply their own app entry point."""
import json
import shlex
import sys
from pathlib import Path

link_list = Path(sys.argv[1]) / "GoblinApp.product/Objects.LinkFileList"
for path in shlex.split(link_list.read_text()):
    if not path.endswith("/GoblinApp.build/GoblinApp.swift.o"):
        print(json.dumps(path, ensure_ascii=False))
