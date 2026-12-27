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
    const images = useBaseUrl("/img/");
    return (
        <>
            <header className="overview">
                <h1>{headline}</h1>
                <p>{intro}</p>
                <div className="overview-links">
                    <a href="https://apps.apple.com/app/id6469834197">
                        <svg aria-hidden="true" width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                            <path d="M12 3v12m-5-5 5 5 5-5M4 15v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4" />
                        </svg>
                        App Store
                    </a>
                    <a href="https://github.com/msdrigg/roam">
                        <img src={images + "github-mark.png"} width="18" height="18" alt="" />
                        GitHub
                    </a>
                </div>
                <img className="overview-preview" src={images + "screenshots.png"} width="2129" height="1072" alt="" />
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
