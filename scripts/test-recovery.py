"""在独立进程中验证恢复资料的锁、短写、中断和清理边界。仅编译本地 Core 源码，不启动应用。"""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def build(directory):
    # 只改临时源码副本。每个注入位置都必须恰好匹配一次，防止源码变化后误报通过。
    publish = "try data.write(to: fileURL, options: .atomic)"
    remove = "try removeCleanupFile(file.url)"
    changes = {
        "CheckpointJournal.swift": (publish, f'''
            let boundary = ProcessInfo.processInfo.environment["NC2_RECOVERY_TEST"]
            if boundary == "before" && !append.isEmpty {{ Darwin._exit(61) }}
            if boundary == "full" {{ throw CocoaError(.fileWriteOutOfSpace) }}
            {publish}
            if boundary == "after" && compact {{ Darwin._exit(62) }}'''),
        "TransferRecoveryStore.swift": (remove, f'''{remove}
            if file.url.pathExtension == "log" && ProcessInfo.processInfo.environment["NC2_RECOVERY_TEST"] == "cleanup" {{
                Darwin._exit(63)
            }}'''),
    }
    sources = []
    for path in sorted((ROOT / "Sources/Nc2ShellCore").rglob("*.swift")):
        if path.name in changes:
            anchor, replacement = changes.pop(path.name)
            source = path.read_text()
            if source.count(anchor) != 1:
                raise RuntimeError(f"请重新核对 {path.name} 的中断位置")
            path = directory / path.name
            path.write_text(source.replace(anchor, replacement))
        sources.append(path)
    if changes:
        raise RuntimeError(f"缺少故障测试源文件 {sorted(changes)}")
    executable = directory / "probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-package-name", "nc2shell", "-module-name", "Nc2ShellCore",
                    "-target", "arm64-apple-macosx14.0", "-swift-version", "5", "-Onone", "-whole-module-optimization",
                    "-module-cache-path", directory / "modules", *sources, ROOT / "scripts/RecoveryProbe.swift", "-o", executable],
                   check=True)
    return executable


def check(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def exercise(directory, executable):
    def run(mode, status=0, fault="", folder="sample"):
        result = subprocess.run([executable, directory / folder, mode], timeout=30,
                                env={**os.environ, "NC2_RECOVERY_TEST": fault})
        check(result.returncode == status, f"{mode} 退出状态应为 {status}，实际为 {result.returncode}")

    run("short", 64, folder="short")
    partial, = (directory / "short").glob("v4/*/*.log")
    data = partial.read_bytes()
    check(len(data) == 17, "未发生预期的短写")
    run("retry", folder="short")
    check(partial.read_bytes() == data, "重试覆盖了未提交的短写日志")

    run("seed")
    head, = (directory / "sample").glob("v4/*/checkpoint.json")
    folder = head.parent

    def locks():
        return {path.name: path.stat().st_ino for path in folder.glob("*.lock")}

    def log():
        return folder / ("checkpoint-" + json.loads(head.read_bytes())["generation"] + ".log")

    initial_locks = locks()
    check(len(initial_locks) == 2, "缺少恢复锁")
    with (folder / "metadata.lock").open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run("locked")
    prior = log()
    original, stable = prior.read_bytes(), head.read_bytes()
    run("advance", 61, "before")
    extra = prior.read_bytes()
    check(len(extra) > len(original) and extra.startswith(original) and stable == head.read_bytes(), "提交前中断改变了旧进度")
    run("copying")
    run("full", fault="full")
    run("copying")
    check(head.read_bytes() == stable, "空间不足仍发布了清理意图")
    unpublished, = [path for path in folder.glob("*.log") if path != prior]
    retained = unpublished.read_bytes()
    run("advance", 62, "after")
    new = log()
    check(new != prior and new.is_file() and head.read_bytes() != stable, "换代后未能找到新日志")
    run("installing")
    run("cleanup", 63, "cleanup")
    check(not (folder / "task.json").exists() and not new.exists() and head.is_file(), "清理中断后文件顺序异常")
    run("orphan")
    check(not head.exists() and locks() == initial_locks, "清理孤立资料破坏了锁或残留清单")
    check(prior.read_bytes() == extra and unpublished.read_bytes() == retained, "未提交的日志原件被改变")
    check({p.name for p in folder.iterdir()} == set(initial_locks) | {prior.name, unpublished.name}, "出现未预期的残留文件")
    print("跨进程锁、17 字节短写、提交前后中断、空间不足、清理中断及孤立资料复核均通过。")


if __name__ == "__main__":
    (ROOT / "work").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="nc2shell-recovery-test-", dir=ROOT / "work") as temporary:
        directory = Path(temporary).resolve()
        exercise(directory, build(directory))
