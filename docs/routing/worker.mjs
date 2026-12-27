const site = "https://scottdriggers.com/roam";
const association = "/.well-known/apple-app-site-association";

export default {
    async fetch(request, env) {
        const url = new URL(request.url);
        const legacy = url.hostname === "roam.msd3.io";
        if (url.pathname === association) {
            // Apple fetches this directly from each host and rejects redirects.
            return Response.json({
                applinks: {
                    details: [{
                        appIDs: ["2865NTZ7H3.com.msdrigg.roam"],
                        components: [{ "/": legacy ? "/deep-link/*" : "/roam/deep-link/*" }],
                    }],
                },
                appclips: { apps: ["2865NTZ7H3.com.msdrigg.roam.Clip"] },
            });
        }
        if (legacy) {
            return Response.redirect(site + url.pathname + url.search, 301);
        }
        if (url.pathname === "/roam") {
            return Response.redirect(site + "/" + url.search, 301);
        }

        // The wildcard also matches query strings on /roam and unrelated paths like /roaming.
        if (!url.pathname.startsWith("/roam/")) {
            return fetch(request);
        }

        // Pages publishes each locale at the root of the Roam project.
        const path = url.pathname.slice("/roam".length);
        const upstream = "https://" + (env.PAGES_HOST || "roam-22h.pages.dev");
        const headers = new Headers();
        for (const name of ["If-None-Match", "If-Modified-Since"]) {
            const value = request.headers.get(name);
            if (value) headers.set(name, value);
        }
        const response = await fetch(upstream + path + url.search, {
            method: request.method,
            redirect: "manual",
            headers,
        });
        const location = response.headers.get("Location");
        if (location) {
            const target = new URL(location, upstream + path);
            if (target.origin === upstream) {
                return Response.redirect(site + target.pathname + target.search, response.status);
            }
        }
        if ((response.status === 200 || response.status === 304) &&
            !response.headers.get("Content-Type")?.startsWith("text/html")) {
            const versioned = /\/assets\/(js|css)\/[^/]+\.[a-f0-9]{8,}\.(js|css)$/.test(path);
            const image = /\/img\/.+\.(avif|webp|png|svg|ico)$/.test(path);
            if (versioned || image) {
                const asset = new Response(response.body, response);
                asset.headers.set("Cache-Control", versioned
                    ? "public, max-age=31536000, immutable"
                    : "public, max-age=14400, must-revalidate");
                return asset;
            }
        }
        return response;
    },
};
