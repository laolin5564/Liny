from pathlib import Path
import tempfile
import unittest
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Backend"))
import changes


class EditorCopyTests(unittest.TestCase):
    def test_isolated_compacted_drafts(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            path = "中文/版本.md"
            for folder, value in (("source", b"original"), ("result", b"candidate\r\n")):
                file = stage / folder / path
                file.parent.mkdir(parents=True)
                file.write_bytes(value)
            changes.capture(stage / "source", stage / "base")
            changes.summary(stage)
            before = changes.diff(stage, path)
            changes.compact(stage)
            draft = changes.editor_copy(stage, stage / "edits", path)
            self.assertEqual(draft.read_bytes(), b"candidate\r\n")
            draft.write_bytes(b"edited")
            self.assertEqual(changes.editor_copy(stage, stage / "edits", path).read_bytes(), b"edited")
            self.assertEqual(changes.diff(stage, path), before)
            with self.assertRaises(ValueError):
                changes.editor_copy(stage, stage / "edits", "../version")
