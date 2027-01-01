import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET


def wait_for(description, check):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.1)
    raise TimeoutError(description)


class Engines:
    def __init__(self, binary):
        self.binary = binary
        self.groups = set()
        self.cancelled = None

    def cancel(self, signum, _):
        self.cancelled = signum
        for pid in self.groups.copy():
            self.kill(pid)

    @staticmethod
    def kill(pid):
        try:
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            if not os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
                raise

    def start(self, env, *args):
        if self.cancelled:
            raise RuntimeError("engine run cancelled")
        process = subprocess.Popen([self.binary, *args], env=env, stdout=subprocess.DEVNULL, start_new_session=True)
        self.groups.add(process.pid)
        if self.cancelled:
            self.kill(process.pid)
        return process

    def stop(self, process, expected=None):
        try:
            if expected is None and not os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
                os.kill(process.pid, signal.SIGTERM)
                expected = 0
            fd = os.pidfd_open(process.pid)
            try:
                if not select.select([fd], [], [], 30)[0]:
                    raise subprocess.TimeoutExpired(process.args, 30)
            finally:
                os.close(fd)
        finally:
            self.groups.remove(process.pid)
            self.kill(process.pid)
            code = process.wait()
        if expected is None:
            raise RuntimeError(f"engine exited early with {code}")
        if code != expected:
            raise RuntimeError(f"engine exited with {code}, expected {expected}")


class Peer:
    def __init__(self, test, root, n):
        self.home = root / f"home{n}"
        self.data = root / f"data{n}"
        self.data.mkdir()
        self.gui = f"127.0.0.1:{18384 + n}"
        self.listen = f"tcp://127.0.0.1:{22001 + n}"
        self.env = dict(HOME=str(root), TMPDIR=str(root), PATH=os.environ["PATH"], STNOUPGRADE="1")
        self.engines = test.engines
        generator = self.engines.start(self.env, "generate", f"--home={self.home}", "--no-port-probing")
        self.engines.stop(generator, expected=0)
        path = self.home / "config.xml"
        config = ET.parse(path)
        self.key = config.findtext("gui/apikey")
        config.find("gui/address").text = self.gui
        config.find("options/listenAddress").text = self.listen
        for option in ("globalAnnounceEnabled", "localAnnounceEnabled", "natEnabled", "relaysEnabled"):
            config.find("options/" + option).text = "false"
        config.write(path)
        self.process = None
        test.addCleanup(self.stop)
        self.start()

    def start(self):
        self.process = self.engines.start(self.env, "serve", f"--home={self.home}", "--no-browser", "--no-restart")

        def ready():
            if os.waitid(os.P_PID, self.process.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
                raise RuntimeError("peer failed to start")
            try:
                return self.api("system/status")["myID"]
            except urllib.error.URLError:
                return None

        self.id = wait_for("engine startup", ready)

    def stop(self, expected=None):
        process = self.process
        if process is None:
            return
        self.process = None
        self.engines.stop(process, expected)

    def api(self, path, method="GET", value=None):
        request = urllib.request.Request(
            f"http://{self.gui}/rest/{path}", method=method,
            data=None if value is None else json.dumps(value).encode(),
            headers={"X-API-Key": self.key, "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            if method == "GET":
                return json.load(response)

    def connect(self, peer, paused):
        self.api("config/devices", "POST", dict(deviceID=peer.id, addresses=[peer.listen], paused=paused))
        folder = self.api("config/defaults/folder")
        folder.update(id="bench", path=str(self.data), devices=[dict(deviceID=peer.id)], fsWatcherEnabled=False)
        self.api("config/folders", "POST", folder)

    def connected(self, peer):
        return self.api("system/connections")["connections"].get(peer.id, {}).get("connected")

    def write(self, content, tick, scan=True):
        file = self.data / "note"
        file.write_bytes(content)
        os.utime(file, (1700000000 + tick,) * 2)
        if scan:
            self.api("db/scan?folder=bench", "POST")

    def contents(self):
        return {p.name: p.read_bytes() for p in self.data.iterdir() if p.name != ".stfolder"}

    def status(self):
        return self.api("db/status?folder=bench")


class EngineShutdown(unittest.TestCase):
    def test_cancel(self):
        children = Engines(sys.executable)
        previous = signal.signal(signal.SIGUSR1, children.cancel)
        self.addCleanup(signal.signal, signal.SIGUSR1, previous)
        process = children.start(os.environ, "-c", "import os,signal; os.fork(); signal.pause()")
        try:
            pids = Path(f"/proc/{process.pid}/task/{process.pid}/children")
            child = int(wait_for("monitor child", lambda: pids.read_text().strip()))
            fd = os.pidfd_open(child)
            self.addCleanup(os.close, fd)
        finally:
            signal.raise_signal(signal.SIGUSR1)
            with self.assertRaisesRegex(RuntimeError, "-9"):
                children.stop(process, expected=0)
        self.assertTrue(select.select([fd], [], [], 5)[0], "orphaned engine after cancellation")
        with self.assertRaisesRegex(RuntimeError, "cancelled"):
            children.start(os.environ, "-V")


class IndexRebuild(unittest.TestCase):
    edit = b"B-newer-unique-content"
    divergent = b"A-concurrent-content"
    prior = b"B-before-19"

    def sync(self):
        a, b = self.a, self.b

        def settled():
            if not a.connected(b) or not b.connected(a):
                return False
            x, y = a.status(), b.status()
            for local, remote, peer in ((x, y, b), (y, x, a)):
                if not (local["state"] == "idle" and local["needTotalItems"] == local["errors"] == 0
                        and local["localFiles"] == local["globalFiles"] > 0
                        and (local["remoteSequence"] or {}).get(peer.id) == remote["sequence"]):
                    return False
            return a.contents() == b.contents()

        wait_for("both indexes and files to converge", settled)

    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.a, self.b = a, b = [Peer(self, Path(workspace.name), n) for n in range(2)]
        self.identity = b.id
        a.write(b"initial-A", 0, scan=False)
        b.connect(a, paused=True)
        a.connect(b, paused=False)
        b.api("system/resume?device=" + a.id, "POST")
        self.sync()
        self.assertEqual(b.contents(), {"note": b"initial-A"})
        sequence = b.status()["sequence"]
        for i in range(20):
            b.write(f"B-before-{i}".encode(), 10 + i)
            updated = b.status()["sequence"]
            self.assertGreater(updated, sequence)
            sequence = updated
        self.sync()
        self.assertEqual(a.contents(), {"note": self.prior})
        a.api("system/pause?device=" + b.id, "POST")
        wait_for("disconnect", lambda: not a.connected(b) and not b.connected(a))

    def verify(self, other):
        a, b = self.a, self.b
        self.assertEqual(b.id, self.identity)
        wait_for("isolated scan", lambda: b.status()["localBytes"] == len(self.edit))
        self.assertFalse(a.connected(b))
        self.assertEqual(a.contents(), {"note": other})
        self.assertEqual(b.contents(), {"note": self.edit})
        a.api("system/resume?device=" + b.id, "POST")
        self.sync()
        for name, peer in (("A", a), ("B", b)):
            with self.subTest(peer=name):
                files = peer.contents()
                print(self._testMethodName, name, files, flush=True)
                self.assertEqual(files.pop("note"), self.edit)
                self.assertEqual(list(files.values()), [other])
                self.assertRegex(next(iter(files)), r"^note\.sync-conflict-.+")

    def offline_edits(self):
        self.b.api("config/folders/bench", "PATCH", {"paused": True})
        self.assertTrue(self.b.api("config/folders/bench")["paused"])
        self.a.write(self.divergent, 60)
        self.b.write(self.edit, 80, scan=False)

    def test_paused_reset(self):
        self.offline_edits()
        self.b.api("system/reset?folder=bench", "POST")
        self.b.stop(expected=3)
        self.b.start()
        self.assertTrue(self.b.api("config/folders/bench")["paused"])
        self.b.api("config/folders/bench", "PATCH", {"paused": False})
        self.verify(self.divergent)

    def test_remove_edit_readd(self):
        config = self.b.api("config")
        folder, = config["folders"]
        config["folders"] = []
        self.b.api("config", "PUT", config)
        self.assertFalse(self.b.api("config/folders"))
        self.b.write(self.edit, 80, scan=False)
        config["folders"] = [folder]
        self.b.api("config", "PUT", config)
        self.verify(self.prior)

    def test_missing_index(self):
        self.b.stop()
        (self.b.home / "index-v2").rename(self.b.home / "old-index")
        self.a.write(self.divergent, 60)
        self.b.write(self.edit, 80, scan=False)
        self.b.start()
        self.verify(self.divergent)

    def test_intact(self):
        self.offline_edits()
        self.b.api("config/folders/bench", "PATCH", {"paused": False})
        self.verify(self.divergent)


if __name__ == "__main__":
    if socket.if_nameindex() != [(1, "lo")]:
        sys.exit("Run in the desktop test's isolated loopback namespace")
    engines = Engines(Path(sys.argv.pop(1)).resolve(strict=True))
    IndexRebuild.engines = engines
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, engines.cancel)
    urllib.request.install_opener(urllib.request.build_opener(urllib.request.ProxyHandler({})))
    program = unittest.main(exit=False)
    sys.exit(128 + engines.cancelled if engines.cancelled else not program.result.wasSuccessful())
