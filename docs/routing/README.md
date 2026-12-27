The Roam Pages project builds `docs/` from main. The Worker mounts that
output at https://scottdriggers.com/roam/ without rebuilding the personal
site. It redirects the old host and serves the Apple association file on both
domains. Keep the old domain active for installed apps.

Only routing changes require a separate deploy. From this directory run
`npx wrangler deploy --config wrangler.jsonc`. For a staged rollout, set
`--var PAGES_HOST:<deployment>.roam-22h.pages.dev`
until the production Pages deployment is live, then deploy without the override.
