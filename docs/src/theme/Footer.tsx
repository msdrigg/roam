import useBaseUrl from "@docusaurus/useBaseUrl";

export default function Footer() {
    const images = useBaseUrl("/img/");
    return (
        <footer className="footer">
            <span>© {new Date().getFullYear()} Scott Driggers</span>
            <nav>
                <a href="https://scottdriggers.com/">
                    <img src={images + "scott-avatar.png"} alt="" width={20} height={20} />
                    Scott Driggers
                </a>
                <a href="https://github.com/msdrigg/roam">
                    <img src={images + "github-mark.png"} alt="" width={18} height={18} />
                    GitHub
                </a>
                <a href="https://discord.gg/FqaTNRccbG">
                    <img src={images + "discord-mark.svg"} alt="" width={18} height={18} />
                    Discord
                </a>
            </nav>
        </footer>
    );
}
