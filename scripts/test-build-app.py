#!/usr/bin/env python3
"""在隔离目录执行真实打包和安装，替代 Swift 编译阶段。"""

from pathlib import Path
import importlib.util
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from app_bundle import APP_NAME, verify_app


ROOT = Path(__file__).resolve().parent.parent


class BuildAppTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="nc2shell-package-test-", suffix=".noindex")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for directory in ("scripts", "Assets", ".build/release", ".build/checkouts/SwiftTerm"):
            (self.root / directory).mkdir(parents=True)
        for name in ("scripts/build-app.sh", "scripts/app_bundle.py", "scripts/install-app.py",
                     "LICENSE", "Assets/AppIcon-A-Refined.icns"):
            shutil.copy2(ROOT / name, self.root / name)
        self.dependency_license = b"Isolated third-party license fixture\n"
        (self.root / ".build/checkouts/SwiftTerm/LICENSE").write_bytes(self.dependency_license)
        shutil.copy("/usr/bin/true", self.root / ".build/release/Nc2Shell")
        (self.root / "scripts/swift.sh").write_text(
            '#!/bin/bash\nset -euo pipefail\n'
            'if [[ "$*" == *"--show-bin-path"* ]]; then printf "%s\\n" "$PWD/.build/release"; fi\n'
        )

    def run_script(self, *args):
        result = subprocess.run(args, cwd=self.root, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_signed_bundle_includes_version_and_licenses(self):
        self.run_script("bash", "scripts/build-app.sh")
        self.run_script("bash", "scripts/build-app.sh")
        self.assertEqual(sorted(path.name for path in (self.root / "dist").iterdir()), ["Nc2Shell.zip"])
        self.assertEqual(list(self.root.rglob("*.app")), [])
        self.assertEqual(list((self.root / ".build").glob("app-package-*")), [])
        with zipfile.ZipFile(self.root / "dist/Nc2Shell.zip") as archive:
            self.assertIsNone(archive.testzip())
            info = plistlib.loads(archive.read("Nc2Shell.app/Contents/Info.plist"))
            self.assertEqual(info.get("NSLocalNetworkUsageDescription"),
                             "Nc2Shell 需要访问本地网络，以便连接局域网内的 SSH 服务器并进行文件传输。")
            self.assertRegex(info["CFBundleShortVersionString"], r"^[0-9]+\.[0-9]+\.[0-9]+$")
            self.assertRegex(info["CFBundleVersion"], r"^[0-9]+$")
            resources = "Nc2Shell.app/Contents/Resources/"
            self.assertEqual(archive.read(resources + "LICENSE"), (ROOT / "LICENSE").read_bytes())
            self.assertEqual(archive.read(resources + "ThirdParty/SwiftTerm-LICENSE.txt"), self.dependency_license)

    def test_with_app_runs_command_inside_cleaned_stage(self):
        check = ("from pathlib import Path; import os; "
                 "exe = Path(os.environ['NC2SHELL_TEST_ASKPASS_EXECUTABLE']); "
                 "assert exe.is_file(); print(exe)")
        output = self.run_script("bash", "scripts/build-app.sh", "--with-app", sys.executable, "-c", check)
        executable = Path(output.splitlines()[-1])
        self.assertFalse(executable.parents[3].exists())
        self.assertFalse((self.root / "dist").exists())

    def test_two_installs_leave_one_app_and_verified_previous_zip(self):
        installed, previous = self.prepare_upgrade()
        self.run_script(sys.executable, "-B", "scripts/install-app.py", "--test-root", self.root)
        self.assertNotEqual(verify_app(installed), previous)
        self.assertEqual(list(self.root.rglob("*.app")), [installed])
        backups = list((self.root / "Backups").glob("*.zip"))
        self.assertEqual(len(backups), 1)
        unpacked = self.root / "unpacked"
        self.run_script("/usr/bin/ditto", "-x", "-k", backups[0], unpacked)
        self.assertEqual(verify_app(unpacked / APP_NAME), previous)
        self.run_script(sys.executable, "-B", "scripts/install-app.py", "--test-root", self.root)
        self.assertEqual(list((self.root / "Backups").glob("*.zip")), backups)
        self.assertEqual(list(installed.parent.iterdir()), [installed])

    def test_failure_after_exchange_restores_previous_app(self):
        installed, previous = self.prepare_upgrade()
        spec = importlib.util.spec_from_file_location("install_app", ROOT / "scripts/install-app.py")
        installer = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(installer)

        def fail_new_install(app):
            info = verify_app(app)
            if app == installed and info != previous:
                raise ValueError("simulated post-install verification failure")
            return info

        with patch.object(installer, "verify_app", side_effect=fail_new_install):
            with self.assertRaisesRegex(ValueError, "simulated post-install verification failure"):
                installer.install(self.root / "dist/Nc2Shell.zip", installed.parent,
                                  self.root / "Backups", official=False)
        self.assertEqual(verify_app(installed), previous)
        self.assertEqual(list(installed.parent.iterdir()), [installed])
        self.assertEqual(len(list((self.root / "Backups").glob("*.zip"))), 1)

    def test_cleanup_stages_app_without_app_extension_and_restores_on_trash_error(self):
        spec = importlib.util.spec_from_file_location("clean_build", ROOT / "scripts/clean-build.py")
        cleaner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cleaner)
        app = self.root / APP_NAME
        app.mkdir()
        trash = self.root / "trash"
        trash.touch()
        staged = app.with_name(app.name + ".noindex")

        def reject_trash(args, **kwargs):
            self.assertEqual(args[-1], staged)
            self.assertTrue(staged.is_dir())
            if args[0] == trash:
                raise subprocess.CalledProcessError(1, args)

        with patch.object(cleaner, "TRASH", trash), patch.object(cleaner.subprocess, "run",
                                                               side_effect=reject_trash):
            with self.assertRaises(subprocess.CalledProcessError):
                cleaner.move_to_trash([(app, True)])
        self.assertTrue(app.is_dir())
        self.assertFalse(staged.exists())

    def prepare_upgrade(self):
        self.run_script("bash", "scripts/build-app.sh")
        self.run_script(sys.executable, "-B", "scripts/install-app.py", "--test-root", self.root)
        installed = self.root / "Applications" / APP_NAME
        previous = verify_app(installed)
        (self.root / ".build/checkouts/SwiftTerm/LICENSE").write_bytes(b"Updated license fixture\n")
        self.run_script("bash", "scripts/build-app.sh")
        return installed, previous


if __name__ == "__main__":
    unittest.main()
