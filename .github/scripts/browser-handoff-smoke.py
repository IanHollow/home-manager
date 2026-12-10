"""Exercise the native worker queue with deliberately invalid manifests."""

import fcntl
import json
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path


def publish(root, active, revision):
    manifest = root / revision
    manifest.write_text("invalid manifest")
    token = str(uuid.uuid4())
    activation = {"manifest": manifest.as_uri(), "token": token}
    ready = root / "activation.new"
    ready.write_text(json.dumps(activation))
    link = root / "active.new"
    link.symlink_to(manifest)
    link.replace(active)
    ready.replace(root / "activation.json")
    return token


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    active = root / "active"
    handled = root / "handled.json"
    log = root / "worker.log"
    publish(root, active, "first")

    def open_worker(stderr):
        return [
            "/usr/bin/open", "-g", "-n", "-W", "--stderr", str(stderr),
            sys.argv[1], "--args", str(active), str(root),
        ]

    with (root / "lock").open("w") as worker_lock:
        fcntl.flock(worker_lock, fcntl.LOCK_EX)
        process = subprocess.Popen(open_worker(log))
        try:
            deadline = time.monotonic() + 30
            while not log.exists() or "latest switch will be checked" not in log.read_text():
                assert process.poll() is None, "Worker exited before queuing"
                assert time.monotonic() < deadline, "Worker never queued"
                time.sleep(0.1)
            assert not handled.exists()
            publish(root, active, "intermediate")
            subprocess.run(open_worker(root / "intermediate.log"), check=True, timeout=30)
            assert "latest switch will be checked" not in (root / "intermediate.log").read_text()
            assert not handled.exists()
            token = publish(root, active, "latest")
        finally:
            fcntl.flock(worker_lock, fcntl.LOCK_UN)
            process.wait(timeout=30)

    assert json.loads(handled.read_text()).lower() == token
    assert not (root / "pending.json").exists()
    assert not (root / "registration.json").exists()
    print("Worker handled the latest activation after the lock was released")
