import { mkdir } from "node:fs/promises";
import sharp from "sharp";

const output = "static/img/optimized";
await mkdir(output, { recursive: true });

// The navbar and footer icons are at most 32 and 20 CSS pixels, respectively.
for (const [name, source, width] of [["roam", "roam-icon", 96], ["scott", "scott-avatar", 60]]) {
    await sharp(`static/img/${source}.png`)
        .resize(width)
        .webp({ quality: 90 })
        .toFile(`${output}/${name}.webp`);
}

for (const width of [384, 640, 960, 1280, 1740]) {
    const preview = sharp("static/img/screenshots.png").resize(width);
    await Promise.all([
        preview.clone().avif({ quality: 65, effort: 3 }).toFile(`${output}/remote-${width}.avif`),
        preview.clone().webp({ quality: 88 }).toFile(`${output}/remote-${width}.webp`),
    ]);
}
