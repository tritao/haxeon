import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {mkdtemp, readFile, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {setTimeout as delay} from "node:timers/promises";

const url = process.argv[2] ?? "http://127.0.0.1:8792/";
const profile = await mkdtemp(join(tmpdir(), "market-keyboard-"));
const chrome = spawn(process.env.CHROME ?? "google-chrome", [
    "--headless", "--use-angle=swiftshader", "--enable-unsafe-swiftshader",
    "--no-first-run", "--remote-debugging-port=0", "--user-data-dir=" + profile, "about:blank"
], {stdio: "ignore"});
const closed = new Promise((resolve, reject) => {
    chrome.once("exit", resolve);
    chrome.once("error", reject);
});
let socket;

async function waitFor(check, description) {
    for (let attempt = 0; attempt < 200; attempt++) {
        const result = await check();
        if (result) return result;
        await delay(25);
    }
    assert.fail(description);
}

try {
    const port = await waitFor(async () => {
        const address = await readFile(join(profile, "DevToolsActivePort"), "utf8").catch(() => "");
        return address.split("\n")[0];
    }, "Chrome did not start");
    const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
    socket = new WebSocket(version.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => {
        socket.addEventListener("open", resolve, {once: true});
        socket.addEventListener("error", reject, {once: true});
    });
    let nextId = 0;
    let activeTarget;
    let sessionId;
    const pending = new Map();
    const requests = new Map();
    const loadErrors = [];
    socket.addEventListener("message", event => {
        const response = JSON.parse(event.data);
        pending.get(response.id)?.(response);
        if (response.sessionId !== sessionId) return;
        const info = response.params;
        if (response.method === "Network.requestWillBeSent") requests.set(info.requestId, info.request.url);
        if (response.method === "Network.loadingFailed")
            loadErrors.push([requests.get(info.requestId), info.errorText]);
    });
    function call(method, params = {}, browser = false) {
        return new Promise((resolve, reject) => {
            const id = ++nextId;
            const timeout = setTimeout(() => {
                pending.delete(id);
                reject(new Error(`Timed out calling ${method}`));
            }, 5000);
            pending.set(id, response => {
                clearTimeout(timeout);
                pending.delete(id);
                if (response.error) reject(new Error(response.error.message));
                else resolve(response.result);
            });
            socket.send(JSON.stringify({id, method, params, sessionId: browser ? undefined : sessionId}));
        });
    }
    async function freshPage() {
        const previous = activeTarget;
        const {targetId} = await call("Target.createTarget", {url: "about:blank"}, true);
        const attached = await call("Target.attachToTarget", {targetId, flatten: true}, true);
        activeTarget = targetId;
        sessionId = attached.sessionId;
        if (previous) await call("Target.closeTarget", {targetId: previous}, true);
        requests.clear();
        loadErrors.length = 0;
        await call("Network.enable");
        await call("Network.setCacheDisabled", {cacheDisabled: true});
        await call("Emulation.setDeviceMetricsOverride", {width: 1280, height: 800, deviceScaleFactor: 1, mobile: false});
    }
    async function evaluate(expression) {
        const {result, exceptionDetails} = await call("Runtime.evaluate", {expression, returnByValue: true});
        assert.equal(exceptionDetails, undefined, expression);
        return result.value;
    }
    const label = "Search products or SKU";
    const field = `document.querySelector('input[aria-label="${label}"]:not([aria-hidden="true"])')`;
    const focused = () => evaluate("document.activeElement?.getAttribute('aria-label')");
    const ax = async () => (await call("Accessibility.getFullAXTree")).nodes.filter(node => !node.ignored);
    const hasName = (nodes, name) => nodes.some(node => node.name?.value === name);
    async function key(key, code, windowsVirtualKeyCode, text, modifiers = 0) {
        const event = {key, code, windowsVirtualKeyCode, modifiers};
        await call("Input.dispatchKeyEvent", {type: "keyDown", ...event, text, unmodifiedText: text});
        await call("Input.dispatchKeyEvent", {type: "keyUp", ...event});
    }
    const tab = (reverse = false) => key("Tab", "Tab", 9, undefined, reverse ? 8 : 0);
    const enter = () => key("Enter", "Enter", 13, "\r");
    async function type(query, gap) {
        for (const [index, character] of Array.from(query).entries()) {
            if (index && gap) await delay(gap);
            const upper = character.toUpperCase();
            const code = character === " " ? "Space" : /\d/.test(character) ? "Digit" + character : "Key" + upper;
            await key(character, code, upper.charCodeAt(0), character);
        }
    }
    async function open() {
        // Isolate keyboard scenarios from requests and input state in the previous page.
        await freshPage();
        const {loaderId, errorText} = await call("Page.navigate", {url});
        assert.equal(errorText, undefined, "Market navigation failed");
        try {
            await waitFor(async () => {
                const {frameTree} = await call("Page.getFrameTree");
                if (frameTree.frame.loaderId !== loaderId) return false;
                return evaluate(`${field} && document.querySelector('#status').hidden`);
            }, "Market did not load");
        } catch (error) {
            console.error(await evaluate(`({
                state: document.documentElement.dataset.haxeonApp,
                status: document.querySelector('#status')?.textContent,
                search: !!${field}
            })`), loadErrors);
            throw error;
        }
    }
    async function clickSearch() {
        const point = await evaluate(`(() => {
            const bounds = ${field}.getBoundingClientRect();
            return {x: bounds.x + 12, y: bounds.y + bounds.height / 2};
        })()`);
        for (const type of ["mousePressed", "mouseReleased"])
            await call("Input.dispatchMouseEvent", {type, ...point, button: "left", clickCount: 1});
    }
    async function tabTo(name) {
        for (let step = 0; step < 30; step++) {
            if (await focused() === name) return;
            await tab();
            // The application projects keyboard focus at the next frame.
            await delay(35);
        }
        assert.fail(`Tab did not reach ${name}`);
    }

    await freshPage();
    const diagnosticsUrl = new URL(url);
    diagnosticsUrl.searchParams.set("frameStats", "1");
    const stats = () => evaluate("window.marketFrameStats");
    await call("Page.navigate", {url: diagnosticsUrl.href});
    await waitFor(async () => (await stats())?.presentations > 0, "Market did not present a tracked frame");
    await delay(250);
    const idle = await stats();
    await delay(350);
    assert.deepEqual(await stats(), idle, "The idle browser guest kept ticking or drawing");
    await call("Input.dispatchMouseEvent", {type: "mouseMoved", x: 500, y: 420});
    await call("Input.dispatchMouseEvent", {type: "mouseWheel", x: 500, y: 420, deltaX: 0, deltaY: 672});
    await waitFor(async () => {
        const nodes = await ax();
        return hasName(nodes, "Add #000012") && !hasName(nodes, "Add #000001");
    }, "Wheel input did not scroll the sleeping catalog");
    assert((await stats()).submissions > idle.submissions, "Wheel input did not submit a frame");
    const beforeResize = (await stats()).presentations;
    await call("Emulation.setDeviceMetricsOverride", {width: 900, height: 640, deviceScaleFactor: 1, mobile: false});
    await waitFor(async () => await evaluate("document.querySelector('canvas').width === 900") &&
        (await stats()).presentations > beforeResize, "Resize did not present a new frame");
    await call("Emulation.setDeviceMetricsOverride", {width: 1280, height: 800, deviceScaleFactor: 1, mobile: false});
    await waitFor(() => evaluate("document.querySelector('canvas').width === 1280"), "Viewport was not restored");

    for (const focus of ["click", "tab"]) {
        for (const gap of [0, 105]) {
            for (const query of ["Blood orange", "000001"]) {
                await open();
                assert((await ax()).some(node => node.role?.value === "textbox" && node.name?.value === label));
                if (focus === "click") await clickSearch();
                else {
                    await tab();
                    assert.equal(await evaluate("document.activeElement.id"), "canvas");
                    await tab();
                }
                // Send the first key immediately after the final focus gesture.
                await type(query, gap);
                const matches = await waitFor(async () => {
                    const value = await evaluate(`${field}?.value`);
                    if (value !== query) return null;
                    const nodes = await ax();
                    const focusedBox = nodes.some(node => node.role?.value === "textbox" && node.name?.value === label &&
                        node.value?.value === query && node.properties?.some(prop => prop.name === "focused" && prop.value?.value));
                    return focusedBox && hasName(nodes, "Add #000001") && !hasName(nodes, "Add #000002") ? nodes : null;
                }, `${focus}, ${gap} ms between keys: expected ${JSON.stringify(query)} in the focused search textbox`);
                assert(hasName(matches, "Add #000001"));
                assert(!hasName(matches, "Add #000002"));
            }
        }
    }

    await tabTo("Add #000001");
    await enter();
    await waitFor(async () => hasName(await ax(), "Add another #000001"), "Product was not added");
    await tabTo("View basket");
    await enter();
    await waitFor(async () => await focused() === "Remove #000001", "Basket did not focus Remove");
    await tab();
    await waitFor(async () => await focused() === "Add another #000001", "Tab did not reach Add another");
    await enter();
    await waitFor(async () => {
        const nodes = await ax();
        return hasName(nodes, "$6.58") && hasName(nodes, "Back to products · 2");
    }, "Basket did not show quantity 2 and total $6.58");
    await tabTo("Back to products");
    await tab(true);
    await waitFor(async () => await focused() === "Empty", "Shift+Tab did not reach Empty");
    await tab(true);
    await waitFor(async () => await focused() === "Add another #000001", "Shift+Tab did not reach Add another");
    await tab(true);
    await waitFor(async () => await focused() === "Remove #000001", "Shift+Tab did not reach Remove");
    await tabTo("Back to products");
    await enter();
    await waitFor(() => evaluate(`${field}?.value === "000001"`), "Back to products did not restore the search");
    console.log("Market search and keyboard basket checks passed");
} finally {
    socket?.close();
    chrome.kill();
    await closed;
    await rm(profile, {recursive: true, force: true, maxRetries: 5});
}
