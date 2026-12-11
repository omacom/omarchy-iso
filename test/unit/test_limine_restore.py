import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("limine_restore", ROOT / "test/limine-restore.py")
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MOD)


class LimineRestorePromptTest(unittest.TestCase):
    def test_prompt_sequence_answers_choice_description_and_declines_reboot(self):
        reply, step = MOD.handle_output(b"Choice: ", 0, "1")
        self.assertEqual(reply, b"1\r")
        self.assertEqual(step, 1)

        reply, step = MOD.handle_output(b"Description for backup subvolume @: ", step, "1")
        self.assertEqual(reply, b"integration-test-backup\r")
        self.assertEqual(step, 2)

        reply, step = MOD.handle_output(b"Restore complete. Reboot now? [Y/n]: ", step, "1")
        self.assertEqual(reply, b"n\r")
        self.assertEqual(step, 3)

        reply, step = MOD.handle_output(b"Reboot now? [Y/n]: ", step, "1")
        self.assertIsNone(reply)
        self.assertEqual(step, 3)

    def test_progress_text_does_not_trigger_early_decline(self):
        reply, step = MOD.handle_output(b"Proceeding with snapshot restore...\n", 1, "1")
        self.assertIsNone(reply)
        self.assertEqual(step, 1)

    def test_unrecognized_output_waits(self):
        reply, step = MOD.handle_output(b"Mounting Btrfs...\n", 0, "1")
        self.assertIsNone(reply)
        self.assertEqual(step, 0)


if __name__ == "__main__":
    unittest.main()
