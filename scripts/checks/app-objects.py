"""Make a Swift response file (modules and objects) for probes that supply their own app entry point."""
import json
import shlex
import sys
from pathlib import Path

products = Path(sys.argv[1]).resolve()
modules = [products / "Modules"]
link_list = products / "GoblinApp.product/Objects.LinkFileList"
if products.parent.name == "Products":
    # Swift Build (the default from Swift 6.4) keeps the app's module and link list with its intermediates.
    app = products.parents[1] / "Intermediates.noindex/Goblin.build" / products.name / "GoblinApp-p.build/Objects-normal/arm64"
    modules = [app, products]
    link_list = app / "GoblinApp.LinkFileList"
for path in modules:
    print("-I", json.dumps(str(path), ensure_ascii=False))
for path in shlex.split(link_list.read_text()):
    if not path.endswith(("/GoblinApp.build/GoblinApp.swift.o", "/arm64/GoblinApp.o")):
        print(json.dumps(path, ensure_ascii=False))
