import useBaseUrl from "@docusaurus/useBaseUrl";
import RoamLinks from "../components/RoamLinks";

export default function Footer() {
    const images = useBaseUrl("/img/");
    return (
        <footer className="footer">
            <span>© {new Date().getFullYear()} Scott Driggers</span>
            <nav>
                <a href="https://scottdriggers.com/">
                    <img src={images + "optimized/scott.webp"} alt="" width={20} height={20} loading="lazy" />
                    Scott Driggers
                </a>
                <RoamLinks />
                <a href="https://discord.gg/FqaTNRccbG">
                    <img src={images + "discord-mark.svg"} alt="" width={18} height={18} />
                    Discord
                </a>
            </nav>
        </footer>
    );
}
