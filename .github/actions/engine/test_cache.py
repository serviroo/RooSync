import os
import tempfile
import unittest
from pathlib import Path

import cache


class EngineCacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(tmp.name)

    def test_inputs(self):
        root = Path("Core")
        root.mkdir()
        source = root / "bridge.go"
        source.write_bytes(b"source")
        before = cache.fingerprint([root], [b"tool"])
        self.assertEqual(cache.fingerprint([root], [b"tool"]), before)
        self.assertNotEqual(cache.fingerprint([root], [b"new tool"]), before)
        source.write_bytes(b"change")
        self.assertNotEqual(cache.fingerprint([root], [b"tool"]), before)
        source.write_bytes(b"source")
        source.rename(root / "new.go")
        self.assertNotEqual(cache.fingerprint([root], [b"tool"]), before)

    def test_framework(self):
        cache.CACHE.parent.mkdir()
        cache.FRAMEWORK.mkdir(parents=True)
        (cache.FRAMEWORK / "Info.plist").write_bytes(b"info")
        with self.assertRaises(ValueError):
            cache.save("key")
        for target in ("ios-arm64", "ios-arm64_x86_64-simulator"):
            directory = cache.FRAMEWORK / target / "RooSyncCore.framework"
            directory.mkdir(parents=True)
            for name in ("RooSyncCore", "Info.plist", "PrivacyInfo.xcprivacy"):
                (directory / name).write_bytes(b"built")
        cache.save("key")
        self.assertTrue(cache.matches("key"))
        self.assertFalse(cache.matches("other key"))
        plist = cache.CACHE / cache.FRAMEWORK.name / "Info.plist"
        plist.write_bytes(b"corrupt")
        self.assertFalse(cache.matches("key"))
        plist.unlink()
        self.assertFalse(cache.matches("key"))
        plist.symlink_to(cache.FRAMEWORK.absolute() / "Info.plist")
        self.assertFalse(cache.matches("key"))


if __name__ == "__main__":
    unittest.main()
