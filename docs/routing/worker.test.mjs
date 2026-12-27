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
