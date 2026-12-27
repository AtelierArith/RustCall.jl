// Run the same browser script that Documenter copies into both builds.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const script = fs.readFileSync(path.join(__dirname, "src/en/assets/language-switcher.js"), "utf8");

function openPage(lang, href, documenterBaseURL = ".") {
    let nav;
    const events = {};
    const document = {
        documentElement: { lang },
        getElementById(id) {
            assert.equal(id, "documenter-page");
            return { prepend(element) { nav = element; } };
        },
        createElement() {
            return {
                children: [],
                get childElementCount() { return this.children.length; },
                append(child) { if (typeof child !== "string") this.children.push(child); },
                setAttribute(name, value) { this[name] = value; },
            };
        },
        addEventListener(name, listener) { events[name] = listener; },
    };
    const window = { location: new URL(href), documenterBaseURL, addEventListener: document.addEventListener };
    vm.runInNewContext(script, { document, window, URL });
    events.DOMContentLoaded();
    const links = Object.fromEntries(nav.children.map(link => [link.lang, link]));
    assert.equal(links[lang]["aria-current"], "page");
    assert.equal(links.en.textContent, "English");
    assert.equal(links.ja.textContent, "日本語");
    return {
        links,
        moveTo(hash) {
            window.location.href = new URL(hash, href).href;
            events.hashchange();
        },
    };
}

test("preview links follow the active section and retain the query", () => {
    const page = openPage("en", "https://example.org/en/previews/PR123/tutorial/?theme=light#Tutorial", "..");
    const other = "https://example.org/ja/previews/PR123/tutorial/?theme=light";
    assert.equal(page.links.ja.href, other + "#tutorial");
    page.moveTo("#Nested-section");
    assert.equal(page.links.ja.href, other + "#Nested-section");
    page.moveTo("#");
    assert.equal(new URL(page.links.ja.href).hash, "");
});

test("an API link under a localized checkout keeps its exact fragment", () => {
    const url = "file:///work/ja/build/ja/reference/crates.html#RustCall.write_bindings_to_file";
    const { links } = openPage("ja", url, "..");
    assert.equal(links.ja.href, url);
    assert.equal(links.en.href, url.replace("build/ja", "build/en"));
});

test("a Japanese heading links to the historical English anchor", () => {
    const { links } = openPage("ja", "https://example.org/ja/v1.2/internals/#Contract-loading-and-state-decisions", "..");
    assert.equal(links.en.href, "https://example.org/en/v1.2/internals/#Contract,-loading-and-state-decisions");
});

test("Troubleshooting has a different alias on its own page only", () => {
    const base = "https://example.org/RustCall.jl/";
    const section = openPage("en", base + "en/stable/crate_bindings.html#Troubleshooting");
    assert.equal(section.links.ja.href, base + "ja/stable/crate_bindings.html#Troubleshooting");
    const title = openPage("en", base + "en/stable/troubleshooting.html#Troubleshooting");
    assert.equal(title.links.ja.href, base + "ja/stable/troubleshooting.html#troubleshooting");
});
