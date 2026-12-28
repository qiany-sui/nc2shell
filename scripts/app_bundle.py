"""打包及核对 Nc2Shell 的签名应用和 ZIP。"""

from dataclasses import dataclass
from pathlib import Path, PurePosixPath
import hashlib
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile


APP_NAME = "Nc2Shell.app"
BUNDLE_ID = "com.nc2oding.Nc2Shell"
EXECUTABLE = Path("Contents/MacOS/Nc2Shell")
ARCHIVE_NAME = "Nc2Shell.zip"
SIGNATURE_CHECK = ["/usr/bin/codesign", "--verify", "--deep", "--strict"]
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/"
              "LaunchServices.framework/Support/lsregister")


@dataclass(frozen=True)
class Bundle:
    version: str
    build: str
    digest: str


def verify_app(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"应用目录无效：{app}")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if not isinstance(info, dict):
        raise ValueError(f"应用 Info.plist 无效：{app}")
    version = info.get("CFBundleShortVersionString", "")
    build = info.get("CFBundleVersion", "")
    if (info.get("CFBundleIdentifier") != BUNDLE_ID
            or info.get("CFBundleExecutable") != EXECUTABLE.name
            or not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)
            or not isinstance(build, str) or not re.fullmatch(r"[0-9]+", build)):
        raise ValueError(f"应用身份或版本无效：{app}")
    subprocess.run([*SIGNATURE_CHECK, app], check=True)
    digest = hashlib.sha256()
    for path in sorted(app.rglob("*")):
        metadata = path.lstat()
        regular = stat.S_ISREG(metadata.st_mode)
        if not (stat.S_ISDIR(metadata.st_mode) or regular):
            raise ValueError(f"应用包包含不支持的文件类型：{path}")
        digest.update(os.fsencode(path.relative_to(app)) + b"\0")
        digest.update(f"{metadata.st_mode}:{metadata.st_size if regular else 0}\0".encode())
        if regular:
            with path.open("rb") as stream:
                for chunk in iter(lambda: stream.read(128 * 1024), b""):
                    digest.update(chunk)
    return Bundle(version, build, digest.hexdigest())


def unpack_app(archive, folder):
    with zipfile.ZipFile(archive) as zipped:
        for member in zipped.infolist():
            parts = PurePosixPath(member.filename).parts
            kind = stat.S_IFMT(member.external_attr >> 16)
            if (not parts or parts[0] not in (APP_NAME, "__MACOSX")
                    or ".." in parts or "\\" in member.filename
                    or kind not in (0, stat.S_IFDIR, stat.S_IFREG)):
                raise ValueError(f"ZIP 含有不支持的条目：{member.filename}")
        corrupt_member = zipped.testzip()
        if corrupt_member is not None:
            raise ValueError(f"ZIP 校验失败：{corrupt_member}")
    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, folder], check=True)
    app = folder / APP_NAME
    return app, verify_app(app)


def archive_app(app, destination, expected):
    with tempfile.TemporaryDirectory(prefix=".nc2shell-archive-", suffix=".noindex",
                                     dir=destination.parent) as temporary:
        stage = Path(temporary)
        archive = stage / ARCHIVE_NAME
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent",
                        app, archive], check=True)
        restored = stage / "restored"
        restored.mkdir()
        if unpack_app(archive, restored)[1] != expected:
            raise ValueError(f"ZIP 解包结果与原应用不一致：{app}")
        with archive.open("rb") as stream:
            os.fsync(stream.fileno())
        os.replace(archive, destination)
        directory = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)


def require_closed(app):
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-t", "+D", app / "Contents"],
                            capture_output=True, text=True, timeout=30)
    if result.returncode != 1 or result.stdout or result.stderr:
        raise ValueError(f"无法确认应用包未被占用：{app}")


def build_app(binary_dir, command):
    root = Path.cwd()
    # 独立的打包目录避免 SwiftPM 只读资源影响重复打包。
    with tempfile.TemporaryDirectory(prefix="nc2shell-package-", suffix=".noindex") as temporary:
        app = Path(temporary) / APP_NAME
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources/ThirdParty").mkdir(parents=True)
        shutil.copy2(binary_dir / EXECUTABLE.name, app / EXECUTABLE)
        for resource in binary_dir.glob("*.bundle"):
            shutil.copytree(resource, contents / "Resources" / resource.name)
        shutil.copy2(root / "LICENSE", contents / "Resources/LICENSE")
        shutil.copy2(root / ".build/checkouts/SwiftTerm/LICENSE",
                     contents / "Resources/ThirdParty/SwiftTerm-LICENSE.txt")
        shutil.copy2(root / "Assets/AppIcon-A-Refined.icns", contents / "Resources/AppIcon.icns")
        info = {
            "CFBundleExecutable": EXECUTABLE.name, "CFBundleName": "Nc2Shell",
            "CFBundleDisplayName": "Nc2Shell", "CFBundleIdentifier": BUNDLE_ID,
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "0.12.31", "CFBundleVersion": "50",
            "CFBundleIconFile": "AppIcon.icns", "LSMinimumSystemVersion": "14.0",
            "NSPrincipalClass": "NSApplication", "NSHighResolutionCapable": True,
            "NSLocalNetworkUsageDescription": "Nc2Shell 需要访问本地网络，以便连接局域网内的 SSH 服务器并进行文件传输。",
        }
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", app], check=True)
        verified = verify_app(app)
        if command:
            environment = dict(os.environ, NC2SHELL_TEST_ASKPASS_EXECUTABLE=str(app / EXECUTABLE))
            return subprocess.run(command, env=environment).returncode

        dist = root / "dist"
        if dist.is_symlink():
            raise ValueError(f"打包目录不能是符号链接：{dist}")
        dist.mkdir(exist_ok=True)
        destination = dist / ARCHIVE_NAME
        archive_app(app, destination, verified)
        print(destination)
        return 0


if __name__ == "__main__":
    raise SystemExit(build_app(Path(sys.argv[1]), sys.argv[3:]))
