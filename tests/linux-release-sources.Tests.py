#!/usr/bin/env python3
"""Offline sync.sh checks with temporary archives and simulated system tools."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "sync.sh"
DRIVER = r'''
import fcntl, json, os, pathlib, shutil, subprocess, sys, time
root = pathlib.Path(os.environ["CKB_TEST_FIXTURE"])
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with (root / "actions.jsonl").open("a") as log:
    log.write(json.dumps([name, *args]) + "\n")
if name in ("curl", "gh") and ((root / "fail-api").exists() and (name == "curl" or args[0] == "api")):
    sys.exit(7)
if name == "curl":
    if any("local_node_info" in arg for arg in args):
        response = root / "rpc-response.json"
        if response.exists():
            print(response.read_text())
        else:
            actions = [json.loads(line) for line in (root / "actions.jsonl").read_text().splitlines()]
            sync = next(action for action in reversed(actions) if action[:2] == ["bash", "sync.sh"])
            version = "0.212.0-rc10" if sync[4] == "ckb-private" else "0.212.0"
            print(json.dumps({"result": {"version": version}}))
    else:
        assert args == ["-fsS", "https://api.github.com/repos/nervosnetwork/ckb/releases?per_page=100"], args
        print((root / "ckb.json").read_text())
elif name == "gh" and args[0] == "api":
    assert args == ["api", "--hostname", "github.com", "repos/nervosnetwork/ckb-private/releases?per_page=100"], args
    print((root / "ckb-private.json").read_text())
elif name in ("wget", "gh"):
    if (root / "fail-download").exists(): sys.exit(8)
    if name == "wget":
        target = pathlib.Path(args[args.index("-O") + 1])
        asset = args[-1].rsplit("/", 1)[1]
        repo = "ckb"
    else:
        assert args[:2] == ["release", "download"], args
        assert args[args.index("--repo") + 1] == "github.com/nervosnetwork/ckb-private", args
        asset = args[args.index("--pattern") + 1]
        target = pathlib.Path(args[args.index("--dir") + 1]) / asset
        repo = "ckb-private"
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(root / "assets" / repo / asset, target)
elif name == "sudo":
    if args[0] == "lsof":
        if (root / "restart-waiting").exists():
            sys.exit(1)
        print("4142" if any("8114" in arg for arg in args) else "4243")
    elif args[0] not in ("kill", "chown"):
        sys.exit(subprocess.call(args))
elif name == "sed":
    if args[:2] == ["-i", "2s/.*/0/"]:
        target = pathlib.Path(args[2])
        lines = target.read_text().splitlines()
        lines[1] = "0"
        target.write_text("\n".join(lines) + "\n")
    elif args[0] != "-i":
        sys.exit(subprocess.call([os.environ["CKB_TEST_SED"], *args]))
elif name == "free":
    print("Mem: 8Gi 1Gi 7Gi")
elif name == "lscpu":
    print("Model name: offline fixture CPU")
elif name == "lsb_release":
    print("Description: offline fixture Linux")
elif name == "sleep":
    if args == ["180"]:
        (root / "restart-waiting").touch()
        deadline = time.monotonic() + 8
        while not (root / "restart-release").exists():
            if time.monotonic() >= deadline:
                (root / "restart-wait-timeout").touch()
                sys.exit(1)
            time.sleep(0.02)
elif name == "setsid":
    lock_fds = []
    for fd in (8, 9):
        try:
            os.fstat(fd)
        except OSError:
            pass
        else:
            lock_fds.append(fd)
    with (root / "actions.jsonl").open("a") as log:
        log.write(json.dumps(["setsid_lock_fds", *lock_fds]) + "\n")
elif name == "flock":
    try:
        fcntl.flock(int(args[-1]), fcntl.LOCK_EX | (fcntl.LOCK_NB if "-n" in args else 0))
    except BlockingIOError:
        sys.exit(1)
elif name == "bash":
    try:
        os.fstat(9)
        inherited_fd = "open"
    except OSError:
        inherited_fd = "closed"
    with (root / "actions.jsonl").open("a") as log:
        log.write(json.dumps(["bash_fd9", inherited_fd]) + "\n")
    sys.exit(subprocess.call(["/bin/bash", *args]))
else:
    raise AssertionError((name, args))
'''


class LinuxReleaseSources(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ckb release source tests ")
        self.root = Path(self.temp.name)
        self.bin = self.root / "tools"
        self.bin.mkdir()
        self.env = dict(os.environ, CKB_TEST_FIXTURE=str(self.root), CKB_TEST_SED=shutil.which("sed"))
        self.env["PATH"] = str(self.bin)
        driver = self.bin / "driver.py"
        driver.write_text(f"#!{sys.executable}\n" + DRIVER)
        driver.chmod(0o755)
        for name in ("bash", "curl", "flock", "gh", "wget", "sudo", "sed", "free", "lscpu", "lsb_release", "sleep", "setsid"):
            (self.bin / name).symlink_to(driver)
        for name in ("dirname", "jq", "tar", "mkdir", "mktemp", "rmdir", "mv", "cp", "rm", "date", "grep", "cut", "tail", "sort", "xargs"):
            executable = shutil.which(name)
            if not executable:
                self.skipTest(f"Required test utility missing: {name}")
            (self.bin / name).symlink_to(executable)
        shutil.copyfile(SOURCE, self.root / "sync.sh")
        self.old_dir = self.root / "mainnet_ckb_old_x86_64-unknown-linux-gnu"
        self.old_dir.mkdir()
        (self.old_dir / "chain-data").write_text("existing round")
        (self.root / "env.txt").write_text("1\n0\n")
        self.releases = {}
        public_draft = self.release("ckb", "v0.999.0", "2026-12-31T10:00:00Z")
        public_draft["draft"] = True
        public_pre = self.release("ckb", "v0.213.0-rc1", "2026-12-30T10:00:00Z")
        public_pre["prerelease"] = True
        self.releases["ckb"] = [
            self.release("ckb", "v0.211.1", "2026-12-29T10:00:00Z"),
            self.release("ckb", "v0.212.0", "2026-12-28T10:00:00Z"),
            self.release("ckb", "v0.210.0", "2026-09-17T10:00:00Z"),
            public_pre,
            # Unflagged prerelease tag must still be excluded for public stable sync.
            self.release("ckb", "v0.213.0-rc2", "2026-12-30T11:00:00Z"),
            {"tag_name": "nightly-20261231", "published_at": "2026-12-31T12:00:00Z", "assets": []},
            public_draft,
            {"tag_name": "v0.214.0", "published_at": None, "assets": []},
            {"tag_name": "v0.215.0", "published_at": "", "assets": []},
        ]
        self.write_releases("ckb")

        private_draft = self.release("ckb-private", "v0.999.0", "2026-12-31T10:00:00Z")
        private_draft["draft"] = True
        self.releases["ckb-private"] = [
            self.release("ckb-private", "v0.211.0", "2026-12-20T10:00:00Z"),
            self.release("ckb-private", "v0.212.0-beta.1", "2026-12-20T12:00:00Z"),
            self.release("ckb-private", "v0.212.0-rc2", "2026-12-21T10:00:00Z"),
            self.release("ckb-private", "v0.212.0-rc9", "2026-12-22T10:00:00Z"),
            self.release("ckb-private", "v0.212.0-rc10", "2026-12-23T10:00:00Z"),
            private_draft,
            {"tag_name": "v0.213.0-rc1", "published_at": None, "assets": []},
            {"tag_name": "v0.213.0-rc2", "published_at": "", "assets": []},
        ]
        self.write_releases("ckb-private")

    def tearDown(self):
        self.temp.cleanup()

    def release(self, repo, version, published):
        asset = f"ckb_{version}_x86_64-unknown-linux-gnu.tar.gz"
        asset_dir = self.root / "assets" / repo
        asset_dir.mkdir(parents=True, exist_ok=True)
        content_dir = self.root / "archive contents" / repo / version
        content_dir.mkdir(parents=True, exist_ok=True)
        ckb = content_dir / "ckb"
        ckb.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = "--version" ]; then\n'
            f"  printf '%s\\n' 'ckb {version.lstrip('v')} (fixture {repo})'\n"
            'elif [ "$1" = "init" ]; then\n'
            "  printf '%s\\n' 'spec = \"specs/mainnet.toml\"' 'listen_address = \"127.0.0.1:8114\"' 'modules = [\"Chain\"]' > ckb.toml\n"
            "fi\n"
        )
        ckb.chmod(0o755)
        with tarfile.open(asset_dir / asset, "w:gz") as archive:
            archive.add(content_dir, arcname=f"ckb_{version}_x86_64-unknown-linux-gnu")
        return {"tag_name": version, "published_at": published, "draft": False, "prerelease": False, "assets": [{"name": asset}]}

    def write_releases(self, repo):
        (self.root / f"{repo}.json").write_text(json.dumps(self.releases[repo]))

    def run_sync(self, *args):
        return subprocess.run(
            ["/bin/bash", "sync.sh", *args], cwd=self.root, env=self.env,
            capture_output=True, text=True, timeout=15,
        )

    def actions(self):
        log = self.root / "actions.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def assert_no_stop(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(any(action[0] == "sudo" for action in self.actions()), self.actions())
        self.assertEqual((self.old_dir / "chain-data").read_text(), "existing round")
        self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")

    def test_default_is_latest_public_stable_and_ignores_prereleases_and_backports(self):
        (self.bin / "gh").unlink()
        (self.root / "release_repo.txt").write_text("ckb-private\n")
        self.env["CKB_SYNC_RELEASE_REPO"] = "ckb-private"
        result = self.run_sync("main", "0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.212.0", result.stdout)
        self.assertTrue(any(action[0] == "wget" for action in self.actions()))
        report = next(self.root.glob("without_restart_result_*.log")).read_text()
        self.assertIn("release_repo: nervosnetwork/ckb", report)
        self.assertIn("(fixture ckb)\n", report)
        self.assertIn("https://github.com/nervosnetwork/ckb/blob/v0.212.0/util/constant/src/latest_assume_valid_target.rs", report)
        self.assertTrue((self.root / "mainnet_ckb_v0.212.0_x86_64-unknown-linux-gnu").is_dir())
        self.assertFalse((self.root / "ckb_v0.212.0_x86_64-unknown-linux-gnu").exists())
        self.assertTrue(any(action[:2] == ["setsid", "-f"] for action in self.actions()))

    def test_private_latest_semver_picks_rc10_over_rc9_and_ga_over_rc(self):
        result = self.run_sync("test", "1", "ckb-private", "--stop-both")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.212.0-rc10", result.stdout)
        self.assertFalse(any(action[0] in ("wget", "curl") for action in self.actions()))
        self.assertIn(["sudo", "kill", "4142"], self.actions())
        self.assertIn(["sudo", "kill", "4243"], self.actions())
        actions = self.actions()
        for pid in ("4142", "4243"):
            term = actions.index(["sudo", "kill", pid])
            wait = actions.index(["sleep", "10"], term)
            force = actions.index(["sudo", "kill", "-9", pid], wait)
            first_cleanup = next(i for i, action in enumerate(actions) if action[:2] == ["sudo", "rm"])
            self.assertLess(term, wait)
            self.assertLess(wait, force)
            self.assertLess(force, first_cleanup)
        self.assertTrue(self.old_dir.exists(), "Testnet initialization must preserve mainnet data")
        report = next(self.root.glob("result_*.log")).read_text()
        self.assertIn("release_repo: nervosnetwork/ckb-private", report)
        self.assertIn("(fixture ckb-private)\n", report)
        self.assertIn("https://github.com/nervosnetwork/ckb-private/blob/v0.212.0-rc10/util/constant/src/latest_assume_valid_target.rs", report)
        self.assertTrue((self.root / "testnet_ckb_v0.212.0-rc10_x86_64-unknown-linux-gnu").is_dir())
        self.assertFalse((self.root / "ckb_v0.212.0-rc10_x86_64-unknown-linux-gnu").exists())

        # Stable GA must beat RC of the same major.minor.patch even with an earlier timestamp.
        self.releases["ckb-private"].append(self.release("ckb-private", "v0.212.0", "2026-12-22T00:00:00Z"))
        self.write_releases("ckb-private")
        result = self.run_sync("test", "1", "ckb-private")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.212.0\n", result.stdout)

    def test_missing_release_or_asset_never_stops_either_network(self):
        for missing in ("release", "asset"):
            with self.subTest(missing=missing):
                self.releases["ckb-private"] = [] if missing == "release" else [
                    {"tag_name": "v0.212.0-rc10", "published_at": "2026-12-23T10:00:00Z", "draft": False, "prerelease": False, "assets": []}
                ]
                self.write_releases("ckb-private")
                self.assert_no_stop(self.run_sync("main", "0", "ckb-private", "--stop-both"))

    def test_private_auth_download_and_archive_failures_preserve_existing_round(self):
        for failure in ("missing-gh", "fail-api", "fail-download", "invalid-archive", "unrelated-archive"):
            with self.subTest(failure=failure):
                gh_path = self.bin / "gh"
                marker = self.root / failure
                if failure == "missing-gh":
                    gh_path.unlink()
                elif failure in ("invalid-archive", "unrelated-archive"):
                    cache = self.root / ".release-cache/ckb-private"
                    cache.mkdir(parents=True, exist_ok=True)
                    path = cache / "ckb_v0.212.0-rc10_x86_64-unknown-linux-gnu.tar.gz"
                    if failure == "invalid-archive":
                        path.write_text("broken archive")
                    else:
                        with tarfile.open(path, "w:gz") as archive:
                            archive.add(self.root / "env.txt", arcname="unrelated/file")
                else:
                    marker.touch()
                self.assert_no_stop(self.run_sync("main", "0", "ckb-private"))
                if failure == "missing-gh":
                    gh_path.symlink_to(self.bin / "driver.py")
                elif marker.exists():
                    marker.unlink()

    def test_same_tag_caches_are_separate_between_repositories(self):
        version = "v0.212.0"
        asset = f"ckb_{version}_x86_64-unknown-linux-gnu.tar.gz"
        public_asset = self.root / "assets/ckb" / asset
        self.releases["ckb-private"].append(self.release("ckb-private", version, "2026-12-28T10:00:00Z"))
        self.write_releases("ckb-private")
        public_cache = self.root / ".release-cache/ckb"
        public_cache.mkdir(parents=True)
        shutil.copyfile(public_asset, public_cache / asset)
        shutil.copyfile(public_asset, self.root / asset)
        result = self.run_sync("main", "0", "ckb-private")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any(action[:3] == ["gh", "release", "download"] for action in self.actions()))
        report = next(self.root.glob("without_restart_result_*.log")).read_text()
        self.assertIn("(fixture ckb-private)\n", report)
        self.assertTrue((public_cache / asset).exists())
        self.assertTrue((self.root / ".release-cache/ckb-private" / asset).exists())

    def test_invalid_source_or_internal_switch_is_rejected_before_requests(self):
        for args in (("main", "0", "other"), ("main", "0", "ckb", "invalid")):
            self.assert_no_stop(self.run_sync(*args))
        self.assertEqual(self.actions(), [])

    def test_scheduled_run_always_requests_public_and_keeps_state_when_preflight_fails(self):
        shutil.copyfile(SOURCE.parent / "run.sh", self.root / "run.sh")
        (self.root / "sync.sh").write_text("#!/bin/bash\nexit 7\n")
        (self.root / "release_repo.txt").write_text("ckb-private\n")
        self.env["CKB_SYNC_RELEASE_REPO"] = "ckb-private"
        for mode, net, restart in (("1", "main", "0"), ("2", "test", "0"), ("3", "main", "1"), ("4", "test", "1")):
            with self.subTest(mode=mode):
                log = self.root / "actions.jsonl"
                if log.exists():
                    log.unlink()
                state = f"{mode}\n1\n"
                (self.root / "env.txt").write_text(state)
                result = subprocess.run(
                    ["/bin/bash", "run.sh"], cwd=self.root, env=self.env,
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
                self.assertIn(["bash", "sync.sh", net, restart, "ckb", "--stop-both"], self.actions())
                self.assertFalse(any(action[0] == "sudo" for action in self.actions()))
                self.assertEqual((self.root / "env.txt").read_text(), state)
                self.assertEqual((self.old_dir / "chain-data").read_text(), "existing round")

    def prepare_run_fixture(self, exit_code=0):
        shutil.copyfile(SOURCE.parent / "run.sh", self.root / "run.sh")
        (self.root / "sync.sh").write_text(
            "#!/bin/bash\n"
            "if [[ -n \"${CKB_SYNC_EXPECTED_VERSION_FILE:-}\" ]]; then\n"
            "  if [[ \"${3:-ckb}\" == \"ckb-private\" ]]; then\n"
            "    printf '%s\\n' '0.212.0-rc10' >\"$CKB_SYNC_EXPECTED_VERSION_FILE\"\n"
            "  else\n"
            "    printf '%s\\n' '0.212.0' >\"$CKB_SYNC_EXPECTED_VERSION_FILE\"\n"
            "  fi\n"
            "fi\n"
            f"exit {exit_code}\n"
        )

    def run_wrapper(self, *args, from_other_directory=False):
        other = self.root / "different working directory"
        if from_other_directory:
            other.mkdir(exist_ok=True)
        return subprocess.run(
            ["/bin/bash", str(self.root / "run.sh"), *args],
            cwd=other if from_other_directory else self.root, env=self.env,
            capture_output=True, text=True, timeout=15,
        )

    def clear_actions(self):
        log = self.root / "actions.jsonl"
        if log.exists():
            log.unlink()

    @contextmanager
    def scheduled_restart_waiting(self):
        self.prepare_run_fixture()
        (self.root / "env.txt").write_text("3\n0\n")
        pending = subprocess.Popen(
            ["/bin/bash", "run.sh"], cwd=self.root, env=self.env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            waiting = self.root / "restart-waiting"
            deadline = time.monotonic() + 5
            while not waiting.exists() and pending.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(waiting.exists(), "Scheduled restart never entered the countdown")
            yield pending
        finally:
            (self.root / "restart-release").touch()
            try:
                stdout, stderr = pending.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                pending.kill()
                pending.communicate()
                raise
        self.assertEqual(pending.returncode, 0, stdout + stderr)
        self.assertFalse((self.root / "restart-wait-timeout").exists())

    def test_scheduled_restart_resumes_once_and_closes_child_lock_fds(self):
        with self.scheduled_restart_waiting():
            duplicate = self.run_wrapper()
            self.assertEqual(duplicate.returncode, 0, duplicate.stdout + duplicate.stderr)
            self.assertEqual(self.actions().count(["sleep", "180"]), 1)
            self.assertFalse(any(action[0] == "setsid" for action in self.actions()))

            shutil.copyfile(SOURCE.parent / "get_diff.sh", self.root / "get_diff.sh")
            collector = subprocess.run(
                ["/bin/bash", "get_diff.sh"], cwd=self.root, env=self.env,
                capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(collector.returncode, 0, collector.stdout + collector.stderr)
            self.assertIn("A periodic restart is pending; skip this collection", collector.stdout)
            self.assertFalse(any(action[0] == "curl" for action in self.actions()))

        self.assertEqual(self.actions().count(["setsid", "-f", "./ckb", "run"]), 1)
        self.assertEqual([action for action in self.actions() if action[0] == "setsid_lock_fds"], [["setsid_lock_fds"]])
        self.assertEqual((self.root / "env.txt").read_text(), "3\n0\n")

    def test_scheduled_restart_skips_when_round_state_is_deleted(self):
        state_path = self.root / "env.txt"
        with self.scheduled_restart_waiting():
            state_path.unlink()
            scheduled = self.run_wrapper()
            self.assertEqual(scheduled.returncode, 0, scheduled.stdout + scheduled.stderr)
            self.assertIn("A periodic restart is already pending", scheduled.stdout)
            self.assertFalse(state_path.exists())
            self.assertFalse(any(action[:2] == ["bash", "sync.sh"] for action in self.actions()))

        self.assertFalse(any(action[0] == "setsid" for action in self.actions()))
        self.assertFalse(state_path.exists())

    def test_scheduled_restart_skips_when_node_directory_is_replaced_at_same_path(self):
        with self.scheduled_restart_waiting():
            self.old_dir.rename(self.root / "previous round")
            self.old_dir.mkdir()

        self.assertFalse(any(action[0] == "setsid" for action in self.actions()))
        self.assertEqual((self.root / "env.txt").read_text(), "3\n0\n")

    def test_manual_private_round_can_start_during_scheduled_restart_countdown(self):
        with self.scheduled_restart_waiting() as pending:
            (self.root / "env.txt").unlink()
            result = self.run_wrapper("ckb-private")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIsNone(pending.poll(), "Manual sync finished only after the countdown ended")
            self.assertIn(["bash", "sync.sh", "main", "0", "ckb-private", "--stop-both"], self.actions())
            self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")

        self.assertFalse(any(action[0] == "setsid" for action in self.actions()))

    def test_manual_source_forces_new_mainnet_round_and_updates_state(self):
        self.prepare_run_fixture()
        for source in ("ckb", "ckb-private"):
            for existing_mode in ("1", "2", "3"):
                with self.subTest(source=source, existing_mode=existing_mode):
                    self.clear_actions()
                    (self.root / "env.txt").write_text(f"{existing_mode}\n0\n")
                    result = self.run_wrapper(source, from_other_directory=True)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn(["bash", "sync.sh", "main", "0", source, "--stop-both"], self.actions())
                    self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")
                    self.assertFalse((self.root / "different working directory/env.txt").exists())

    def test_manual_success_creates_missing_state_after_sync(self):
        self.prepare_run_fixture()
        (self.root / "env.txt").unlink()
        result = self.run_wrapper("ckb-private")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(["bash", "sync.sh", "main", "0", "ckb-private", "--stop-both"], self.actions())
        self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")

    def test_manual_failure_preserves_existing_or_missing_state(self):
        self.prepare_run_fixture(exit_code=7)
        for missing in (False, True):
            with self.subTest(missing=missing):
                self.clear_actions()
                state_path = self.root / "env.txt"
                if missing:
                    state_path.unlink()
                else:
                    state_path.write_text("2\n0\n")
                result = self.run_wrapper("ckb-private")
                self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
                self.assertIn(["bash", "sync.sh", "main", "0", "ckb-private", "--stop-both"], self.actions())
                self.assertFalse(any(action[0] == "sudo" for action in self.actions()))
                if missing:
                    self.assertFalse(state_path.exists())
                else:
                    self.assertEqual(state_path.read_text(), "2\n0\n")
                self.assertEqual((self.old_dir / "chain-data").read_text(), "existing round")

    def test_failed_rpc_readiness_preserves_state_and_releases_lock(self):
        self.prepare_run_fixture()
        for response in ({"result": {}}, {"result": {"version": "0.210.0"}}):
            for missing in (False, True):
                with self.subTest(response=response, missing=missing):
                    self.clear_actions()
                    state_path = self.root / "env.txt"
                    if missing:
                        state_path.unlink()
                    else:
                        state_path.write_text("2\n0\n")
                    (self.root / "rpc-response.json").write_text(json.dumps(response))
                    result = self.run_wrapper("ckb-private")
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("env.txt was not updated", result.stderr)
                    self.assertIn(["bash", "sync.sh", "main", "0", "ckb-private", "--stop-both"], self.actions())
                    if missing:
                        self.assertFalse(state_path.exists())
                    else:
                        self.assertEqual(state_path.read_text(), "2\n0\n")
                    self.assertEqual((self.old_dir / "chain-data").read_text(), "existing round")
                    # A fresh no-op scheduled call proves the failed manual
                    # process released its lock instead of blocking cron.
                    state_path.write_text("1\n0\n")
                    self.clear_actions()
                    scheduled = self.run_wrapper()
                    self.assertEqual(scheduled.returncode, 0, scheduled.stdout + scheduled.stderr)
                    self.assertIn("No restart for ckb in this test round", scheduled.stdout)
                    self.assertFalse(any(action[0] == "bash" for action in self.actions()))

    def test_invalid_manual_source_or_extra_arguments_do_not_create_state(self):
        self.prepare_run_fixture()
        (self.root / "env.txt").unlink()
        for args in (("other",), ("ckb-private", "extra")):
            with self.subTest(args=args):
                result = self.run_wrapper(*args)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse((self.root / "env.txt").exists())
                self.assertEqual(self.actions(), [])
                self.assertEqual((self.old_dir / "chain-data").read_text(), "existing round")

    def test_private_manual_round_is_not_restarted_and_next_pending_round_is_public(self):
        self.prepare_run_fixture()
        result = self.run_wrapper("ckb-private")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.clear_actions()
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No restart for ckb in this test round", result.stdout)
        self.assertFalse(any(action[0] in ("bash", "sudo", "curl", "gh", "wget") for action in self.actions()))
        self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")
        (self.root / "env.txt").write_text("2\n1\n")
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(["bash", "sync.sh", "test", "0", "ckb", "--stop-both"], self.actions())
        self.assertEqual((self.root / "env.txt").read_text(), "2\n0\n")

    def test_manual_run_excludes_scheduled_starts_and_collectors_without_leaking_lock_to_child(self):
        self.prepare_run_fixture()
        shutil.copyfile(SOURCE.parent / "get_diff.sh", self.root / "get_diff.sh")
        (self.root / "env.txt").write_text("2\n0\n")
        code = (
            "import os, pathlib, time; "
            "vf = os.environ.get('CKB_SYNC_EXPECTED_VERSION_FILE'); "
            "pathlib.Path(vf).write_text('0.212.0-rc10\\n') if vf else None; "
            "pathlib.Path(os.environ['CKB_TEST_FIXTURE']).joinpath('sync-ready').touch(); "
            "time.sleep(3)"
        )
        (self.root / "sync.sh").write_text(f"#!/bin/bash\n'{sys.executable}' -c \"{code}\"\n")
        manual = subprocess.Popen(
            ["/bin/bash", str(self.root / "run.sh"), "ckb-private"], cwd=self.root,
            env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            ready = self.root / "sync-ready"
            deadline = time.monotonic() + 5
            while not ready.exists() and manual.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready.exists(), "Manual fixture did not enter sync while holding its lock")
            scheduled = self.run_wrapper()
            self.assertEqual(scheduled.returncode, 0, scheduled.stdout + scheduled.stderr)
            self.assertEqual((self.root / "env.txt").read_text(), "2\n0\n")
            collector = subprocess.run(
                ["/bin/bash", str(self.root / "get_diff.sh")], cwd=self.root,
                env=self.env, capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(collector.returncode, 0, collector.stdout + collector.stderr)
            self.assertFalse(any(action[0] == "curl" for action in self.actions()), self.actions())
            sync_calls = [action for action in self.actions() if action[:2] == ["bash", "sync.sh"]]
            self.assertEqual(sync_calls, [["bash", "sync.sh", "main", "0", "ckb-private", "--stop-both"]])
            self.assertIn(["bash_fd9", "closed"], self.actions())
            self.assertNotIn(["bash_fd9", "open"], self.actions())
            stdout, stderr = manual.communicate(timeout=8)
            self.assertEqual(manual.returncode, 0, stdout + stderr)
            self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")
        finally:
            if manual.poll() is None:
                manual.terminate()
                manual.communicate(timeout=5)

    def test_manual_run_end_to_end_verifies_dynamic_version_from_real_sync_sh(self):
        shutil.copyfile(SOURCE.parent / "run.sh", self.root / "run.sh")
        for source, expected_rpc in (
            ("ckb", "0.212.0 (fixture ckb)"),
            ("ckb-private", "0.212.0-rc10 (fixture ckb-private)"),
        ):
            with self.subTest(source=source):
                self.clear_actions()
                (self.root / "env.txt").write_text("2\n0\n")
                (self.root / "rpc-response.json").write_text(json.dumps({"result": {"version": expected_rpc}}))
                result = self.run_wrapper(source)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.root / "env.txt").read_text(), "1\n0\n")
                self.assertEqual(list(self.root.glob(".ckb-sync-expected-version.*")), [])

        # RC RPC version must not satisfy a public stable expected version.
        self.clear_actions()
        (self.root / "env.txt").write_text("2\n0\n")
        (self.root / "rpc-response.json").write_text(json.dumps({"result": {"version": "0.212.0-rc10 (fixture ckb-private)"}}))
        result = self.run_wrapper("ckb")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("env.txt was not updated", result.stderr)
        self.assertEqual((self.root / "env.txt").read_text(), "2\n0\n")
        self.assertEqual(list(self.root.glob(".ckb-sync-expected-version.*")), [])

    def test_manual_version_pin_semantics_and_local_binary_override(self):
        # 1) Series pin "v0.211" matches v0.211.1 but must NOT match v0.2110.0.
        self.releases["ckb"].append(self.release("ckb", "v0.2110.0", "2026-12-31T00:00:00Z"))
        self.write_releases("ckb")
        original_sync = (self.root / "sync.sh").read_text()
        (self.root / "sync.sh").write_text(original_sync.replace('ckb_version_prefix=""', 'ckb_version_prefix="v0.211"', 1))
        result = self.run_sync("main", "0", "ckb")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.211.1\n", result.stdout)

        # 2) Exact tag pin "v0.212.0-rc4" must NOT match "v0.212.0-rc40".
        self.releases["ckb-private"].extend([
            self.release("ckb-private", "v0.212.0-rc4", "2026-12-21T00:00:00Z"),
            self.release("ckb-private", "v0.212.0-rc40", "2026-12-24T00:00:00Z"),
        ])
        self.write_releases("ckb-private")
        (self.root / "sync.sh").write_text(original_sync.replace('ckb_version_prefix=""', 'ckb_version_prefix="v0.212.0-rc4"', 1))
        result = self.run_sync("main", "0", "ckb-private")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.212.0-rc4\n", result.stdout)

        # 3) Wildcard pin "v0.213.0-rc*" on public ckb allows prereleases and picks rc2 over rc1.
        (self.root / "sync.sh").write_text(original_sync.replace('ckb_version_prefix=""', 'ckb_version_prefix="v0.213.0-rc*"', 1))
        result = self.run_sync("main", "0", "ckb")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Latest CKB version: v0.213.0-rc2\n", result.stdout)

        # 4) Local `cp ../ckb` override records the overridden binary's version for run.sh RPC check.
        checkout = self.root / "checkout"
        checkout.mkdir()
        shutil.copyfile(SOURCE.parent / "run.sh", checkout / "run.sh")
        local_ckb = self.root / "ckb"
        local_ckb.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = "--version" ]; then\n'
            "  printf '%s\\n' 'ckb 0.210.0 (localoverride 2026-12-29)'\n"
            'elif [ "$1" = "init" ]; then\n'
            "  printf '%s\\n' 'spec = \"specs/mainnet.toml\"' 'listen_address = \"127.0.0.1:8114\"' 'modules = [\"Chain\"]' > ckb.toml\n"
            "fi\n"
        )
        local_ckb.chmod(0o755)
        (checkout / "sync.sh").write_text(
            original_sync.replace(
                '# cp ../ckb "${LABEL}_ckb_${ckb_version}_x86_64-unknown-linux-gnu/ckb"',
                'cp ../ckb "${LABEL}_ckb_${ckb_version}_x86_64-unknown-linux-gnu/ckb"',
                1,
            )
        )
        (checkout / "env.txt").write_text("2\n0\n")
        (self.root / "rpc-response.json").write_text(
            json.dumps({"result": {"version": "0.210.0 (localoverride 2026-12-29)"}})
        )
        result = subprocess.run(
            ["/bin/bash", str(checkout / "run.sh"), "ckb"],
            cwd=checkout, env=self.env, capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((checkout / "env.txt").read_text(), "1\n0\n")
        self.assertEqual(list(checkout.glob(".ckb-sync-expected-version.*")), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
