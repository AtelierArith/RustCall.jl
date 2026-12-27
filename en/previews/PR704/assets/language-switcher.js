// Most headings and all API anchors use the same ID in both languages.
// Preserve the historical IDs in links to the few translated exceptions.
document.addEventListener("DOMContentLoaded", () => {
    const article = document.getElementById("documenter-page");
    if (!article) return;

    // Scope aliases to the page. Other chapters also have #Troubleshooting.
    const root = new URL(window.documenterBaseURL + "/", window.location.href);
    const page = window.location.pathname.slice(root.pathname.length)
        .replace(/(^|\/)index\.html$|\.html$|\/$/, "");
    const alias = {
        "": { en: "RustCall.jl", ja: "home" },
        tutorial: { en: "Tutorial", ja: "tutorial" },
        troubleshooting: { en: "Troubleshooting", ja: "troubleshooting" },
        struct_mapping: { en: "Bounds,-Self,-and-borrowed-siblings", ja: "Bounds-Self-and-borrowed-siblings" },
        internals: { en: "Contract,-loading-and-state-decisions", ja: "Contract-loading-and-state-decisions" },
        syn: { en: "The-roles-of-syn,-quote-and-proc-macro2", ja: "The-roles-of-syn-quote-and-proc-macro2" },
    }[page];
    const current = document.documentElement.lang;
    const nav = document.createElement("nav");
    nav.setAttribute("aria-label", current === "ja" ? "言語" : "Language");
    for (const [lang, label] of [["en", "English"], ["ja", "日本語"]]) {
        const link = document.createElement("a");
        link.lang = link.hreflang = lang;
        link.className = "language-" + lang;
        link.textContent = label;
        if (lang === current) link.setAttribute("aria-current", "page");
        if (nav.childElementCount) nav.append(" / ");
        nav.append(link);
    }

    function updateLinks() {
        const url = new URL(window.location.href);
        const parts = url.pathname.split("/");
        // A local checkout can itself be under a directory named "en" or "ja".
        const index = parts.lastIndexOf(current);
        if (index === -1) return;
        const translate = alias && "#" + alias[current] === url.hash;
        for (const link of nav.children) {
            parts[index] = link.lang;
            url.pathname = parts.join("/");
            if (translate) url.hash = alias[link.lang];
            link.href = url.href;
        }
    }
    updateLinks();
    window.addEventListener("hashchange", updateLinks);
    article.prepend(nav);
});
