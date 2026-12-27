# Documentation languages

English (`src/en`) is the source of truth. Japanese overrides live in `src/ja`
with the same relative filenames. Keep a `<!-- Translation source: ... -->`
comment at the top of each translation. For pages updated together, give
the relative path to the English page. When translating a change from an
earlier commit, include the commit ID as well.
All English pages have Japanese counterparts, including reference introductions and
platform/developer guides. Translations retain the examples and the technical
conditions while using concise Japanese prose.

`julia --project=docs docs/make.jl` builds both languages into `build/en` and
`build/ja`. `i18n.jl` stages complete source trees in a temporary directory,
overlays translations. The build first checks translation coverage so a new
English page cannot silently appear in Japanese as an English fallback.
The staging helper retains its marked fallback for standalone use.
API docstrings remain shared English content, explicitly identified in the
Japanese API index; executable examples and their output remain unchanged.
The Japanese type-contract prose is maintained in Markdown, and the build
refreshes only the region between `TYPE_MATRIX_START` / `TYPE_MATRIX_END`
from the same contract as the English table, with Japanese column headings.

Navigation lives in `navigation.jl`; Japanese section labels are in `i18n.jl`.
Keep corresponding filenames and heading IDs stable. Japanese headings use the
English page's original IDs, retaining the three introductory pages' existing
explicit IDs (`home`, `tutorial`, `troubleshooting`). Cross-references
are resolved independently within each language. The shared language switcher
in `src/en/assets/language-switcher.js` preserves the version, page, query
and section. If a translation needs a different heading ID, add the pair to
the switcher and run `node --test docs/test_language_switcher.js`.
Source edit links are disabled because builds use staged sources.

After a build, run `python3 docs/check_links.py` to check local images, links
and search results in both languages. Run `python3 -B docs/test_check_links.py`
to exercise the checker without building the site. CI sets
`RUSTCALL_CHECK_DOC_LINKS=true` to run this check before deployment.
Give headings that start with `#` an explicit `@id` so Documenter uses
the same fragment in the HTML, permalink and search results.

Deployment runs sequentially in one CI job, using `dirname = "en"` and `"ja"`.
The options are shared in `deployment.jl`. Every build first runs
`test_deployment.jl` against Documenter's GitHub Actions deployment decision for
both development and release events; this catches silent deployment skips
(such as a repository name whose casing differs from `GITHUB_REPOSITORY`).
Each language has its own `stable`, release versions, `dev` and PR previews.
New release documentation appears on the next tag; existing historical releases
are not rebuilt. The root language chooser links to `dev` so it works before the
first bilingual release. `publish_docs_landing.py` updates only the root file,
without replacing language trees. It runs only after deployment on main.

Preview with `python3 -m http.server --directory docs/build`; local URLs are
`/en/index.html` and `/ja/index.html` (CI uses pretty URLs).
