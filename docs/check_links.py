"""Check local links, images and search results in Documenter's rendered pages."""

import json
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.ids = set()
        self.links = set()
        self.feed(path.read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if attrs.get("id"):
            self.ids.add(attrs["id"])
        if tag == "a" and attrs.get("href"):
            self.links.add(attrs["href"])
        if tag == "img" and attrs.get("src"):
            self.links.add(attrs["src"])


def check_target(pages, source, href):
    link = urlsplit(href)
    if link.scheme or link.netloc or link.path.startswith("/"):
        return True  # External or site-wide links need a deployed site.
    target = source
    if link.path:
        target = (source.parent / unquote(link.path)).resolve()
        if target.is_dir():  # Pretty URLs in CI.
            target /= "index.html"
    if target not in pages:
        return target.suffix != ".html" and target.is_file()
    return not link.fragment or unquote(link.fragment) in pages[target].ids


def check_language(root):
    pages = {path: Page(path) for path in root.rglob("*.html")}
    # Documenter writes a JavaScript assignment. Read its JSON data without
    # evaluating the script. Result locations are relative to the site root.
    search = (root / "search_index.js").read_text(encoding="utf-8")
    index = json.loads(search.split("=", 1)[1].strip().rstrip(";"))["docs"]
    if root / "index.html" not in pages or not index:
        raise ValueError(f"Incomplete documentation in {root}")

    failures = []
    for source, page in pages.items():
        for href in page.links:
            if not check_target(pages, source, href):
                failures.append(f"{source.relative_to(root.parent).as_posix()} -> {href}")
    for entry in index:
        href = entry["location"]
        if not check_target(pages, root / "index.html", href):
            failures.append(f"{root.name}/search_index.js -> {href}")
    print(f"{root.name} checked {len(pages)} pages and {len(index)} search results")
    return failures


if __name__ == "__main__":
    build = Path(__file__).resolve().parent / "build"
    broken = check_language(build / "en") + check_language(build / "ja")
    if broken:
        raise SystemExit("\n".join(sorted(broken)))
