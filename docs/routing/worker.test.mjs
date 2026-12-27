import assert from "node:assert/strict";
import test from "node:test";
import worker from "./worker.mjs";

const site = "https://scottdriggers.com";
const old = "https://roam.msd3.io";
const route = (url) => worker.fetch(new Request(url), {});

test("preserves old links and queries without redirecting Apple", async () => {
    for (const path of ["/", "/es-419/privacy", "/deep-link/add-device/?name=TV&ip=10.0.0.1"]) {
        const response = await route(old + path);
        assert.equal(response.status, 301);
        assert.equal(response.headers.get("location"), site + "/roam" + path);
    }
    for (const host of [old, site]) {
        const response = await route(host + "/.well-known/apple-app-site-association");
        const { applinks } = await response.json();
        assert.equal(applinks.details[0].components[0]["/"],
            host === old ? "/deep-link/*" : "/roam/deep-link/*");
    }
});

test("keeps the public prefix on canonical redirects", async (t) => {
    const home = await route(site + "/roam?src=app");
    assert.equal(home.headers.get("location"), site + "/roam/?src=app");
    t.mock.method(globalThis, "fetch", async (url) => {
        assert.equal(url, "https://roam-22h.pages.dev/fr/privacy");
        return Response.redirect(url + "/", 301);
    });
    const page = await route(site + "/roam/fr/privacy");
    assert.equal(page.headers.get("location"), site + "/roam/fr/privacy/");
});

test("passes neighboring paths to the personal site", async (t) => {
    t.mock.method(globalThis, "fetch", async (request) => new Response(request.url));
    const response = await route(site + "/roaming");
    assert.equal(await response.text(), site + "/roaming");
});

test("revalidates public assets without forwarding personal headers", async (t) => {
    const etag = '"version"';
    const date = "Tue, 01 Dec 2026 10:00:00 GMT";
    t.mock.method(globalThis, "fetch", async (_, { headers }) => {
        assert.equal(headers.get("If-None-Match"), etag);
        assert.equal(headers.get("If-Modified-Since"), date);
        assert.equal(headers.has("Cookie"), false);
        return new Response(null, { status: 304, headers: { ETag: etag } });
    });
    const result = await worker.fetch(new Request(site + "/roam/fr/img/guides/add.webp", {
        headers: { "If-None-Match": etag, "If-Modified-Since": date, Cookie: "test=1" },
    }), {});
    assert.equal(result.status, 304);
    assert.equal(result.headers.get("ETag"), etag);
    assert.match(result.headers.get("Cache-Control"), /max-age=14400/);
});

test("only gives immutable caching to fingerprinted assets", async (t) => {
    t.mock.method(globalThis, "fetch", async () => new Response("asset"));
    for (const path of ["assets/js/main.12abcdef.js", "es/assets/css/styles.01234567.css"]) {
        const result = await route(site + "/roam/" + path);
        assert.match(result.headers.get("Cache-Control"), /max-age=31536000, immutable/);
        assert.equal(await result.text(), "asset");
    }
    assert.match((await route(site + "/roam/img/optimized/remote-640.avif")).headers.get("Cache-Control"), /max-age=14400/);
    for (const path of ["", "assets/js/runtime.js", "privacy/", "deep-link/add-device/?name=TV"]) {
        assert.equal((await route(site + "/roam/" + path)).headers.has("Cache-Control"), false);
    }
});

test("leaves missing assets and HTML fallback responses alone", async (t) => {
    t.mock.method(globalThis, "fetch", async url => new Response("missing", {
        status: url.endsWith("404.png") ? 404 : 200,
        headers: { "Content-Type": "text/html", "Cache-Control": "no-store" },
    }));
    for (const name of ["404.png", "fallback.webp"]) {
        const result = await route(site + "/roam/img/" + name);
        assert.equal(result.headers.get("Cache-Control"), "no-store");
    }
});
