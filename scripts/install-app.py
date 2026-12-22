#!/usr/bin/env python3
"""核对 ZIP、保存旧版并同卷安装 Nc2Shell。"""

import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

from app_bundle import (
    APP_NAME, ARCHIVE_NAME, BUNDLE_ID, EXECUTABLE, LSREGISTER,
    archive_app, require_closed, unpack_app, verify_app,
)


APPLICATIONS = Path("/Applications")
ROOT = Path(__file__).resolve().parent.parent
RENAME_SWAP = 2
RENAME_EXCL = 4


def rename(source, destination, flag):
    operation = ctypes.CDLL(None, use_errno=True).renamex_np
    operation.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    operation.restype = ctypes.c_int
    if operation(os.fsencode(source), os.fsencode(destination), flag) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def identity(path):
    try:
        metadata = path.lstat()
        return metadata.st_dev, metadata.st_ino
    except FileNotFoundError:
        return None


def require_stopped(destination):
    processes = subprocess.check_output(["/bin/ps", "-ax", "-o", "comm="], text=True, timeout=15)
    if any(Path(line.strip()).name == EXECUTABLE.name for line in processes.splitlines()):
        raise ValueError("请先在 Nc2Shell 中结束活动任务并正常退出，再运行安装命令。")
    if destination.exists():
        require_closed(destination)


def register(destination):
    subprocess.run([LSREGISTER, "-f", destination], check=True, timeout=30)
    script = """
ObjC.import("AppKit");
function run(argv) {
    var url = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier(argv[0]);
    return url.isNil() ? "" : ObjC.unwrap(url.path);
}
"""
    default = subprocess.check_output(["/usr/bin/osascript", "-l", "JavaScript", "-e",
                                       script, BUNDLE_ID], text=True, timeout=30).strip()
    if not default or not Path(default).samefile(destination):
        raise ValueError(f"Launch Services 返回的启动路径：{default or '无'}")


def save_previous(destination, existing, backups, stage):
    if backups.is_symlink():
        raise ValueError(f"备份目录不能是符号链接：{backups}")
    backups.mkdir(mode=0o700, parents=True, exist_ok=True)
    backup = backups / f"Nc2Shell-{existing.version}-{existing.build}-{existing.digest[:16]}.zip"
    if backup.is_symlink():
        raise ValueError(f"备份不能是符号链接：{backup}")
    if backup.exists():
        check = stage / "backup-check"
        check.mkdir()
        if unpack_app(backup, check)[1] != existing:
            raise ValueError(f"已有备份与待替换应用不一致：{backup}")
    else:
        archive_app(destination, backup, existing)
    print(f"已验证旧版备份 {backup}", flush=True)


def install(archive, applications, backups, official):
    # 目录锁避免两次脚本安装同时修改目标，且无需留下锁文件。
    directory = os.open(applications, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
        destination = applications / APP_NAME
        if official:
            require_stopped(destination)
        stage = Path(tempfile.mkdtemp(prefix=".nc2shell-install-", suffix=".noindex", dir=applications))
        keep_stage = False
        try:
            # dist 的 ZIP 可以被一次新的构建原子替换，解包和校验共用本次输入。
            staged_archive = stage / ARCHIVE_NAME
            shutil.copyfile(archive, staged_archive)
            candidate, expected = unpack_app(staged_archive, stage)
            candidate_id = identity(candidate)
            previous_id = identity(destination)
            if previous_id is not None:
                existing = verify_app(destination)
                if existing == expected:
                    if official:
                        register(destination)
                    print(f"已安装相同应用 {destination}")
                    return
                save_previous(destination, existing, backups, stage)
                if verify_app(destination) != existing:
                    raise ValueError(f"备份期间旧应用发生变化：{destination}")

            if official:
                require_stopped(destination)
            if identity(destination) != previous_id:
                raise ValueError(f"安装期间目标发生变化：{destination}")

            # 替换后若无法确认回滚结果，保留现场和已经验证的 ZIP。
            keep_stage = True
            try:
                rename(candidate, destination, RENAME_SWAP if previous_id else RENAME_EXCL)
                if identity(destination) != candidate_id or verify_app(destination) != expected:
                    raise ValueError(f"安装后应用校验失败：{destination}")
                if official:
                    register(destination)
            except BaseException:
                if identity(destination) == candidate_id and identity(candidate) == previous_id:
                    if official:
                        require_stopped(destination)
                        if previous_id is None:
                            subprocess.run([LSREGISTER, "-u", destination], timeout=30)
                    rename(destination, candidate, RENAME_SWAP if previous_id else RENAME_EXCL)
                    if previous_id is not None:
                        if verify_app(destination) != existing:
                            raise ValueError(f"回滚后的应用校验失败：{destination}")
                        if official:
                            register(destination)
                    print(f"已恢复安装前状态 {destination}", file=sys.stderr)
                elif identity(destination) != previous_id or identity(candidate) != candidate_id:
                    raise
                keep_stage = False
                raise
            keep_stage = False
            print(f"已校验安装 {destination}  {expected.version} ({expected.build})")
        finally:
            if keep_stage:
                print(f"需核对安装现场 {stage}", file=sys.stderr)
            else:
                shutil.rmtree(stage)
    finally:
        os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", nargs="?", type=Path, default=ROOT / "dist" / ARCHIVE_NAME)
    parser.add_argument("--test-root", type=Path, help="现有临时目录，隔离保存应用和备份")
    args = parser.parse_args()
    try:
        official = args.test_root is None
        if official:
            applications = APPLICATIONS.resolve(strict=True)
            backups = Path.home() / "Library/Application Support/Nc2Shell Install Backups"
        else:
            root = args.test_root.resolve(strict=True)
            if not root.is_dir() or not any(parent in root.parents for parent in (
                Path("/private/tmp"), Path(tempfile.gettempdir()).resolve(),
            )):
                raise ValueError("--test-root 需要指向系统临时目录下的独立目录。")
            applications = root / "Applications"
            if applications.is_symlink() or (applications.exists() and applications.samefile(APPLICATIONS)):
                raise ValueError(f"隔离应用目录无效：{applications}")
            applications.mkdir(exist_ok=True)
            backups = root / "Backups"
        install(args.archive.resolve(strict=True), applications, backups, official)
    except (OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f"安装失败：{error}\n")


if __name__ == "__main__":
    main()
