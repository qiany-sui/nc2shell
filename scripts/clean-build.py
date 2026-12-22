#!/usr/bin/env python3
"""预览本项目旧版打包残留，按明确指定的路径移入废纸篓。"""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile

from app_bundle import APP_NAME, require_closed, verify_app


ROOT = Path(__file__).resolve().parent.parent
TRASH = Path("/usr/bin/trash")


def candidates():
    dist = ROOT / "dist"
    legacy = dist / APP_NAME
    if not dist.is_symlink() and legacy.exists():
        yield legacy, (legacy,), "旧版打包输出"

    build = ROOT / ".build"
    if not build.is_symlink():
        for folder in sorted(build.glob("app-package-*")):
            if (folder.is_symlink() or not folder.is_dir()
                    or not re.fullmatch(r"app-package-[a-z0-9_]{8}", folder.name)):
                continue
            entries = tuple(folder.iterdir())
            if entries and all(entry.name in (APP_NAME, f"previous-{APP_NAME}") for entry in entries):
                yield folder, entries, "旧版打包暂存"

    bytecode = ROOT / "scripts/__pycache__"
    if bytecode.is_dir() and not bytecode.is_symlink():
        entries = tuple(bytecode.iterdir())
        if entries and all(entry.is_file() and not entry.is_symlink() and
                           re.fullmatch(r".+\.cpython-[0-9]+(?:\.opt-[12])?\.pyc", entry.name)
                           for entry in entries):
            yield bytecode, (), "脚本 Python 字节码"


def verified_candidates():
    result = {}
    for path, apps, purpose in candidates():
        try:
            for app in apps:
                verify_app(app)
            size = subprocess.check_output(["/usr/bin/du", "-sk", path], text=True).split()[0]
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            print(f"已保留 {path.relative_to(ROOT)}，无法核实归属或完整性（{error}）")
            continue
        result[path.relative_to(ROOT)] = (apps, purpose, int(size))
    return result


def move_to_trash(paths):
    folder = None
    if not TRASH.exists():
        # macOS 14 没有 trash 命令，保留原来的项目相对路径。
        trash = Path.home() / ".Trash"
        if trash.is_symlink() or any(path.stat().st_dev != trash.stat().st_dev for path, _ in paths):
            raise ValueError("无法使用同卷的用户废纸篓。")
        folder = Path(tempfile.mkdtemp(prefix="Nc2Shell-build-", suffix=".noindex", dir=trash))
    for path, contains_app in paths:
        # Spotlight 可能继续识别废纸篓内的裸应用。
        staged = path.with_name(path.name + ".noindex") if contains_app else path
        if contains_app:
            if staged.exists() or staged.is_symlink():
                raise ValueError(f"回收暂存路径已存在：{staged}")
            path.rename(staged)
        try:
            if contains_app:
                try:
                    subprocess.run(["/usr/bin/mdimport", "-i", staged], check=True, timeout=15)
                except (OSError, subprocess.SubprocessError) as error:
                    print(f"Spotlight 单项刷新失败（{error}）")
            if folder is None:
                subprocess.run([TRASH, "-s", "-v", staged], check=True)
            else:
                destination = folder / staged.relative_to(ROOT)
                destination.parent.mkdir(parents=True, exist_ok=True)
                staged.rename(destination)
                print(f"{path} → {destination}")
        except BaseException:
            if contains_app and staged.exists() and not path.exists() and not path.is_symlink():
                staged.rename(path)
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", nargs="+", type=Path, metavar="项目相对路径")
    args = parser.parse_args()
    try:
        available = verified_candidates()
        if args.apply is None:
            for path, (_, purpose, size) in available.items():
                print(f"{size:>8} KiB  {path}  {purpose}")
            print(f"合计 {sum(size for _, _, size in available.values())} KiB")
            return

        requested = list(dict.fromkeys(args.apply))
        for path in requested:
            if path not in available:
                raise ValueError(f"路径不在本次预览中：{path}")
            for app in available[path][0]:
                require_closed(app)
        move_to_trash([(ROOT / path, bool(available[path][0])) for path in requested])
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"清理中止：{error}\n")


if __name__ == "__main__":
    main()
