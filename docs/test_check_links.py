"""Exercise the local link check on a small rendered documentation tree."""

import tempfile
import unittest
from pathlib import Path

from check_links import check_language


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
                '<img src="data:image/png;base64,AAAA">'
                '<img src="gray%20pixels.png">'
            )

            self.assertEqual(check_language(root), ["en/examples/index.html -> gray%20pixels.png"])
            (example / "gray pixels.png").touch()
            self.assertEqual(check_language(root), [])

            (example / "index.html").write_text('<h2 id="renamed">Gradient</h2>')
            self.assertCountEqual(check_language(root), [
                "en/index.html -> examples/#gradient",
                "en/search_index.js -> examples/#gradient",
            ])


if __name__ == "__main__":
    unittest.main()
