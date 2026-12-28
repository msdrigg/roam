# Routing

This Worker keeps `roam.msd3.io` working. It redirects old links to
https://scottdriggers.com/roam/ and serves the Apple association file on both
domains. Keep the old domain active for installed apps.

It does not serve the pages. Deploy it from this directory with
`npx wrangler deploy --config wrangler.jsonc`.
