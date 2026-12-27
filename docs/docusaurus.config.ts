import { themes as prismThemes } from "prism-react-renderer";
import type { Config } from "@docusaurus/types";
import type * as Preset from "@docusaurus/preset-classic";

const config: Config = {
    title: "Roam for Roku and Apple TV",
    tagline: "A free remote for Roku and Apple TV",
    favicon: "img/favicon.ico",

    url: "https://scottdriggers.com",
    baseUrl: "/roam/",
    trailingSlash: true,
    future: {
        faster: {
            rspackBundler: true,
            rspackPersistentCache: true,
            swcJsLoader: true,
            swcJsMinimizer: true,
            mdxCrossCompilerCache: true,
        },
    },

    onBrokenLinks: "throw",
    markdown: { hooks: { onBrokenMarkdownLinks: "warn" } },

    i18n: {
        defaultLocale: "en",
        locales: [
            "en",
            "ar",
            "de",
            "es",
            "es-419",
            "fil",
            "fr",
            "fr-CA",
            "it",
            "pa",
            "pt-BR",
            "pt-PT",
            "vi",
            "zh-Hans",
        ],
    },

    presets: [
        [
            "classic",
            {
                docs: false,
                blog: false,

                theme: {
                    customCss: "./src/css/custom.css",
                },
            } satisfies Preset.Options,
        ],
    ],

    themeConfig: {
        image: "img/screenshots.png",
        colorMode: { defaultMode: "dark", disableSwitch: true, respectPrefersColorScheme: false },
        navbar: {
            title: "Roam",
            logo: {
                alt: "Roam App Icon",
                src: "img/optimized/roam.webp",
                width: 32,
                height: 32,
                style: {
                    borderRadius: "20%",
                },
            },
            items: [{ type: "localeDropdown", position: "right" }],
        },
        prism: {
            theme: prismThemes.github,
            darkTheme: prismThemes.dracula,
        },
    } satisfies Preset.ThemeConfig,
};

export default config;
