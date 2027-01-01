// The colors and scenes of Unbound's artifacts. paint.mjs drew the pictures in paintings/, and picture() hands one out.
import fs from "node:fs"

// Each tone holds the accent for text (4.5:1 or better on its page) and the pigments, lit by day and by night.
// sky, glow: the air. far, mid, near: the land, back to front. sun: the one bright thing. water: lakes and sea.
export const TONES = {
  clay:  { deep: "#6a2c19", say: "terracotta dusk; people, plans, launches, anything warm",
    day:   { acc: "#a73f1a", bg: "#f9f8f5", band: "#f1ece3", sky: "#efc6a0", glow: "#e58a4e", far: "#c99a83", mid: "#8d8a68", near: "#3f5a41", sun: "#d8693f", water: "#7f9a97" },
    night: { acc: "#ed906a", bg: "#1a1512", band: "#251d18", sky: "#462c23", glow: "#89381c", far: "#774d4a", mid: "#4d6a57", near: "#264534", sun: "#c9774f", water: "#375960" } },
  sage:  { deep: "#24432f", say: "green morning; health, home, nature, calm guides",
    day:   { acc: "#3b6b43", bg: "#f8f9f5", band: "#ebefe5", sky: "#d7e0cd", glow: "#c9cf9c", far: "#a9bda5", mid: "#6f8f6e", near: "#355641", sun: "#dc9a63", water: "#7b9d98" },
    night: { acc: "#9fcb98", bg: "#131814", band: "#1c241d", sky: "#243228", glow: "#44532c", far: "#435c4d", mid: "#396247", near: "#1d3d2a", sun: "#c1834a", water: "#2f5658" } },
  lake:  { deep: "#143a4e", say: "blue water; engineering, data, research, travel by sea",
    day:   { acc: "#1f5f80", bg: "#f7f9f9", band: "#e8eef0", sky: "#cfdfe4", glow: "#efcfae", far: "#a3bac2", mid: "#668a94", near: "#2f525f", sun: "#dc8558", water: "#5f8b9c" },
    night: { acc: "#8cc4dd", bg: "#12181b", band: "#1a2327", sky: "#1d303a", glow: "#533a2b", far: "#3a5866", mid: "#315b6c", near: "#183846", sun: "#c1714a", water: "#2a6076" } },
  dusk:  { deep: "#47284a", say: "plum evening; music, film, books, night, reflection",
    day:   { acc: "#7a3f6b", bg: "#f9f7f8", band: "#f0eaee", sky: "#e2cbd3", glow: "#eba98a", far: "#bda0b4", mid: "#8a7294", near: "#4a4262", sun: "#de7a5b", water: "#8d8cab" },
    night: { acc: "#dba3cc", bg: "#19151a", band: "#241d26", sky: "#35263a", glow: "#78393c", far: "#634d6a", mid: "#4d416a", near: "#2c2848", sun: "#c6775f", water: "#41466e" } },
  ochre: { deep: "#50370f", say: "wheat and sand; money, food, history, deserts, harvest",
    day:   { acc: "#85560c", bg: "#faf8f3", band: "#f3ecdd", sky: "#f1ddb4", glow: "#e9b862", far: "#dcb98a", mid: "#b98a55", near: "#7a6440", sun: "#d9813a", water: "#8fa394" },
    night: { acc: "#e3b565", bg: "#1a1711", band: "#26201a", sky: "#3a2b12", glow: "#7a4e16", far: "#6f5429", mid: "#664722", near: "#382e18", sun: "#ce8d44", water: "#3e554c" } },
  slate: { deep: "#2b3646", say: "overcast; law, security, incidents, sober reports",
    day:   { acc: "#4a5568", bg: "#f8f8f8", band: "#ecedef", sky: "#d9dce1", glow: "#d3cbc4", far: "#b0b6c0", mid: "#7f8894", near: "#46505c", sun: "#c98b6d", water: "#7c8c9b" },
    night: { acc: "#b3bfd0", bg: "#15171a", band: "#1f2226", sky: "#282b31", glow: "#3e3631", far: "#474f5c", mid: "#3e4a58", near: "#242d38", sun: "#af7255", water: "#344758" } },
}

// Pigments that keep their color in every tone, for the things a page draws: a red door, a blue jar.
export const PIGMENTS = {
  rust: ["#b8492c", "#c4664a"], wheat: ["#d9a441", "#c9963f"], moss: ["#5f7f4a", "#6f8f5a"], tide: ["#3f7a94", "#4f8aa3"],
  plum: ["#84516f", "#99688a"], stone: ["#8c8a83", "#77766f"], snow: ["#fffdf8", "#d9d3c7"], soot: ["#3b3834", "#26241f"],
}

export const SCENES = {
  hills: "rolling hills and a sun", mountains: "high ridges to climb", lake: "still water under hills", sea: "open water and a low sun",
  forest: "rows of pines", desert: "long dunes", meadow: "grass and wildflowers",
  city: "a quiet skyline", clouds: "big soft clouds", stars: "a night sky over hills", rain: "rain over hills",
}

export function hash(text) {
  let h = 2166136261
  for (const c of String(text)) h = Math.imul(h ^ c.codePointAt(0), 16777619)
  return h >>> 0
}

// A finished painting as a small SVG file. Drawing the washes live takes a phone about a second, a picture takes none.
// The seed mirrors and crops it, so two pages with the same scene still differ.
export function picture({ scene, tone, mode, seed }) {
  const pick = hash(seed), wide = 1440 - (pick >>> 3) % 320, from = ((pick >>> 11) % 100) / 100 * (1440 - wide)
  const data = fs.readFileSync(new URL(`./paintings/${scene}-${tone}-${mode}.webp`, import.meta.url)).toString("base64")
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${Math.round(from)} 0 ${wide} 788" preserveAspectRatio="xMidYMid slice"><image width="1440" height="788"${pick % 2 ? ` transform="matrix(-1 0 0 1 1440 0)"` : ""} href="data:image/webp;base64,${data}"/></svg>`
}
