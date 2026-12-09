#!/usr/bin/env node
/**
 * Patch pi-tui to recognise anchor lines emitted by tmux-osc-wrap.py.
 *
 * The relay intercepts OSC 1337 image sequences and writes a token line
 *   \x1b[2m[[img:<name>:<rows>]]\x1b[0m\r
 * instead of the bytes, because the browser side of this stack draws the picture
 * from the token. pi-tui does not know about that token: it treats the line as
 * an ordinary text row and never reserves the rows the picture needs, which is
 * why the image sits on top of the rows below the token and why the pane
 * drifts on redraw (the relay used to insert the blank rows, but that shifted
 * the grid past pi-tui's own cursor bookkeeping).
 *
 * Two functions are patched:
 *   - isImageLine  (terminal-image.js) returns true for anchor lines, so the
 *     layout code treats them like image lines and pi-tui's own rendering path
 *     reserves the rows;
 *   - extractKittyImageRows (tui-main-screen.js) returns the row count from the
 *     token (which carries it as the last numeric field), so the reservation
 *     is the right size.
 *
 * Everything else -- getImageLineExtent, getMaxKittyImageRows, deleteChangedKittyImages --
 * is a no-op for anchor lines because the token carries no kitty sequence:
 * getImageLineExtent returns undefined, getMaxKittyImageRows reads only kitty
 * metadata, and deleteChangedKittyImages only tracks kitty image ids.
 *
 * Idempotent: a marker comment is written into the patched file and checked on
 * the way in.
 */
const fs = require("fs");
const path = require("path");

const release = process.argv[2];
if (!release) {
    console.error("usage: patch-pi-tui.js <pi-tui-dist-dir>");
    process.exit(1);
}
const distDir = release;

const MARKER = "// slopyphus: anchor-line patch";

const terminalImagePath = path.join(distDir, "terminal-image.js");
const mainScreenPath = path.join(distDir, "tui-main-screen.js");

for (const f of [terminalImagePath, mainScreenPath]) {
    if (!fs.existsSync(f)) {
        console.error(`pi-tui: not found: ${f}`);
        process.exit(1);
    }
}

// --- isImageLine ---
let ti = fs.readFileSync(terminalImagePath, "utf8");
if (!ti.includes(MARKER)) {
    // Original: return line.includes(KITTY_PREFIX) || line.includes(ITERM2_PREFIX);
    const needle = "return line.includes(KITTY_PREFIX) || line.includes(ITERM2_PREFIX);";
    if (!ti.includes(needle)) {
        console.error("pi-tui: could not find isImageLine needle; is the file a different version?");
        process.exit(1);
    }
    const replacement =
        "// slopyphus: anchor-line patch: a token line is an image line.\n" +
        "    // [[img:<name>:<rows>]] carries its own row count as the last numeric field.\n" +
        "    return line.includes(KITTY_PREFIX) || line.includes(ITERM2_PREFIX) || /\\[\\[img:[^:]+:\\d+\\]\\]/.test(line);";
    ti = ti.replace(needle, replacement);
    fs.writeFileSync(terminalImagePath, ti);
    console.log("pi-tui: patched isImageLine to recognise [[img:...]] anchor tokens");
} else {
    console.log("pi-tui: isImageLine already patched");
}

// --- extractKittyImageRows ---
let ms = fs.readFileSync(mainScreenPath, "utf8");
if (!ms.includes("// slopyphus: anchor-line patch")) {
    const needle = "function extractKittyImageRows(line) {\n    return parseKittyImageHeader(line)?.rows ?? 1;\n}";
    if (!ms.includes(needle)) {
        console.error("pi-tui: could not find extractKittyImageRows needle; is the file a different version?");
        process.exit(1);
    }
    const replacement =
        "function extractKittyImageRows(line) {\n" +
        "    // slopyphus: anchor-line patch: [[img:<name>:<rows>]] carries its row count.\n" +
        "    const anchor = /\\[\\[img:[^:]+:(\\d+)\\]\\]/.exec(line);\n" +
        "    if (anchor)\n" +
        "        return Number.parseInt(anchor[1], 10);\n" +
        "    return parseKittyImageHeader(line)?.rows ?? 1;\n" +
        "}";
    ms = ms.replace(needle, replacement);
    fs.writeFileSync(mainScreenPath, ms);
    console.log("pi-tui: patched extractKittyImageRows to read the row count from [[img:...]] tokens");
} else {
    console.log("pi-tui: extractKittyImageRows already patched");
}
