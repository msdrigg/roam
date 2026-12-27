import Link from "@docusaurus/Link";
import Translate from "@docusaurus/Translate";
import { useLocation } from "@docusaurus/router";
import useBaseUrl from "@docusaurus/useBaseUrl";
import type { Props } from "@theme/MDXContent";
import MDXContent from "@theme-original/MDXContent";

export default function GuideContent(props: Props) {
    const { pathname } = useLocation();
    const home = useBaseUrl("/");
    return (
        <>
            {pathname !== home && (
                <Link className="back-link" to="/">
                    <Translate id="roam.back">Back</Translate>
                </Link>
            )}
            <MDXContent {...props} />
        </>
    );
}
