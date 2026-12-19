import os
from pathlib import Path
import subprocess

docs = Path("/data/cnpg.yaml").read_text().split("\n---\n")
selected = [doc for doc in docs if "\nkind: CustomResourceDefinition\n" in doc or "\nkind: Namespace\n" in doc]
subprocess.run([os.environ["KUBECTL"], "create", "--validate=false", "-f", "-"], text=True,
               input="\n---\n".join(selected), check=True)
