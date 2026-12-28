const site = "https://scottdriggers.com/roam";
const association = "/.well-known/apple-app-site-association";

export default {
    async fetch(request) {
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
        // A removed route can keep matching for minutes after a deploy.
        return fetch(request);
    },
};
