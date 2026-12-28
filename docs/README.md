# Roam docs

Content for https://scottdriggers.com/roam/. The site itself is built by
[scottdriggers-web](https://github.com/msdrigg/scottdriggers-web), which reads
this directory.

| Path | Holds |
| --- | --- |
| `pages/en/` | English pages. Each file is one URL, and these define the site. |
| `pages/<language>/` | Translations. A missing page falls back to English. |
| `labels.json` | Interface text around the pages |
| `img/` | Images, served from `/roam/img/` |
| `translations.json` | What `scripts/localize-auto.py` last translated |

Pages are MDX without imports. `Overview`, `GuideStep`, `AutoClicker`, `TipGrid`
and `Include` come from the site. Link to other pages as `/privacy`, and the
site adds the prefix and the language.

To preview, check out `scottdriggers-web` beside this repository and run
`bun run dev` there. It uses these files directly.

The backend's AI responder also reads `pages/en/`, and `scripts/sync-metadata.py`
sends `pages/*/changes` and `pages/*/description` to App Store Connect.
