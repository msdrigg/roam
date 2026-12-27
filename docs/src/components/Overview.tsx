import Link from "@docusaurus/Link";
import useBaseUrl from "@docusaurus/useBaseUrl";

type Props = {
    intro: string;
    support: string;
    manual: string;
    issues: string;
    features: string;
    contact: string;
};

export default function Overview({ intro, support, manual, issues, features, contact }: Props) {
    return (
        <>
            <div className="overview">
                <div>
                    <h1>Roam<span>.</span></h1>
                    <p>{intro}</p>
                    <a href="https://apps.apple.com/app/id6469834197">App Store ↗</a>
                </div>
                <img src={useBaseUrl("/img/screenshots.png")} width="2129" height="1072" alt="" />
            </div>
            <section className="support">
                <h2 id="support">{support}</h2>
                <ul>
                    <li><Link to="/manually-add-tv/">{manual}</Link></li>
                    <li><a href="#common-issues">{issues}</a></li>
                    <li><a href="#features">{features}</a></li>
                    <li><a href="mailto:roam-support@msd3.io">{contact}</a></li>
                </ul>
            </section>
        </>
    );
}
