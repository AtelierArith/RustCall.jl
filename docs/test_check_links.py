"""Exercise the local link check on a small rendered documentation tree."""

import base64
import tempfile
import unittest
from pathlib import Path

from check_links import check_language


# A complete, one-pixel PNG. Truncating the last two bytes still produces
# valid base64 but loses part of the final chunk's checksum.
PIXEL = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC"
    "AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


class LocalLinks(unittest.TestCase):
    def test_images_and_search_results(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve() / "en"
            example = root / "examples"
            example.mkdir(parents=True)
            (root / "index.html").write_text('<a href="examples/#gradient">Image</a>')
            (root / "search_index.js").write_text(
                'var index = {"docs":[{"location":"examples/#gradient"}]};'
            )
            (example / "index.html").write_text(
                '<h2 id="gradient">Gradient</h2>'
                f'<img src="data:image/png;base64,{PIXEL}">'
                '<img src="gray%20pixels.png">'
            )

            self.assertEqual(check_language(root), ["en/examples/index.html -> gray%20pixels.png"])
            (example / "gray pixels.png").write_bytes(base64.b64decode(PIXEL))
            self.assertEqual(check_language(root), [])

            (example / "index.html").write_text('<h2 id="renamed">Gradient</h2>')
            self.assertCountEqual(check_language(root), [
                "en/index.html -> examples/#gradient",
                "en/search_index.js -> examples/#gradient",
            ])

    def test_truncated_pngs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve() / "ja"
            root.mkdir()
            page = root / "index.html"
            (root / "search_index.js").write_text(
                'var index = {"docs":[{"location":"index.html"}]};'
            )
            truncated = base64.b64decode(PIXEL)[:-2]
            (root / "sample.png").write_bytes(truncated)
            for encoded in (base64.b64encode(truncated).decode(), "not base64!"):
                with self.subTest(encoded=encoded):
                    page.write_text(
                        f'<img src="data:image/png;base64,{encoded}">'
                        '<img src="sample.png">'
                    )
                    self.assertCountEqual(check_language(root), [
                        "ja/index.html -> invalid inline PNG",
                        "ja/index.html -> sample.png",
                    ])


if __name__ == "__main__":
    unittest.main()
