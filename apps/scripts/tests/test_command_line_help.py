import subprocess
import sys
import unittest

from support import SCRIPTS, load

APPS = SCRIPTS.parent
COMMANDS = [
    APPS / "android" / "tools" / "audio-durability-acceptance.py",
    APPS / "android" / "tools" / "in-app-update-acceptance.py",
    APPS / "ios" / "RuntimeSmoke" / "smoke_server.py",
    SCRIPTS / "android-device-info.py",
    SCRIPTS / "android-update-catalog.py",
    SCRIPTS / "android-update-manifest.py",
    SCRIPTS / "ios-distribute.py",
    SCRIPTS / "mock_consumer_server.py",
]


def words(text: str) -> str:
    return " ".join(text.split())


class CommandLineHelpTest(unittest.TestCase):
    def test_every_command_starts_and_describes_itself(self):
        for command in COMMANDS:
            with self.subTest(command=command.name):
                description = load(command, command.stem.replace("-", "_")).DESCRIPTION
                result = subprocess.run([sys.executable, "-B", str(command), "--help"], capture_output=True, text=True, timeout=30)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertTrue(result.stdout.startswith("usage: "), result.stdout)
                self.assertIn(words(description), words(result.stdout))


if __name__ == "__main__":
    unittest.main()
