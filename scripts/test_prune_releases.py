#!/usr/bin/env python3
"""prune-releases.sh keeps a release a node holds, symlink aliases and their targets; removes the rest."""
import fcntl, os, subprocess, tempfile, time, unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prune-releases.sh")


def mk(root, name, age):
    d = os.path.join(root, name)
    os.makedirs(d)
    t = time.time() - age
    os.utime(d, (t, t))
    return d


def prune(root, keep_n, *keep):
    r = subprocess.run(["bash", SCRIPT, root, str(keep_n), *keep], capture_output=True, text=True)
    return r.returncode, r.stdout


class PruneReleases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def names(self):
        return sorted(os.listdir(self.root))

    def test_removes_old_unlocked_beyond_newest(self):
        for i, n in enumerate(["r1", "r2", "r3", "r4"]):
            mk(self.root, n, 1000 - i * 100)
        rc, out = prune(self.root, 2)
        self.assertEqual(rc, 0)
        self.assertEqual(self.names(), ["r3", "r4"])

    def test_keeps_a_release_a_node_holds_the_lock_on(self):
        old = mk(self.root, "r1", 5000)
        mk(self.root, "r2", 100)
        lock = open(os.path.join(old, ".in-use"), "w")
        fcntl.flock(lock, fcntl.LOCK_SH)
        os.utime(old, (time.time() - 5000, time.time() - 5000))
        try:
            rc, out = prune(self.root, 1)
        finally:
            lock.close()
        self.assertEqual(self.names(), ["r1", "r2"])
        self.assertIn("kept (in use)", out)

    def test_keeps_named_dirs_and_counts_only_the_others(self):
        a = mk(self.root, "a", 5000)
        for i, n in enumerate(["b", "c", "d"]):
            mk(self.root, n, 400 - i * 100)
        prune(self.root, 1, a)
        self.assertEqual(self.names(), ["a", "d"])

    def test_keeps_a_symlink_alias_and_its_target(self):
        mk(self.root, "target", 9000)
        os.symlink("target", os.path.join(self.root, "alias"))
        for i, n in enumerate(["n1", "n2", "n3"]):
            mk(self.root, n, 300 - i * 100)
        prune(self.root, 1)
        self.assertEqual(self.names(), ["alias", "n3", "target"])

    def test_removes_a_dangling_symlink(self):
        mk(self.root, "r1", 100)
        os.symlink("gone", os.path.join(self.root, "dead"))
        prune(self.root, 5)
        self.assertEqual(self.names(), ["r1"])

    def test_release_without_lock_file_is_removed(self):
        mk(self.root, "r1", 5000)
        mk(self.root, "r2", 100)
        prune(self.root, 1)
        self.assertEqual(self.names(), ["r2"])

    def test_unreadable_lock_counts_as_held(self):
        old = mk(self.root, "r1", 5000)
        mk(self.root, "r2", 100)
        lockdir = os.path.join(old, ".in-use")
        open(lockdir, "w").close()
        os.chmod(lockdir, 0)
        os.utime(old, (time.time() - 5000, time.time() - 5000))
        if os.access(lockdir, os.R_OK):
            self.skipTest("running as a user that ignores file modes")
        prune(self.root, 1)
        self.assertEqual(self.names(), ["r1", "r2"])


if __name__ == "__main__":
    unittest.main()
