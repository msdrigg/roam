import useBaseUrl from "@docusaurus/useBaseUrl";

export default function RoamLinks() {
    const images = useBaseUrl("/img/");
    return (
        <>
            <a href="https://apps.apple.com/app/id6469834197">
                <img className="store-icon" src={images + "app-store.webp"} alt="" width={18} height={18} />
                App Store
            </a>
            <a href="https://github.com/msdrigg/roam">
                <img src={images + "github-mark.png"} alt="" width={18} height={18} />
                GitHub
            </a>
        </>
    );
}
