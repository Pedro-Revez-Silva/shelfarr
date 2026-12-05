import os
import subprocess
import sys
import unittest

from support import SCRIPTS

APPS = SCRIPTS.parent
COMMANDS = {
    APPS / "android" / "tools" / "audio-durability-acceptance.py": ("Emulator-only acceptance of audiobook listening durability across abrupt process death.", 54),
    APPS / "android" / "tools" / "in-app-update-acceptance.py": ("Emulator-only acceptance of Shelfarr's real in-app Android update.", 52),
    APPS / "ios" / "RuntimeSmoke" / "smoke_server.py": ("Fixture server for the iOS simulator runtime smoke test.", 11),
    SCRIPTS / "android-device-info.py": ("Collect read-only Android acceptance metadata, without app data or device serials.", 13),
    SCRIPTS / "android-update-catalog.py": ("Maintains the publisher catalog that Shelfarr servers read Android builds from.", 40),
    SCRIPTS / "android-update-manifest.py": ("Describes a signed Android APK for the in-app updater, after checking it.", 71),
    SCRIPTS / "ios-distribute.py": ("Sign an iPhone/iPad archive with isolated, temporary signing material.", 17),
    SCRIPTS / "mock_consumer_server.py": ("A development stand-in for the Shelfarr consumer API.", 30),
}


def words(text: str) -> str:
    return " ".join(text.split())


class CommandLineHelpTest(unittest.TestCase):
    def test_every_command_starts_and_describes_itself(self):
        environment = {**os.environ, "COLUMNS": "80"}
        for command, (opening, lines) in COMMANDS.items():
            with self.subTest(command=command.name):
                result = subprocess.run([sys.executable, "-B", str(command), "--help"], capture_output=True, text=True, timeout=30, env=environment)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertTrue(result.stdout.startswith("usage: "), result.stdout)
                self.assertIn(words(opening), words(result.stdout))
                self.assertEqual(len(result.stdout.splitlines()), lines)


if __name__ == "__main__":
    unittest.main()
