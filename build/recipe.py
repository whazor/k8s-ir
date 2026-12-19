"""Apply ordered API manifests, then run the declared setup and readiness checks."""
import json
import os
import subprocess
import sys

plan = json.loads(sys.argv[1])
for path in plan["manifests"]:
    subprocess.run([os.environ["KUBECTL"], "create", "--validate=false", "-f", path], check=True)
for path in plan["steps"]:
    cmd = [sys.executable, "-B"] if path.endswith(".py") else ["bash", "-eu"]
    subprocess.run(cmd + [path, *sys.argv[2:]], check=True)
