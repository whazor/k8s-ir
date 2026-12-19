"""Bazel singleplex JSON worker for containerized volume recipes."""
import json
import os
from pathlib import Path
import sys
import tempfile
import traceback

# Preload the runner before forking. User/mount namespaces, environment
# changes and open handles must never carry over to the next request.
import cluster
import volume


def run(arguments):
    if len(arguments) != 1:
        raise ValueError("expected one volume recipe")
    sys.argv[1:] = arguments
    os.environ["K8S_IR_WORKER"] = "1"
    volume.main()


def execute(arguments, number):
    # The parent owns the protocol streams. Use a file so a verbose Pod
    # cannot block the child on a full pipe while the parent waits.
    with tempfile.TemporaryFile() as log:
        pid = os.fork()
        if pid == 0:
            try:
                with open(os.devnull, "rb") as empty:
                    os.dup2(empty.fileno(), 0)
                os.dup2(log.fileno(), 1)
                os.dup2(log.fileno(), 2)
                run(arguments)
                code = 0
            except BaseException:
                traceback.print_exc()
                code = 1
            finally:
                sys.stdout.flush()
                sys.stderr.flush()
                os._exit(code)
        _, status = os.waitpid(pid, 0)
        log.seek(0)
        output = log.read().decode(errors="replace")
    return {
        "exitCode": 0 if status == 0 else 1,
        "output": f"K8sFixture worker={os.getpid()} request={number}\n{output}",
    }


if __name__ == "__main__":
    if sys.argv[1:] == ["--persistent_worker"]:
        for number, line in enumerate(sys.stdin, start=1):
            request = json.loads(line)
            response = execute(request["arguments"], number)
            response["requestId"] = request.get("requestId", 0)
            print(json.dumps(response), flush=True)
    else:
        # Standalone execution uses the same multiline parameter file.
        run(Path(sys.argv[1].removeprefix("@")).read_text().splitlines())
