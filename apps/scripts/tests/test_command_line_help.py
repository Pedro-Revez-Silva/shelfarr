import json
import subprocess
import sys
import unittest
from pathlib import Path

from support import SCRIPTS

APPS = SCRIPTS.parent
DESCRIPTIONS = json.loads((Path(__file__).with_name("command_line_help.json")).read_text(encoding="utf-8"))


def words(text: str) -> str:
    return " ".join(text.split())


class CommandLineHelpTest(unittest.TestCase):
    def test_every_command_starts_and_prints_its_whole_description(self):
        self.assertEqual(len(DESCRIPTIONS), 8)
        for command, description in DESCRIPTIONS.items():
            with self.subTest(command=command):
                result = subprocess.run([sys.executable, "-B", str(APPS / command), "--help"], capture_output=True, text=True, timeout=30)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertTrue(result.stdout.startswith("usage: "), result.stdout)
                self.assertIn(words(description), words(result.stdout))


if __name__ == "__main__":
    unittest.main()
