import Link from "@docusaurus/Link";
import useBaseUrl from "@docusaurus/useBaseUrl";

type Props = {
    headline: string;
    intro: string;
    support: string;
    manual: string;
    issues: string;
    features: string;
    contact: string;
};

export default function Overview({ headline, intro, support, manual, issues, features, contact }: Props) {
    const images = useBaseUrl("/img/optimized/");
    const sources = (format: string) => [384, 640, 960, 1280, 1740]
        .map(width => `${images}remote-${width}.${format} ${width}w`)
        .join(", ");
    const sizes = "(max-width: 620px) calc(100vw - 40px), 580px";
    return (
        <>
            <header className="overview">
                <div>
                    <h1>{headline}</h1>
                    <p>{intro}</p>
                </div>
                <div className="overview-links">
                    <a href="https://apps.apple.com/app/id6469834197">App Store ↗</a>
                    <a href="https://github.com/msdrigg/roam">GitHub ↗</a>
                </div>
                <picture>
                    <source type="image/avif" srcSet={sources("avif")} sizes={sizes} />
                    <img
                        className="overview-preview"
                        src={images + "remote-960.webp"}
                        srcSet={sources("webp")}
                        sizes={sizes}
                        width={2129}
                        height={1072}
                        fetchPriority="high"
                        alt=""
                    />
                </picture>
            </header>
            <section className="support">
                <h2 id="support">{support}</h2>
                <ul>
                    <li><Link to="/manually-add-tv/">{manual}</Link></li>
                    <li><a href="#common-issues">{issues}</a></li>
                    <li><a href="#features">{features}</a></li>
                    <li><a href="mailto:roam@scottdriggers.com">{contact}</a></li>
                </ul>
            </section>
        </>
    );
}
