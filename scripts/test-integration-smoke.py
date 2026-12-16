"""在安装了 Paramiko 的测试环境中验证完整回归判定，不启动回环服务。"""
import os
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

smoke = runpy.run_path(str(Path(__file__).with_name("integration-smoke.py")))


class CompleteRunTests(unittest.TestCase):
    def test_requires_each_discovered_case_exactly_once(self):
        verify = smoke["verify_test_run"]
        expected = {"AppTests.A/testOne", "CoreTests.B/testTwo"}
        first = "Test Case '-[AppTests.A testOne]' passed (0.021 seconds)."
        second = "Test Case '-[CoreTests.B testTwo]' passed (0.011 seconds)."
        verify(expected, ["Test Suite 'All tests' started", second, first, "Test run with 0 tests passed"])
        for lines in ([], [first], [first, second, second], [first, second.replace("passed", "skipped")],
                      [first, second.replace("passed", "failed")], [first, second, first.replace("One", "Other")]):
            with self.subTest(lines=lines), self.assertRaises(SystemExit):
                verify(expected, lines)

    def test_missing_dependencies_and_partial_run_do_not_start_server(self):
        with patch.dict(os.environ, {}, clear=True), self.assertRaisesRegex(SystemExit, "NC2SHELL_TEST_FISH"):
            smoke["complete_test_list"](Path.cwd())
        with patch("sys.argv", ["integration-smoke.py", "--require-complete", "--filter", "OnlyOne"]), \
                self.assertRaisesRegex(SystemExit, "筛选"):
            smoke["main"]()


if __name__ == "__main__":
    unittest.main()
