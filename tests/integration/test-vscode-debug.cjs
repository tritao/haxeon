const assert = require("node:assert/strict");
const {execFile, spawn} = require("node:child_process");
const {once} = require("node:events");
const {appendFile, copyFile, cp, mkdir, mkdtemp, readFile, rename, rm, writeFile} = require("node:fs/promises");
const {createServer} = require("node:net");
const {tmpdir} = require("node:os");
const {basename, dirname, join, resolve} = require("node:path");
const {promisify} = require("node:util");

const root = resolve(__dirname, "../..");
const cli = join(root, "scripts/haxeon");
const probes = join(root, "tests/dap");

/** A debug adapter session over stdio: requests, the events it sends, and its end. */
function open() {
  const session = spawn(cli, ["debug-adapter"], {stdio: ["pipe", "pipe", "inherit"]});
  const exited = once(session, "exit");
  const messages = [];
  let sequence = 0;
  let buffer = Buffer.alloc(0);
  session.stdout.on("data", chunk => {
    buffer = Buffer.concat([buffer, chunk]);
    let separator;
    while ((separator = buffer.indexOf("\r\n\r\n")) >= 0) {
      const size = Number(/^Content-Length: (\d+)/i.exec(buffer.subarray(0, separator).toString())[1]);
      const end = separator + 4 + size;
      if (buffer.length < end) break;
      messages.push(JSON.parse(buffer.subarray(separator + 4, end).toString()));
      buffer = buffer.subarray(end);
      session.emit("message");
    }
  });

  async function take(match) {
    const signal = AbortSignal.timeout(120_000);
    for (;;) {
      const index = messages.findIndex(match);
      if (index >= 0) return messages.splice(index, 1)[0];
      assert.ok(session.exitCode === null && session.signalCode === null, JSON.stringify(messages));
      try {
        await Promise.race([once(session, "message", {signal}), exited]);
      } catch (error) {
        throw new Error(JSON.stringify(messages), {cause: error});
      }
    }
  }

  async function request(command, args = {}) {
    const seq = ++sequence;
    const body = JSON.stringify({seq, type: "request", command, arguments: args});
    session.stdin.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
    const answer = await take(message => message.request_seq === seq);
    assert.equal(answer.success, true, JSON.stringify([answer, ...messages]));
    return answer.body;
  }

  const debug = {
    messages,
    session,
    take,
    request,
    event: name => take(message => message.event === name),
    /** The output the program and the adapter printed so far. */
    output: () => messages.filter(message => message.event === "output").map(message => message.body.output).join(""),
    async close() {
      session.stdin.end();
      await exited;
    }
  };

  /** Waits for the next stop, asserting its file, line, function and reason where given; its thread and frames. */
  debug.stop = async ({file, line, name, reason} = {}) => {
    const stopped = await debug.event("stopped");
    if (reason) assert.equal(stopped.body.reason, reason, JSON.stringify(stopped));
    const {threadId} = stopped.body;
    const {stackFrames} = await request("stackTrace", {threadId});
    const frame = stackFrames[0];
    if (file) assert.equal(frame.source?.name, file, JSON.stringify(stackFrames));
    if (line) assert.equal(frame.line, line, JSON.stringify(stackFrames));
    if (name) assert.equal(frame.name, name, JSON.stringify(stackFrames));
    return {threadId, frame, frames: stackFrames};
  };

  /** The frame's `Locals` scope: its reference, its variables, and the value of one by name. */
  debug.locals = async frame => {
    const {scopes} = await request("scopes", {frameId: frame.id});
    const locals = scopes.find(scope => scope.name === "Locals");
    assert.ok(locals, JSON.stringify(scopes));
    const {variables} = await request("variables", {variablesReference: locals.variablesReference});
    return {
      reference: locals.variablesReference,
      variables,
      value: name => variables.find(variable => variable.name === name)?.value
    };
  };

  let terminated = null;
  /** Waits for the program to end, once however often asked. */
  debug.terminated = () => terminated ??= debug.event("terminated");
  debug.evaluate = (frame, expression) => request("evaluate", {frameId: frame.id, context: "watch", expression});
  debug.setBreakpoints = async (path, breakpoints) =>
    (await request("setBreakpoints", {source: {path}, breakpoints})).breakpoints;
  return debug;
}

/** Launches the project in `cwd` with `args`, runs `body`, then waits for the program to end and disconnects. */
async function scenario(cwd, args, body) {
  const debug = open();
  try {
    await debug.request("initialize", {adapterID: "haxeon", linesStartAt1: true, columnsStartAt1: true, pathFormat: "path"});
    await debug.request("launch", {cwd, args});
    await debug.event("initialized");
    await body(debug);
    await debug.terminated();
    await debug.request("disconnect");
  } catch (error) {
    console.error(debug.messages);
    throw error;
  } finally {
    await debug.close();
  }
}

/**
 * A project whose entry is `entry`, with probe `files` copied into `src`, further `sourceRoots`, and further `settings` of its
 * manifest by key (strings and lists of them, which JSON writes as TOML does).
 */
async function project(entry, files, sourceRoots = [], settings = {}) {
  const directory = await mkdtemp(join(tmpdir(), "debug-scenario-"));
  await mkdir(join(directory, "src"));
  for (const file of files) {
    await mkdir(join(directory, "src", dirname(file)), {recursive: true});
    await copyFile(join(probes, file), join(directory, "src", file));
  }
  const lines = Object.entries({entry, sourceRoots: ["src", ...sourceRoots], ...settings})
    .map(([key, value]) => `${key} = ${JSON.stringify(value)}\n`);
  await writeFile(join(directory, "haxeon.toml"), `version = 1\n${lines.join("")}\n[package]\nname = "debug_scenario"\n`);
  return directory;
}

/** The one line of probe `file` that contains `text`. */
async function lineOf(file, text) {
  const lines = (await readFile(join(probes, file), "utf8")).split("\n");
  const found = lines.flatMap((line, index) => line.includes(text) ? [index + 1] : []);
  assert.equal(found.length, 1, `${file} has ${found.length} lines with ${text}`);
  return found[0];
}

/** The project in `tests/fixtures/debug-project`, launched or attached: breakpoint, locals, step and termination. */
async function run(cwd, attach = false, overrideModule = false) {
  const debug = open();
  let target;
  let targetExited;
  const source = join(cwd, "src/Probe.hx");
  try {
    await debug.request("initialize", {adapterID: "haxeon", linesStartAt1: true, columnsStartAt1: true, pathFormat: "path"});
    if (attach) {
      const listener = createServer().listen(0, "127.0.0.1");
      await once(listener, "listening");
      const {port} = listener.address();
      await promisify(listener.close.bind(listener))();
      const planFile = join(cwd, "attach-plan.json");
      await promisify(execFile)(cli, ["run", "--launch-plan", planFile, "--debug-port", String(port), "--", "41"], {cwd});
      const plan = JSON.parse(await readFile(planFile, "utf8"));
      // A plain build is a module of sections (HLB 9): the debugger reads the file through its static link, the VM links it
      // when it loads it.
      const head = await readFile(plan.program);
      assert.equal(head.toString("latin1", 0, 3) + head[3], "HLB9", `${plan.program} is not a module of sections`);
      let program;
      if (overrideModule) {
        program = join(cwd, "override.hl");
        await rename(plan.command + ".hl", program);
        plan.arguments.splice(1, 0, `--haxeon-module=${program}`);
      }
      target = spawn("python3", ["-c", `
import ctypes, os, sys
PR_SET_PTRACER = 0x59616d61
PR_SET_PTRACER_ANY = ctypes.c_ulong(-1)
if ctypes.CDLL(None).prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0):
    sys.exit("Could not permit the test adapter to trace the target")
os.execv(sys.argv[1], sys.argv[1:])
`, plan.command, ...plan.arguments], {
        cwd: plan.cwd, env: {...process.env, ...plan.environment}, stdio: ["ignore", "ignore", "inherit"]
      });
      targetExited = once(target, "exit");
      await debug.request("attach", {cwd, port, program});
    } else {
      await debug.request("launch", {cwd, args: ["41"]});
    }
    await debug.event("initialized");
    const breakpoints = await debug.setBreakpoints(source, [{line: 5}]);
    assert.equal(breakpoints[0].verified, true, JSON.stringify(breakpoints));
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({file: "Probe.hx", line: 5, reason: "breakpoint"});
    assert.equal(frame.source.path, source);
    assert.equal((await debug.locals(frame)).value("count"), "41");
    await debug.request("next", {threadId});
    await debug.stop({file: "Probe.hx", line: 6});
    await debug.request("continue", {threadId});
    await debug.event("terminated");
    if (targetExited) assert.deepEqual(await targetExited, [0, null]);
    else assert.equal((await debug.event("exited")).body.exitCode, 0);
    await debug.request("disconnect");
  } catch (error) {
    console.error(debug.messages);
    throw error;
  } finally {
    target?.kill();
    await Promise.all([debug.close(), targetExited]);
  }
}

async function basics() {
  const cwd = await mkdtemp(join(tmpdir(), "debug-project-"));
  try {
    await cp(join(root, "tests/fixtures/debug-project"), cwd, {recursive: true});
    await run(cwd);
    console.log("PASS: console project launch, breakpoint, variables, step and termination");
    await run(cwd, true);
    console.log("PASS: attach by port to a build of module sections, breakpoint, variables, step and termination");
    await appendFile(join(cwd, "haxeon.toml"), '\n[app]\nname = "debug-probe"\nid = "org.example.debugprobe"\nversion = "1.0.0"\nplatforms = ["linux"]\n');
    await run(cwd);
    console.log("PASS: embedded desktop runner launch, breakpoint, variables, step and termination");
    await run(cwd, true, true);
    console.log("PASS: embedded desktop runner attaches with both the debug port and explicit module");
  } finally {
    await rm(cwd, {recursive: true, force: true});
  }
}

/** A conditional breakpoint, evaluation in the frame, and a setVariable whose value the program goes on with. */
async function interaction(cwd) {
  const file = "DapInteractionProbe.hx", path = join(cwd, "src", file);
  const line = await lineOf(file, "total = total + candidate;");
  await scenario(cwd, [], async debug => {
    const [point] = await debug.setBreakpoints(path, [{line, condition: "index == 2"}]);
    assert.ok(point.verified && point.line === line, JSON.stringify(point));
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({file, line});
    const locals = await debug.locals(frame);
    assert.equal(locals.value("index"), "2");
    assert.equal(locals.value("candidate"), "6");
    const sum = await debug.evaluate(frame, "candidate + 1");
    assert.ok(sum.result === "7" && sum.type === "Int", JSON.stringify(sum));
    const set = await debug.request("setVariable", {variablesReference: locals.reference, name: "candidate", value: "40"});
    assert.ok(set.value === "40" && set.type === "Int", JSON.stringify(set));
    assert.equal((await debug.evaluate(frame, "candidate")).result, "40");
    await debug.setBreakpoints(path, []);
    await debug.request("next", {threadId});
    const next = await debug.stop({file});
    // 0 + 3 from the iterations before, and the 40 set in place of 6.
    assert.equal((await debug.evaluate(next.frame, "total")).result, "43");
    await debug.request("continue", {threadId});
  });
  return "conditional breakpoints, evaluation, and setVariable preserve frame values";
}

/** Shadowed, loop and catch locals are listed only within their lexical scopes. */
async function scopes(cwd) {
  const file = "DapScopeProbe.hx";
  const at = async text => lineOf(file, `println("${text}");`);
  const stops = [
    [await at("inside"), named => {
      assert.ok(named("value").length === 1 && named("value")[0].value === "20");
      assert.equal(named("inside")[0]?.value, "21");
      assert.equal(named("after").length, 0);
    }],
    [await at("after"), named => {
      assert.ok(named("value").length === 1 && named("value")[0].value === "10");
      assert.equal(named("inside").length, 0);
      assert.equal(named("after")[0]?.value, "11");
    }],
    [await at("loop"), named => {
      assert.equal(named("index")[0]?.value, "0");
      assert.equal(named("loopOnly")[0]?.value, "30");
    }],
    [await at("post-loop"), named => assert.ok(!named("index").length && !named("loopOnly").length)],
    [await at("catch"), named => assert.ok(named("error").length && named("catchOnly").length)],
    [await at("post-catch"), named => assert.ok(!named("error").length && !named("catchOnly").length)]
  ];
  await scenario(cwd, [], async debug => {
    const points = await debug.setBreakpoints(join(cwd, "src", file), stops.map(([line]) => ({line})));
    assert.ok(points.length === stops.length && points.every(point => point.verified), JSON.stringify(points));
    await debug.request("configurationDone");
    for (const [line, check] of stops) {
      const {threadId, frame} = await debug.stop({file, line});
      const {variables} = await debug.locals(frame);
      try {
        check(name => variables.filter(variable => variable.name === name));
      } catch (error) {
        throw new Error(`line ${line}: ${JSON.stringify(variables)}`, {cause: error});
      }
      await debug.request("continue", {threadId});
    }
  });
  return "shadowed, loop, and catch locals are reported only within their lexical scopes";
}

/**
 * Column breakpoints; a source edited after the build, whose compiled snapshot the debugger serves and whose text takes no
 * breakpoint; targeted stepIn, next and stepOut through calls, a branch and a loop.
 */
async function stepping(cwd) {
  const file = "DapSteppingProbe.hx", path = join(cwd, "src", file), original = await readFile(path, "utf8");
  const seed = await lineOf(file, "var seed = 20;");
  const call = await lineOf(file, "var answer = other(seed) + callee(seed);");
  const branch = await lineOf(file, "if (answer == 41) {");
  const loop = await lineOf(file, "for (index in 0...3) {");
  const loopBody = await lineOf(file, "answer = answer + index;");
  const doubled = await lineOf(file, "var doubled = input * 2;");
  const column = original.split("\n")[seed - 1].indexOf("20") + 1;
  await scenario(cwd, [], async debug => {
    const range = {source: {path}, line: seed, column, endLine: seed, endColumn: column};
    const {breakpoints: locations} = await debug.request("breakpointLocations", range);
    assert.ok(locations.length && locations.every(point => point.line === seed && point.column === column),
      JSON.stringify(locations));
    const [point] = await debug.setBreakpoints(path, [{line: seed, column}]);
    assert.ok(point.verified && point.column === column, JSON.stringify(point));
    await debug.request("configurationDone");
    let {threadId, frame, frames} = await debug.stop({file, line: seed, name: "DapSteppingProbe.main"});
    assert.ok(frame.column > 1, JSON.stringify(frame));

    await writeFile(path, "// edited after the build\n" + original);
    const {stackFrames: [stale]} = await debug.request("stackTrace", {threadId});
    assert.ok(stale.source.presentationHint === "deemphasize"
      && stale.source.origin?.includes("differs from the compiled snapshot"), JSON.stringify(stale));
    const snapshot = await debug.request("source", {sourceReference: stale.source.sourceReference});
    assert.ok(snapshot.content === original && snapshot.mimeType === "text/x-haxe", JSON.stringify(snapshot));
    const {sources} = await debug.request("loadedSources");
    assert.ok(sources.some(source => source.name === file && source.sourceReference > 0), JSON.stringify(sources));
    assert.deepEqual((await debug.request("breakpointLocations", range)).breakpoints, []);
    const [refused] = await debug.setBreakpoints(path, [{line: call}]);
    assert.ok(!refused.verified && refused.message?.includes("differs from the compiled snapshot"), JSON.stringify(refused));
    await writeFile(path, original);
    await debug.setBreakpoints(path, []);

    await debug.request("next", {threadId});
    ({frame} = await debug.stop({file, line: call}));
    assert.equal((await debug.locals(frame)).value("seed"), "20");
    const {targets} = await debug.request("stepInTargets", {frameId: frame.id});
    const callee = targets.find(target => target.label.includes("callee"));
    assert.ok(callee && targets.some(target => target.label.includes("other")), JSON.stringify(targets));
    await debug.request("stepIn", {threadId, targetId: callee.id});
    ({frame, frames} = await debug.stop({file, line: doubled, name: "DapSteppingProbe.callee"}));
    assert.ok(frames[1]?.source?.name === file && frames[1].line === call, JSON.stringify(frames));
    assert.equal((await debug.locals(frame)).value("input"), "20");
    for (const [offset, name, value] of [[1, "doubled", "40"], [2, "result", "41"]]) {
      await debug.request("next", {threadId});
      ({frame} = await debug.stop({file, line: doubled + offset}));
      assert.equal((await debug.locals(frame)).value(name), value);
    }
    await debug.request("stepOut", {threadId});
    await debug.stop({file, line: call, name: "DapSteppingProbe.main"});
    await debug.request("next", {threadId});
    ({frame} = await debug.stop({file, line: branch}));
    assert.equal((await debug.locals(frame)).value("answer"), "41");
    await debug.request("next", {threadId});
    await debug.stop({file, line: branch + 1});
    await debug.request("next", {threadId});
    ({frame} = await debug.stop({file, line: loop}));
    assert.equal((await debug.locals(frame)).value("answer"), "42");
    await debug.request("next", {threadId});
    ({frame} = await debug.stop({file, line: loopBody}));
    assert.equal((await debug.locals(frame)).value("index"), "0");
    await debug.request("continue", {threadId});
  });
  return "column breakpoints, compiled snapshots of edited sources, targeted stepIn, next, and stepOut";
}

/** A write watchpoint on a local stops after each write, survives stepping, and refuses a stale data id once cleared. */
async function watchpoints(cwd) {
  const file = "DapWatchpointProbe.hx", path = join(cwd, "src", file);
  const write = await lineOf(file, "watched = index * 10;");
  await scenario(cwd, [], async debug => {
    const [point] = await debug.setBreakpoints(path, [{line: write}]);
    assert.ok(point.verified && point.line === write, JSON.stringify(point));
    await debug.request("configurationDone");
    let {threadId, frame} = await debug.stop({file, line: write});
    const locals = await debug.locals(frame);
    assert.equal(locals.value("watched"), "0");
    const info = await debug.request("dataBreakpointInfo", {variablesReference: locals.reference, name: "watched"});
    assert.ok(info.dataId?.includes(":") && JSON.stringify(info.accessTypes) === '["write"]', JSON.stringify(info));
    const installed = await debug.request("setDataBreakpoints", {breakpoints: [{dataId: info.dataId, accessType: "write"}]});
    assert.ok(installed.breakpoints.length === 1 && installed.breakpoints[0].verified, JSON.stringify(installed));
    await debug.setBreakpoints(path, []);
    await debug.request("continue", {threadId});
    for (const expected of ["10", "20", "30"]) {
      ({threadId, frame} = await debug.stop({file, line: write + 1}));
      assert.equal((await debug.locals(frame)).value("watched"), expected);
      if (expected === "10") {
        await debug.request("next", {threadId});
        await debug.stop({file});
      }
      if (expected !== "30") await debug.request("continue", {threadId});
    }
    assert.deepEqual((await debug.request("setDataBreakpoints", {breakpoints: []})).breakpoints, []);
    const stale = await debug.request("setDataBreakpoints", {breakpoints: [{dataId: "999999", accessType: "write"}]});
    assert.ok(!stale.breakpoints[0].verified && stale.breakpoints[0].message.includes("no longer valid"), JSON.stringify(stale));
    await debug.request("continue", {threadId});
  });
  return "a local write watchpoint reports repeated mutations and survives stepping";
}

/** Logpoints interpolate expressions, report evaluation errors, and never stop. */
async function logpoints(cwd) {
  const file = "DapLogpointProbe.hx";
  const line = await lineOf(file, "total = total + doubled;");
  await scenario(cwd, [], async debug => {
    const [point] = await debug.setBreakpoints(join(cwd, "src", file),
      [{line, logMessage: "iteration {index}: doubled={{ {doubled} }}, missing={missingValue}"}]);
    assert.ok(point.verified && point.line === line, JSON.stringify(point));
    await debug.request("configurationDone");
    await debug.terminated();
    assert.ok(!debug.messages.some(message => message.event === "stopped"), JSON.stringify(debug.messages));
    const output = debug.output();
    for (const index of [0, 1, 2])
      assert.ok(output.includes(`iteration ${index}: doubled={ ${index * 2} }, missing=<error:`), output);
  });
  return "logpoints interpolate expressions, report evaluation errors, and continue without stopping";
}

/** Caught and uncaught exceptions stop with their value, type and stack; a caught one resumes into its handler. */
async function exceptions(cwd) {
  const file = "DapExceptionProbe.hx";
  const caught = await lineOf(file, "throw \"caught-probe\";");
  const uncaught = await lineOf(file, "throw \"uncaught-probe\";");
  const marker = await lineOf(file, "if (marker != 12)");
  await scenario(cwd, [], async debug => {
    await debug.request("setExceptionBreakpoints", {filters: ["all"]});
    const [point] = await debug.setBreakpoints(join(cwd, "src", file), [{line: marker}]);
    assert.ok(point.verified, JSON.stringify(point));
    await debug.request("configurationDone");
    let {threadId, frame, frames} = await debug.stop({file, line: caught});
    const first = await debug.request("exceptionInfo", {threadId});
    assert.ok(first.exceptionId === "std.Exception" && first.description === "caught-probe" && first.breakMode === "always"
      && first.details.typeName === "std.Exception" && first.details.stackTrace.includes(`${file}:${caught}`), JSON.stringify(first));
    assert.ok(frames.length >= 2 && frames[1].source?.name === file, JSON.stringify(frames));
    await debug.request("continue", {threadId});
    ({threadId, frame} = await debug.stop({file, line: marker}));
    assert.equal((await debug.locals(frame)).value("marker"), "12");
    await debug.request("continue", {threadId});
    ({threadId} = await debug.stop({file, line: uncaught}));
    const second = await debug.request("exceptionInfo", {threadId});
    assert.ok(second.exceptionId === "std.Exception" && second.description === "uncaught-probe"
      && second.details.message === "uncaught-probe" && second.details.stackTrace.includes(`${file}:${uncaught}`),
      JSON.stringify(second));
    await debug.request("continue", {threadId});
  });
  return "caught and uncaught exception values, types, and stacks, and caught exceptions resume";
}

/** Function breakpoints resolve methods, honour conditions, and refuse ambiguous and unknown names. */
async function functionBreakpoints(cwd) {
  await scenario(cwd, [], async debug => {
    const {breakpoints} = await debug.request("setFunctionBreakpoints", {breakpoints: [
      {name: "DapFunctionWorker.tick", condition: "value == 2"}, {name: "tick"}, {name: "Missing.worker"}
    ]});
    assert.ok(breakpoints[0].verified, JSON.stringify(breakpoints));
    assert.ok(!breakpoints[1].verified && breakpoints[1].message.includes("ambiguous"), JSON.stringify(breakpoints));
    assert.ok(!breakpoints[2].verified && breakpoints[2].message.includes("not found"), JSON.stringify(breakpoints));
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({name: "DapFunctionWorker.tick"});
    assert.equal((await debug.evaluate(frame, "value")).result, "2");
    await debug.request("continue", {threadId});
  });
  return "function breakpoints resolve methods, refuse ambiguous and unknown names, and honour conditions";
}

/** A function breakpoint on a top-level function by its short name. */
async function topLevelFunctionBreakpoints(cwd) {
  await scenario(cwd, [], async debug => {
    const {breakpoints} = await debug.request("setFunctionBreakpoints", {breakpoints: [{name: "worker"}]});
    assert.ok(breakpoints[0].verified, JSON.stringify(breakpoints));
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({file: "DapTopLevelFunctionProbe.hx"});
    assert.ok(frame.name.endsWith("DapTopLevelFunctionProbe.worker"), JSON.stringify(frame));
    await debug.request("continue", {threadId});
  });
  return "function breakpoints resolve top-level functions";
}

/** The frames of `threadId`, innermost first, as `[function, line]`: those of the probe class. */
async function framesOf(debug, threadId) {
  const {stackFrames, totalFrames} = await debug.request("stackTrace", {threadId});
  assert.equal(totalFrames, stackFrames.length);
  assert.equal(new Set(stackFrames.map(frame => frame.id)).size, stackFrames.length, JSON.stringify(stackFrames));
  const probe = stackFrames.filter(frame => frame.name.startsWith("DapInlineProbe."));
  return {probe, shape: probe.map(frame => [frame.name.slice("DapInlineProbe.".length), frame.line])};
}

/** Checks the stop's frames and gives them. */
async function stopsIn(debug, expected, what) {
  const {body} = await debug.take(message => message.event === "stopped");
  const {probe, shape} = await framesOf(debug, body.threadId);
  assert.deepEqual(shape, expected, what);
  return {threadId: body.threadId, frames: probe};
}

/**
 * A build for a debugger inlines as any build does: `inline` calls, nested ones too, show as frames of their own, break,
 * step and have their variables.
 */
async function inlineFunctions(cwd) {
  const file = "DapInlineProbe.hx";
  const line = text => lineOf(file, text);
  const doubled = await line("var doubled"), result = await line("return doubled + 1");
  const shifted = await line("var shifted"), returned = await line("return shifted");
  const first = await line("var first"), second = await line("var second"), printed = await line("println(second)");

  // stepping across the calls, from their caller and back
  await scenario(cwd, [], async debug => {
    const points = await debug.setBreakpoints(join(cwd, "src", file), [{line: first}]);
    assert.ok(points[0].verified, JSON.stringify(points));
    await debug.request("configurationDone");
    let {threadId, frames} = await stopsIn(debug, [["main", first]], "a caller's breakpoint shows the caller");
    const {targets} = await debug.request("stepInTargets", {frameId: frames[0].id});
    assert.deepEqual(targets.map(target => target.label.split(" ")[0]), ["helper"]);
    const helper = targets.find(target => target.label.startsWith("helper "));
    await debug.request("stepIn", {threadId, targetId: helper.id});
    ({frames} = await stopsIn(debug, [["helper", shifted], ["main", first]], "a targeted stepIn of an inlined call"));
    assert.equal((await debug.locals(frames[0])).value("amount"), "20");
    await debug.request("next", {threadId});
    await stopsIn(debug, [["helper", returned], ["main", first]], "next goes over a call inlined into the inlined one");
    await debug.request("stepOut", {threadId});
    ({frames} = await stopsIn(debug, [["main", second]], "stepOut of the first copy"));
    assert.equal((await debug.locals(frames[0])).value("first"), "43");
    await debug.request("stepIn", {threadId});
    ({frames} = await stopsIn(debug, [["helper", shifted], ["main", second]], "stepIn enters the inlined call"));
    assert.equal((await debug.locals(frames[0])).value("amount"), "43");
    await debug.request("stepIn", {threadId});
    ({frames} = await stopsIn(debug, [["innermost", doubled], ["helper", shifted], ["main", second]],
      "stepIn enters the call inlined in the inlined one"));
    assert.equal((await debug.locals(frames[0])).value("value"), "43");
    await debug.request("next", {threadId});
    ({frames} = await stopsIn(debug, [["innermost", result], ["helper", shifted], ["main", second]],
      "next stays in the inlined call"));
    assert.equal((await debug.locals(frames[0])).value("doubled"), "86");
    assert.equal((await debug.locals(frames[1])).value("amount"), "43");
    assert.equal((await debug.locals(frames[2])).value("first"), "43");
    const {result: evaluated} = await debug.request("evaluate", {expression: "doubled + 1", frameId: frames[0].id});
    assert.equal(evaluated, "87");
    await debug.request("stepOut", {threadId});
    await stopsIn(debug, [["helper", shifted], ["main", second]], "stepOut leaves one inlined call");
    await debug.request("next", {threadId});
    ({frames} = await stopsIn(debug, [["helper", returned], ["main", second]], "next in the inlined caller"));
    assert.equal((await debug.locals(frames[0])).value("shifted"), "90");
    // nothing of the caller's line runs after the call, so leaving the function is on the next line
    await debug.request("stepOut", {threadId});
    await stopsIn(debug, [["main", printed]], "stepOut leaves the inlined function");
    await debug.request("continue", {threadId});
    await debug.terminated();
    assert.match(debug.output(), /^89$/m);
  });

  // a function breakpoint and a line breakpoint stop in every copy
  await scenario(cwd, [], async debug => {
    const {breakpoints} = await debug.request("setFunctionBreakpoints", {breakpoints: [{name: "DapInlineProbe.helper"}]});
    assert.ok(breakpoints[0].verified, JSON.stringify(breakpoints));
    const points = await debug.setBreakpoints(join(cwd, "src", file), [{line: result}]);
    assert.ok(points[0].verified, JSON.stringify(points));
    await debug.request("configurationDone");
    let threadId;
    for (const [at, amount, value] of [[first, "20", "40"], [second, "43", "86"]]) {
      let frames;
      ({threadId, frames} = await stopsIn(debug, [["helper", shifted], ["main", at]],
        "a function breakpoint shows the function it names"));
      assert.equal((await debug.locals(frames[0])).value("amount"), amount);
      await debug.request("continue", {threadId});
      ({frames} = await stopsIn(debug, [["innermost", result], ["helper", shifted], ["main", at]],
        "a line breakpoint in a function inlined into an inlined one"));
      assert.equal((await debug.locals(frames[0])).value("doubled"), value);
      await debug.request("continue", {threadId});
    }
    await debug.terminated();
  });
  return "inline frames: breakpoints in every copy, nested stack frames, stepping and variables";
}

/** A breakpoint on a worker thread stops it: its locals, a step on it, the program's threads, and the run to the end. */
async function threads(cwd) {
  const file = "DapThreadProbe.hx";
  await scenario(cwd, [], async debug => {
    const line = await lineOf(file, 'println("worker");');
    const points = await debug.setBreakpoints(join(cwd, "src", file), [{line}]);
    assert.ok(points[0].verified, JSON.stringify(points));
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({file, line, reason: "breakpoint"});
    assert.equal((await debug.locals(frame)).value("doubled"), "42");
    const {threads} = await debug.request("threads");
    assert.ok(threads.length >= 2, JSON.stringify(threads));
    // the adapter shows a thread as its name and id
    assert.match(threads.find(thread => thread.id === threadId)?.name ?? "", /^probe\.worker:/, JSON.stringify(threads));
    await debug.request("next", {threadId});
    await debug.stop({file, line: line + 1});
    await debug.request("continue", {threadId});
    await debug.terminated();
    assert.match(debug.output(), /^42$/m);
  });
  return "a breakpoint on a worker thread stops it, steps it and lists the program's threads";
}

/**
 * Two threads run through one breakpoint: each of the ten hits stops there, none is missed while another thread steps
 * past the breakpoint, and no thread's trap is taken for another's step.
 */
async function threadBreakpoints(cwd) {
  const file = "DapThreadRaceProbe.hx";
  await scenario(cwd, [], async debug => {
    const line = await lineOf(file, "return next;");
    const points = await debug.setBreakpoints(join(cwd, "src", file), [{line}]);
    assert.ok(points[0].verified, JSON.stringify(points));
    await debug.request("configurationDone");
    const hits = [];
    while (true) {
      const message = await debug.take(message => message.event === "stopped" || message.event === "terminated");
      if (message.event === "terminated") {
        debug.terminated = async () => message;
        break;
      }
      const {threadId} = message.body;
      const {stackFrames} = await debug.request("stackTrace", {threadId});
      assert.equal(stackFrames[0].line, line, JSON.stringify(stackFrames));
      hits.push(Number((await debug.locals(stackFrames[0])).value("next")));
      await debug.request("continue", {threadId});
    }
    assert.deepEqual(hits.sort(), [1, 1, 2, 2, 3, 3, 4, 4, 5, 5]);
    assert.match(debug.output(), /^30$/m);
  });
  return "two threads stop at one breakpoint each time they reach it";
}

/**
 * A program that compiles, loads, patches twice and retires a module of its own: the debugger announces each change of the
 * module, shows its locals, and forgets it once retired. The probe stops at a checkpoint after each step, which the adapter
 * has acknowledged by then.
 */
async function hotReload(cwd) {
  const file = "DapHotReloadProbe.hx", value = join(cwd, "src/Value.hx");
  const source = join(probes, "Value.hx"), text = await readFile(source, "utf8");
  // The text the probe compiles first (DapHotReloadProbe.main): indented by two spaces, and 42.
  await writeFile(value, text.replace("var result = 43;", "var result = 42;").replaceAll("\t", "  "));
  const checkpoint = stage => lineOf(file, `checkpoint("${stage}");`);
  const stages = {
    loaded: await checkpoint("loaded"),
    patched: await checkpoint("patched"),
    patchedAgain: await checkpoint("patchedAgain"),
    retired: await checkpoint("retired")
  };
  const scoped = await lineOf("Value.hx", "scoped = scoped + 1;");
  await scenario(cwd, [join(root, "stdlib"), source], async debug => {
    await debug.setBreakpoints(join(cwd, "src", file), Object.values(stages).map(line => ({line})));
    await debug.request("configurationDone");
    let {threadId} = await debug.stop({file, line: stages.loaded});
    const [point] = await debug.setBreakpoints(value, [{line: scoped}]);
    assert.ok(point.verified, JSON.stringify(point));
    await debug.request("continue", {threadId});
    let frame;
    ({threadId, frame} = await debug.stop({file: "Value.hx", line: scoped}));
    const loaded = await debug.request("modules", {});
    // The program's module and the one the probe loaded at run time, which has no file.
    const atRunTime = loaded.modules.filter(module => module.path === undefined);
    assert.ok(loaded.totalModules === 2 && loaded.modules.length === 2 && atRunTime.length === 1, JSON.stringify(loaded));
    const [module] = atRunTime;
    assert.ok(module.sourceSnapshots >= 1, JSON.stringify(module));
    assert.ok(module.version === "1" && module.revision === 1 && module.activeRegions === 0 && module.retiredRegions === 0,
      JSON.stringify(module));
    const same = candidate => String(candidate.id) === String(module.id);
    const moduleEvent = reason => debug.take(message => message.event === "module" && message.body.reason === reason
      && same(message.body.module));
    assert.equal((await moduleEvent("new")).body.module.version, "1");
    const page = await debug.request("modules", {startModule: 0, moduleCount: 1});
    assert.ok(page.totalModules >= 1 && page.modules.length === 1, JSON.stringify(page));
    const locals = await debug.locals(frame);
    assert.equal(locals.value("result"), "43");
    assert.equal(locals.value("scoped"), "142");
    // The first patch's revision, which adds a local.
    const revised = text.replace("var result = 43;", "var result = 43;\n\tvar added = result + 1;");
    const revisedLine = part => revised.split("\n").findIndex(line => line.includes(part)) + 1;
    await writeFile(value, revised);
    await debug.setBreakpoints(value, []);
    await debug.request("continue", {threadId});
    for (const [stage, version] of [["patched", 2], ["patchedAgain", 3]]) {
      ({threadId} = await debug.stop({file, line: stages[stage]}));
      assert.equal((await moduleEvent("changed")).body.module.version, String(version));
      const current = (await debug.request("modules", {})).modules.filter(same);
      assert.ok(current.length === 1 && current[0].version === String(version) && current[0].revision === version
        && current[0].activeRegions >= 1 && current[0].sourceSnapshots >= 1, JSON.stringify(current));
      if (stage === "patched") {
        // The patched function's own locals, the added one included, by the names and values of the new code.
        const lines = [revisedLine("scoped = scoped + 1;"), revisedLine("return result;")];
        const points = await debug.setBreakpoints(value, lines.map(line => ({line})));
        assert.ok(points.every(point => point.verified), JSON.stringify(points));
        await debug.request("continue", {threadId});
        for (const [line, expected] of [[lines[0], {result: "44", added: "44", scoped: "143"}],
          [lines[1], {result: "43", added: "44"}]]) {
          ({threadId, frame} = await debug.stop({file: "Value.hx", line}));
          const patched = await debug.locals(frame);
          assert.deepEqual(Object.fromEntries(patched.variables.map(variable => [variable.name, variable.value])), expected);
          assert.equal((await debug.evaluate(frame, "added + result")).result, String(44 + Number(expected.result)));
          if (line === lines[1]) {
            await debug.setBreakpoints(value, []);
            await writeFile(value, revised.replace("var result = 43;", "var result = 44;"));
          }
          await debug.request("continue", {threadId});
        }
      } else await debug.request("continue", {threadId});
    }
    ({threadId} = await debug.stop({file, line: stages.retired}));
    await moduleEvent("removed");
    assert.ok((await debug.request("modules", {})).modules.every(candidate => !same(candidate)));
    await debug.request("continue", {threadId});
  });
  return "the debugger records a module's lifecycle through hot reload and retirement, and reads patched locals";
}

/** Calls made by evaluation whose arguments do not all fit the processor's registers. */
async function calls(cwd) {
  const file = join(cwd, "src/DapCallProbe.hx");
  await scenario(cwd, [], async debug => {
    await debug.setBreakpoints(file, [{line: await lineOf("DapCallProbe.hx", "// @stop")}]);
    await debug.request("configurationDone");
    const {threadId, frame} = await debug.stop({file: "DapCallProbe.hx"});
    const result = async expression => (await debug.evaluate(frame, expression)).result;
    assert.equal(await result("sum(1, 2, 3, 4, 5, 6, 7, 8)"), "12345678");
    assert.equal(await result("digits(one, two, three, four, one, two, three)"), "1234123");
    assert.equal(await result("text(half, 1, 2, 3, 4, 5, 6, 7, half + half + half)"), '"0.5:1234567:1.5"');
    assert.equal(await result("flags(yes, 2, yes, 4, yes, 6, 7, yes, 9)"), "121416719");
    assert.equal(await result("decimals(1, 2, 3, 4, 5, 6, 7, 8, 9, 1)"), "1234567891");
    assert.equal(await result("four.before(1, 2, 3, 4, 5, 6, 7)"), "41234567");
    // The stack and the registers are as they were: the frame reads the same, and the program goes on.
    assert.equal(await result("sum(8, 7, 6, 5, 4, 3, 2, 1) + half"), "87654321.5");
    assert.equal(await result("four.value + one.value"), "5");
    // Static functions, named by their class: with as many arguments as go on ARM64's stack, of both kinds.
    assert.equal(await result("DapCallProbe.eight(1, 2, 3, 4, 5, 6, 7, 8)"), "12345678");
    assert.equal(await result("DapCallProbe.ten(1, 2, 3, 4, 5, 6, 7, 8, 9, 1)"), "1234567891");
    assert.equal(await result("DapCallProbe.both(1, 2, 3, 4, 5, 6, 7, 8, 9, 1, 2, 3, 4, 5, 6, 7, 8, 9, 1, 2)"),
      '"1357924681:2468135792"');
    // Short calls, whose closing trap falls where the stopped line has a breakpoint of its own.
    assert.equal(await result("Digit.tens(four.value) + 1"), "41");
    assert.equal(await result("calls.Pick.twice(21)"), "42");
    assert.equal(await result("others.Pick.twice(21)"), "43");
    assert.match(await result("DapCallProbe.eight"), /^fun\(DapCallProbe\.hx:\d+\)$/);
    await assert.rejects(debug.evaluate(frame, "Pick.twice(1)"), /ambiguous: calls\.Pick\.twice, others\.Pick\.twice/);
    await assert.rejects(debug.evaluate(frame, "DapCallProbe.nine(1)"), /Unknown value DapCallProbe\.nine/);
    debug.messages.length = 0;
    await debug.setBreakpoints(file, []);
    await debug.request("continue", {threadId});
  });
  return "evaluation calls functions, closures, methods and statics, with more arguments than registers";
}

/**
 * Float and Float32 locals the compiled code keeps in float registers read as they are, by name and in expressions, and
 * calls made by evaluation do not change them, whether they return or throw.
 */
async function floatRegisters(cwd) {
  const file = join(cwd, "src/DapFloatProbe.hx");
  await scenario(cwd, [], async debug => {
    await debug.setBreakpoints(file, [
      {line: await lineOf("DapFloatProbe.hx", "// @stop")},
      {line: await lineOf("DapFloatProbe.hx", "// @singles")}
    ]);
    await debug.request("configurationDone");
    let {threadId, frame} = await debug.stop({file: "DapFloatProbe.hx"});
    const result = async expression => (await debug.evaluate(frame, expression)).result;
    const setLocal = async (name, value, expected, type) => {
      const {reference} = await debug.locals(frame);
      const set = await debug.request("setVariable", {variablesReference: reference, name, value});
      assert.ok(set.value === expected && set.type === type, JSON.stringify(set));
      assert.equal(await result(name), expected, name);
    };
    // The locals `a` to `p` hold `seed + 1` to `seed + 16`, most of them in registers.
    const check = async seed => {
      const locals = await debug.locals(frame);
      for (const [index, name] of [..."abcdefghijklmnop"].entries()) {
        const expected = String(seed + index + 1);
        assert.equal(locals.value(name), expected, JSON.stringify(locals.variables));
        assert.equal(await result(name), expected, name);
      }
      assert.equal(locals.value("seed"), String(seed), JSON.stringify(locals.variables));
      assert.equal(await result("a + b + l"), String(3 * seed + 15));
    };
    await check(0.5);
    // Register-held locals as arguments, which go to the callee in registers too.
    assert.equal(await result("DapFloatProbe.clobber(a)"), "1760");
    assert.equal(await result("DapFloatProbe.clobber(1)"), "1752");
    await check(0.5);
    // A register-held Float set in place: `a` was 1.5 and `p` 16.5.
    await setLocal("a", "101.5", "101.5", "Float");
    await setLocal("p", "116", "116", "Float");
    await debug.request("continue", {threadId});
    ({threadId, frame} = await debug.stop({file: "DapFloatProbe.hx"}));
    await assert.rejects(debug.evaluate(frame, "DapFloatProbe.fail(1)"), /The call threw an exception/);
    debug.messages.splice(debug.messages.findIndex(message => message.command === "evaluate"), 1);
    await check(1.5);
    await debug.setBreakpoints(file, [{line: await lineOf("DapFloatProbe.hx", "// @singles")}]);
    await debug.request("continue", {threadId});
    ({threadId, frame} = await debug.stop({file: "DapFloatProbe.hx"}));
    await check(0.25);
    // A register-held Float32 set from a literal and from an Int: `a` was 1.25 and `p` 16.25.
    await setLocal("a", "101.25", "101.25", "Single");
    await setLocal("p", "116", "116", "Single");
    await debug.setBreakpoints(file, []);
    await debug.request("continue", {threadId});
    await debug.terminated();
    // The program's sums of the locals it had in registers: 16 * seed + 136, and where `a` and `p` were set, the
    // differences: 100 for `a` and 116 - (seed + 16) for `p`.
    const output = debug.output();
    assert.match(output, /returned 343\.5\r?\n/);
    assert.match(output, /threw 160\r?\n/);
    assert.match(output, /singles 339\.75\r?\n/);
  });
  return "float registers read as Float and Float32 locals, and evaluation leaves them as they were";
}

/** The extension's debug providers, compiled, over as much of the "vscode" module as an AOT launch uses. */
function extension() {
  const Module = require("node:module");
  const registered = {errors: []};
  class Emitter {
    constructor() {
      this.listeners = [];
      this.event = listener => this.listeners.push(listener);
    }
    fire(value) { for (const listener of this.listeners) listener(value); }
    dispose() { this.listeners = []; }
  }
  const vscode = {
    window: {
      showErrorMessage: message => { registered.errors.push(message); },
      createOutputChannel: () => ({append: text => process.stderr.write(text), clear() {}, show() {}, dispose() {}}),
      withProgress: (_options, task) => Promise.resolve(task({}, {onCancellationRequested() {}}))
    },
    workspace: {getConfiguration: () => ({get: () => cli})},
    extensions: {getExtension: () => undefined},
    debug: {
      registerDebugConfigurationProvider: (_type, provider, trigger) => { if (!trigger) registered.provider = provider; },
      registerDebugAdapterDescriptorFactory: (_type, factory) => { registered.factory = factory; }
    },
    DebugAdapterExecutable: class { constructor(command, args) { Object.assign(this, {command, args}); } },
    DebugAdapterInlineImplementation: class { constructor(implementation) { this.implementation = implementation; } },
    EventEmitter: Emitter,
    ProgressLocation: {Notification: 15},
    DebugConfigurationProviderTriggerKind: {Dynamic: 2}
  };
  const load = Module._load;
  Module._load = function (request, ...rest) {
    return request === "vscode" ? vscode : load.call(this, request, ...rest);
  };
  try {
    require(join(root, "extensions/vscode/dist/debug.js")).registerDebugger({subscriptions: []});
  } finally {
    Module._load = load;
  }
  return registered;
}

/**
 * The "aot" backend with gdb, as VS Code drives it: the extension's providers build the program and choose the adapter, which
 * is sent `launch` before the breakpoints. A breakpoint stops at a .hx line, values print as Haxe values, and the step that
 * follows stays in the source.
 */
async function aot() {
  const {pathProbes, selectDebugger} = require(join(root, "extensions/vscode/dist/aotDebug.js"));
  try {
    await selectDebugger("gdb", undefined, pathProbes(process.env, false));
  } catch (error) {
    return `SKIP: AOT launch: ${error.message}`;
  }
  // A directory with a space, which gdb's commands would otherwise split.
  const cwd = await mkdtemp(join(tmpdir(), "debug aot-"));
  const file = "DapAotProbe.hx", path = join(cwd, "src", file);
  let adapter, child;
  try {
    await mkdir(join(cwd, "src"));
    await copyFile(join(probes, file), path);
    await writeFile(join(cwd, "haxeon.toml"),
      'version = 1\nentry = "DapAotProbe"\nsourceRoots = ["src"]\n\n[package]\nname = "aot_probe"\n');
    const vscode = extension();
    const resolved = await vscode.provider.resolveDebugConfigurationWithSubstitutedVariables(undefined,
      {type: "haxeon", request: "launch", name: "AOT", cwd, backend: "aot", nativeDebugger: "gdb"});
    assert.ok(resolved, vscode.errors.join("\n"));
    const descriptor = vscode.factory.createDebugAdapterDescriptor({configuration: resolved});

    const messages = [], waiting = new Set();
    const receive = message => {
      messages.push(message);
      for (const wake of waiting) wake();
    };
    let send;
    if (descriptor.implementation) {
      adapter = descriptor.implementation;
      adapter.onDidSendMessage(receive);
      send = message => adapter.handleMessage(message);
    } else {
      const {GdbAdapter} = require(join(root, "extensions/vscode/dist/aotDebug.js"));
      child = new GdbAdapter(descriptor.command, descriptor.args, receive,
        reason => receive({type: "event", event: "closed", body: reason}), () => {}, false);
      send = message => child.send(message);
    }
    const take = match => new Promise((done, fail) => {
      const timer = setTimeout(() => fail(new Error(`timed out: ${JSON.stringify(messages)}`)), 60_000);
      const look = () => {
        const index = messages.findIndex(match);
        if (index < 0) return;
        clearTimeout(timer);
        waiting.delete(look);
        done(messages.splice(index, 1)[0]);
      };
      waiting.add(look);
      look();
    });
    let sequence = 0;
    const request = async (command, args = {}) => {
      const seq = ++sequence;
      send({seq, type: "request", command, arguments: args});
      const response = await take(message => message.type === "response" && message.request_seq === seq);
      assert.ok(response.success, `${command}: ${JSON.stringify(response)}`);
      return response.body;
    };
    const stop = async line => {
      const {body} = await take(message => message.event === "stopped");
      const {stackFrames} = await request("stackTrace", {threadId: body.threadId});
      assert.equal(stackFrames[0].source?.path, path, JSON.stringify(stackFrames));
      assert.equal(stackFrames[0].line, line, JSON.stringify(stackFrames));
      return {threadId: body.threadId, frames: stackFrames};
    };

    await request("initialize", {adapterID: "haxeon", linesStartAt1: true, columnsStartAt1: true, pathFormat: "path"});
    const launched = request("launch", resolved);
    await take(message => message.event === "initialized");
    const line = await lineOf(file, "var sum = name.byteLength();");
    await request("setBreakpoints", {source: {path}, breakpoints: [{line}]});
    await request("configurationDone");
    await launched;
    const {threadId, frames} = await stop(line);
    assert.equal(frames[0].name, "hx_DapAotProbe_total");
    assert.equal(frames[1].source.path, path);
    const {scopes} = await request("scopes", {frameId: frames[0].id});
    const {variables} = await request("variables", {variablesReference: scopes[0].variablesReference});
    const named = name => variables.find(variable => variable.name === name);
    assert.equal(named("v0")?.value, '"héllo"', JSON.stringify(variables));
    assert.equal(named("v1")?.value, "Array<Int>(length=3)", JSON.stringify(variables));
    const {variables: elements} = await request("variables", {variablesReference: named("v1").variablesReference});
    assert.deepEqual(elements.map(element => element.value), ["1", "2", "3"]);
    await request("next", {threadId});
    const {body} = await take(message => message.event === "stopped");
    const {stackFrames: [top]} = await request("stackTrace", {threadId: body.threadId});
    assert.equal(top.source.path, path);
    assert.ok(top.line > line, JSON.stringify(top));
    await request("setBreakpoints", {source: {path}, breakpoints: []});
    await request("continue", {threadId});
    assert.equal((await take(message => message.event === "exited")).body.exitCode, 0);
    await request("disconnect");
    return "AOT build launched under gdb: breakpoint at a .hx line, pretty-printed String and Array, and a step";
  } finally {
    adapter?.dispose();
    child?.dispose();
    await rm(cwd, {recursive: true, force: true});
  }
}

/** Each scenario's project: its entry, source roots besides `src`, further manifest settings, and further probe files. */
const scenarios = {
  interaction: ["DapInteractionProbe"],
  scopes: ["DapScopeProbe"],
  // it steps between functions, which an inlining build would leave none of
  stepping: ["DapSteppingProbe", undefined, {inline: false}],
  watchpoints: ["DapWatchpointProbe"],
  logpoints: ["DapLogpointProbe"],
  exceptions: ["DapExceptionProbe"],
  // a call whose result is unused leaves no code of the method to stop in once inlined
  functionBreakpoints: ["DapFunctionProbe", undefined, {inline: false}],
  topLevelFunctionBreakpoints: ["DapTopLevelFunctionProbe"],
  inlineFunctions: ["DapInlineProbe"],
  // these break and step on a `return` and call functions the program calls itself, which inlining leaves no code of
  threads: ["DapThreadProbe", undefined, {inline: false}],
  threadBreakpoints: ["DapThreadRaceProbe", undefined, {inline: false}],
  calls: ["DapCallProbe", undefined, {inline: false}, ["calls/Pick.hx", "others/Pick.hx"]],
  floatRegisters: ["DapFloatProbe"],
  // The probe builds the compiler, whose sources are built as the compiler's own build does: on the haxe compatibility layer,
  // without null safety.
  hotReload: ["DapHotReloadProbe", [join(root, "src")], {nullSafety: "off"}]
};
const runs = {interaction, scopes, stepping, watchpoints, logpoints, exceptions, functionBreakpoints,
  topLevelFunctionBreakpoints, inlineFunctions, threads, threadBreakpoints,
  calls, floatRegisters, hotReload};

/** Runs every scenario, or those named on the command line (`basics` is the debug-project fixture's,
 * `aot` the native launch). */
async function main() {
  const only = process.argv.slice(2);
  const chosen = name => only.length === 0 || only.includes(name);
  if (chosen("basics")) await basics();
  if (chosen("aot")) {
    const result = await aot();
    console.log(result.startsWith("SKIP") ? result : "PASS: " + result);
  }
  for (const [name, [entry, sourceRoots, settings, files = []]] of Object.entries(scenarios)) {
    if (!chosen(name)) continue;
    const cwd = await project(entry, [entry + ".hx", ...files], sourceRoots, settings);
    try {
      console.log("PASS: " + await runs[name](cwd));
    } finally {
      await rm(cwd, {recursive: true, force: true});
    }
  }
}

if (require.main === module)
  main().catch(error => {
    console.error(error);
    process.exitCode = 1;
  });

module.exports = {open, scenario, project, lineOf};
