"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "../../stdlib/runtime/wasm/haxeon-host.js"), "utf8");

function start({supported = true, wakeOnDemand = true} = {}) {
    const frames = new Map();
    const timers = new Map();
    const microtasks = [];
    const dataset = {};
    let id = 0;
    const context = vm.createContext({
        document: {documentElement: {dataset}},
        location: {origin: "null"},
        requestAnimationFrame: callback => { frames.set(++id, callback); return id; },
        cancelAnimationFrame: key => frames.delete(key),
        setTimeout: (callback, delay) => { timers.set(++id, {callback, delay}); return id; },
        clearTimeout: key => timers.delete(key),
        queueMicrotask: callback => microtasks.push(callback)
    });
    context.window = context.parent = context;
    vm.runInContext(source, context);
    const host = {haxeonWakeSupported: supported};
    const app = {status: 1, delay: Infinity, duringTick: null, ticks: 0};
    const frameStats = {};
    context.HaxeonWasmHost.runApp({
        "haxeon.platform.app.BrowserHost.tick": () => {
            app.ticks++;
            app.duringTick?.();
            return app.status;
        },
        "haxeon.platform.app.BrowserHost.wakeDelay": () => app.delay,
        "haxeon.platform.app.BrowserHost.frameCount": presented => presented ? 2 : 3
    }, {wakeOnDemand, frameStats}, host);
    return {
        app, host, dataset, frames, timers, microtasks, frameStats,
        frame() {
            const [[key, callback]] = frames;
            frames.delete(key);
            callback();
        },
        timer() {
            const [[key, {callback}]] = timers;
            timers.delete(key);
            callback();
        },
        drain() {
            while (microtasks.length) microtasks.shift()();
        }
    };
}

{
    const browser = start();
    browser.frame();
    assert.equal(browser.dataset.haxeonApp, "ready");
    assert.equal(browser.frames.size + browser.timers.size, 0);
    assert.deepEqual(browser.frameStats, {ticks: 1, submissions: 3, presentations: 2});

    for (let i = 0; i < 10; i++) browser.host.haxeonWake();
    assert.equal(browser.frames.size, 1, "an event burst should queue one frame");
    browser.frame();
    assert.equal(browser.app.ticks, 2);

    browser.app.delay = 0.25;
    browser.host.haxeonWake();
    browser.frame();
    assert.equal([...browser.timers.values()][0].delay, 250);
    browser.host.haxeonWake();
    assert.equal(browser.timers.size, 0, "native work should interrupt the pending timer");
    assert.equal(browser.frames.size, 1, "interrupting a timer should schedule a frame");
    browser.frame();
    assert.equal(browser.app.ticks, 4);
    browser.app.delay = Infinity;
    browser.timer();
    assert.equal(browser.app.ticks, 5);
    assert.equal(browser.frames.size + browser.timers.size, 0);

    browser.app.duringTick = () => browser.host.haxeonWake();
    browser.host.haxeonWake();
    browser.frame();
    assert.equal(browser.frames.size, 1, "a wake during a tick should schedule another frame");
    browser.app.duringTick = null;
    browser.frame();
    assert.equal(browser.frames.size + browser.timers.size, 0);

    const wake = browser.host.haxeonWake;
    wake();
    browser.app.status = 2;
    browser.frame();
    assert.equal(browser.dataset.haxeonApp, "stopped");
    assert.equal(browser.host.haxeonWake, undefined);
    wake();
    assert.equal(browser.frames.size + browser.timers.size + browser.microtasks.length, 0);
}

for (const options of [{supported: false}, {wakeOnDemand: false}]) {
    const browser = start(options);
    browser.frame();
    assert.equal(browser.frames.size, 1, "legacy hosts and continuous apps should keep polling");
    browser.app.status = 2;
    browser.frame();
    assert.equal(browser.frames.size, 0);
}

console.log("Browser wake scheduler checks passed");
