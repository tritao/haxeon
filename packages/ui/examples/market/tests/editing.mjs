import {createRequire} from "node:module";
import {resolve} from "node:path";

const require = process.env.PLAYWRIGHT_ROOT
    ? createRequire(resolve(process.env.PLAYWRIGHT_ROOT, "package.json"))
    : createRequire(import.meta.url);
const playwright = require("playwright");
const url = process.argv[2] ?? "http://127.0.0.1:8792/";
const engines = process.argv.slice(3);
const label = "Search products or SKU";
const projected = `input[aria-label="${label}"]:not([aria-hidden="true"])`;

async function search(page, initial) {
    await page.goto(url);
    await page.locator(projected).waitFor();
    const bounds = await page.locator(projected).boundingBox();
    await page.mouse.click(bounds.x + 12, bounds.y + bounds.height / 2);
    await page.waitForFunction(label => document.activeElement?.getAttribute("aria-label") === label, label);
    if (initial) {
        await page.keyboard.type(initial);
        await expectQuery(page, initial);
    }
}

async function expectQuery(page, expected) {
    try {
        await page.waitForFunction(({projected, expected}) => document.querySelector(projected)?.value === expected,
            {projected, expected}, {timeout: 3000});
    } catch (error) {
        const actual = await page.locator(projected).inputValue();
        throw new Error(`Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`, {cause: error});
    }
}

async function compose(page, engine) {
    if (engine === "chromium") {
        const cdp = await page.context().newCDPSession(page);
        try {
            await cdp.send("Input.imeSetComposition", {text: "Bloo", selectionStart: 4, selectionEnd: 4});
            await expectQuery(page, "Bloo");
            await cdp.send("Input.imeSetComposition", {text: "Blood", selectionStart: 5, selectionEnd: 5});
            await expectQuery(page, "Blood");
            await cdp.send("Input.insertText", {text: "Blood orange"});
        } finally {
            await cdp.detach();
        }
    } else {
        // Playwright exposes native IME commands through Chromium CDP only.
        // Exercise the DOM composition event route on the other engines.
        await page.evaluate(() => {
            const editor = document.activeElement;
            for (const [type, data] of [["compositionstart", ""], ["compositionupdate", "Bloo"],
                ["compositionupdate", "Blood"], ["compositionend", "Blood orange"]]) {
                editor.dispatchEvent(new CompositionEvent(type, {data, bubbles: true}));
            }
        });
    }
    await expectQuery(page, "Blood orange");
    await page.keyboard.type("s");
    await expectQuery(page, "Blood oranges");
}

async function seedClipboard(page, context, engine) {
    if (engine === "chromium")
        await context.grantPermissions(["clipboard-read", "clipboard-write"]);
    await page.evaluate(() => {
        const button = document.createElement("button");
        button.textContent = "Seed clipboard";
        button.style.cssText = "position:fixed;z-index:2147483647;inset:0 auto auto 0";
        button.addEventListener("mousedown", event => event.preventDefault());
        button.addEventListener("click", async () => {
            await navigator.clipboard.writeText("000001");
            button.remove();
        });
        document.body.append(button);
    });
    const button = page.getByRole("button", {name: "Seed clipboard"});
    await button.click();
    await button.waitFor({state: "detached", timeout: 3000});
}

for (const engine of engines.length ? engines : ["chromium", "firefox", "webkit"]) {
    const options = engine === "chromium" ? {
        channel: process.env.CHROME_CHANNEL ?? "chrome",
        args: ["--use-angle=swiftshader", "--enable-unsafe-swiftshader"],
    } : {};
    let browser;
    try {
        browser = await playwright[engine].launch(options);
        const context = await browser.newContext({viewport: {width: 1280, height: 800}});
        const page = await context.newPage();
        const scenarios = {
            "caret then type": async () => {
                await search(page, "Blod orange");
                await page.keyboard.press("Home");
                for (let i = 0; i < 3; i++) await page.keyboard.press("ArrowRight");
                await page.keyboard.type("o");
                await expectQuery(page, "Blood orange");
            },
            "selection replacement": async () => {
                await search(page, "Blood orange");
                await page.keyboard.press("ControlOrMeta+a");
                await page.keyboard.type("000001");
                await expectQuery(page, "000001");
            },
            "insert a text block": async () => {
                await search(page, "Blood orange");
                await page.keyboard.press("ControlOrMeta+a");
                await page.keyboard.insertText("000001");
                await expectQuery(page, "000001");
            },
            "composition": async () => {
                await search(page);
                await compose(page, engine);
            },
        };
        scenarios["clipboard paste"] = async () => {
            await search(page, "Blood orange");
            await seedClipboard(page, context, engine);
            await page.keyboard.press("ControlOrMeta+a");
            await page.keyboard.press("ControlOrMeta+v");
            await expectQuery(page, "000001");
        };
        for (const [name, run] of Object.entries(scenarios)) {
            try {
                await run();
                console.log(`${engine}: ${name} passed`);
            } catch (error) {
                console.error(`${engine}: ${name}: ${error.message}`);
                process.exitCode = 1;
            }
        }
    } catch (error) {
        console.error(`${engine}: ${error.message}`);
        process.exitCode = 1;
    } finally {
        await browser?.close();
    }
}
