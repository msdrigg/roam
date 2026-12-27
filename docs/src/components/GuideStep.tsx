import type { PropsWithChildren } from "react";
import useBaseUrl from "@docusaurus/useBaseUrl";

type Visual =
    | { screen: "network"; example: string; ip: string; gateway: string }
    | { screen: "settings" | "add" | "behavior" | "touchpad" | "widget"; alt: string };

export default function GuideStep(props: PropsWithChildren<Visual>) {
    const images = useBaseUrl("/img/guides/");
    return (
        <section className="guide-step">
            <div>{props.children}</div>
            {props.screen === "network" ? (
                <figure className="network-example">
                    <figcaption>{props.example}</figcaption>
                    <dl>
                        <div>
                            <dt>{props.ip}</dt>
                            <dd dir="ltr">192.168.1.42</dd>
                        </div>
                        <div>
                            <dt>{props.gateway}</dt>
                            <dd dir="ltr">192.168.1.1</dd>
                        </div>
                    </dl>
                </figure>
            ) : (
                <div className={`guide-shot guide-shot--${props.screen}`} dir="ltr">
                    <img
                        src={`${images}${props.screen === "behavior" ? "settings" : props.screen}.webp`}
                        alt={props.alt}
                        width={props.screen === "widget" ? 1002 : 932}
                        height={props.screen === "widget" ? 474 : 1356}
                        loading="lazy"
                    />
                </div>
            )}
        </section>
    );
}
