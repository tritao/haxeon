package editor.debug;

import compiler.core.Paths;
import editor.debug.bytecode.Data;
import std.bytes.BytesReader;
import std.memory.Collector;
import std.time.Clock;
using editor.debug.bytecode.Tools;
import std.text.Format;

enum StepMode {
	Out;
	Next;
	Into;
}

enum DebugRegsKind {
	HLRegs;
	Regs;
	NatRegs;
}

/** Memory of the debugged process holding a value of type `t`. **/
typedef Address = {
	final ptr:Pointer;
	final t:HLType;
}

typedef WatchPoint = {
	final addr:Address;
	final regs:Array<{offset:Int, bits:Int, r:Api.Register}>;
	final forReadWrite:Bool;
}

typedef StackRawInfo = {
	var fidx:Int;
	var fpos:Int;
	var codePos:Pointer;
	var ebp:Null<Pointer>;
	/** The mapping and the module of the function, or null for the program's own. **/
	var jit:Null<JitInfo>;
	var module:Null<Module>;
}

/** A frame shown: of the function of `currentStack[raw]`, or of one inlined into it, `inlined` being its inline frame. **/
typedef VirtualFrame = {
	final raw:Int;
	final inlined:Int;
}

/** One asked for at an address: by source line, naming its file, and how deeply inlined the frame it stops in is. **/
typedef BreakRequest = {
	final file:String;
	final depth:Int;
}

typedef BreakContext = {
	final rip:Pointer;
	final regs:Array<Pointer>;
}

typedef StackInfo = {
	final file:String;
	final line:Int;
	final column:Int;
	final endLine:Int;
	final endColumn:Int;
	final sourceHash:Int;
	final start:Int;
	final end:Int;
	final ebp:Null<Pointer>;
	final context:Null<{obj:ObjPrototype, field:String}>;
	final functionName:Null<String>;
}

typedef InstalledBreakpoint = {
	/** The function's index, or below 0 for one a step placed. **/
	var fid:Int;
	final pos:Int;
	var codePos:Pointer;
	/** The instruction the trap replaced at `codePos`: null when the step's breakpoint is on one that was there. **/
	var saved:Null<Int>;
	final condition:Null<String>;
	var ?jit:JitInfo;
	var ?module:Module;
	final ?stableId:Int;
	final ?functionBreakpoint:Bool;
	/** Set on one a hot reload no longer places, whose trap is taken back by writing `saved`. **/
	var ?restore:Bool;
	/**
		How deeply inlined the frame the stop shows is: those inlined deeper at the address are not shown. Absent, every one
		is.
	 **/
	var ?depth:Int;
	/** The source breakpoints at this address. **/
	var ?requests:Array<BreakRequest>;
}

/** A source breakpoint as it was asked for, which places it again in code a hot reload compiled. **/
typedef RequestedBreakpoint = {
	final file:String;
	final line:Int;
	final column:Null<Int>;
	final condition:Null<String>;
}

/** Where a function breakpoint goes: the entry of a function, or of a copy of it inlined into one. **/
private typedef FunctionPlace = {
	final owner:JitInfo;
	final name:String;
	final ifun:Int;
	final pos:Int;
	final depth:Int;
	final stableId:Int;
}

typedef DebuggedThread = {
	final id:Int;
	final stackTop:Null<Pointer>;
	final exception:Null<Pointer>;
	final ?exceptionStack:Array<StackRawInfo>;
	final ?exceptionTrap:Pointer;
	final ?breakContext:BreakContext;
	final name:Null<String>;
}

class Debugger {

	public static inline var NATIVE_FRAME = "<native>";
	static var HW_REGS:Array<Api.Register> = [Dr0, Dr1, Dr2, Dr3];
	public static var DEBUG = false;
	public static final IGNORED_ROOTS = [
		"hl",
		"sys",
		"haxe",
		"Date",
		"EReg",
		"Math",
		"Reflect",
		"Std",
		"String",
		"StringBuf",
		"Sys",
		"Type",
		"Xml",
		"IntIterator",
		"ArrayObj" // special
	];

	final loop:AdapterLoop;
	var sock:Null<SocketConnection>;

	var api:Api = new DetachedApi();
	final module:Module;
	/** What the VM said of the program on connecting. **/
	var jit:JitInfo;
	var processExit = false;
	var debugProtocolStarted = false;
	var mappingRequestPending = false;
	var revisionNotificationPending = false;
	var pendingRebinds:Null<Array<InstalledBreakpoint>>;

	final breakPoints:Array<InstalledBreakpoint> = [];
	/** Trap addresses recently uninstalled: a queued OS breakpoint arriving after removal rewinds EIP and resumes. **/
	final removedBreakPoints:Map<String, Bool> = new Map();
	final sourceBreakpoints:Array<RequestedBreakpoint> = [];
	/** By module, its `patchCount` when its source breakpoints were last placed. **/
	final placedPatches = new runtime.ObjectMap<Module, Int>();
	var nextStep(default, set):Pointer = Pointer.NULL;
	/** The thread whose trap flag is set to run one instruction, or null: its trap ends the step, another thread's is its own. **/
	var steppingThread:Null<Int> = null;
	var currentStack:Array<StackRawInfo> = [];
	final watches:Array<WatchPoint> = [];
	var threads:Map<Int, DebuggedThread> = [];
	var afterStep = false;
	/** How many of the innermost inlined frames of the stop of thread `hiddenThread` are not shown. **/
	var hiddenInline = 0;
	var hiddenThread = 0;
	/** The trap that ends the code of the evaluated call running now. **/
	var callTrap:Null<Pointer>;

	public var is64(get, never):Bool;
	/** The process id the VM gave on connecting. **/
	public var processId(get, never):Int;

	public var eval:Eval;
	var evalByModule = new runtime.ObjectMap<Module, Eval>();
	public var currentStackFrame:Int = 0;
	public var breakOnThrow(default, set):Bool = false;
	public var stackFrameCount(get, never):Int;
	public var mainThread(default, null):Int = 0;
	public var stoppedThread(default, set):Null<Int>;
	/** The thread the stack and the variables are of; 0 while the program runs. **/
	public var currentThread(default, set):Int = 0;

	public var customTimeout:Null<Float>;
	public var onDebugMappingsChanged:Null<Void->Void>;

	public var watchBreak:Null<Address>; // set if breakpoint occur on watch expression

	/** A debugger of the program `bytecode`, whose connection to it arrives on `loop`, which every call of it must come from. **/
	public function new(loop:AdapterLoop, bytecode:std.bytes.Bytes) {
		this.loop = loop;
		module = new Module(bytecode);
		jit = new JitInfo(module, new BytesReader(std.bytes.Bytes.alloc(0)));
		eval = new Eval(module, api, jit);
	}

	function set_nextStep(v:Pointer) {
		if (DEBUG) trace("NEXT STEP " + jit.codePtrToString(v));
		return nextStep = v;
	}

	function set_currentThread(v:Int):Int {
		currentThread = v;
		eval.currentThread = v;
		return v;
	}

	function set_stoppedThread(v:Null<Int>):Null<Int> {
		currentThread = v ?? 0;
		return stoppedThread = v;
	}

	function get_processId() {
		return jit.pid;
	}

	function get_is64() {
		return jit.is64;
	}

	/** Connects to the program's debug port, again and again for `timeout` seconds while `retry` agrees, and says whether it did. **/
	public function connectTries(port:Int, timeout:Float, @:escaping onResult:Bool->Void,
			@:escaping retry:Void->Bool):Void {
		var start = Clock.unixTime();
		if (connect(port)) {
			onResult(true);
			return;
		}
		if (!retry()) {
			onResult(false);
			return;
		}
		loop.delay(0.02, function() {
			var left = timeout - (Clock.unixTime() - start);
			if (left <= 0) onResult(false) else connectTries(port, left, onResult, retry);
		});
	}

	function connect(port:Int):Bool {
		var opened = SocketConnection.open(loop, port);
		if (opened == null) return false;
		var mapping:Null<JitInfo> = null;
		var accepted = opened.handshake(function(input) {
			var read = new JitInfo(module, input);
			mapping = read;
			return read.read();
		});
		if (!accepted || mapping == null) {
			opened.close();
			return false;
		}
		jit = mapping;
		sock = opened;
		module.init(jit.align);
		if (jit.protocolVersion >= 3)
			DebugTrace.write("debugger", "hld3_connected",
				new JsonRecord().int("modules", 1 + jit.debugModules.length));
		// The target stays held (--debug-wait) until the first run: attaching and setting breakpoints come first.
		opened.receive(consume);
		return true;
	}

	/** Reads one frame the VM sent (docs/internals/HLD3_DEBUG_PROTOCOL.md). **/
	function consume(input:BytesReader):Void {
		var marker = input.readString(4);
		switch (marker) {
			case "REV3":
				var identityLow = input.readInt32();
				var identityHigh = jit.is64 ? input.readInt32() : 0;
				var revision = input.readInt32();
				if (revision <= 0) throw new Exception("Invalid REV3 revision");
				DebugTrace.write("debugger", "rev3_received", new JsonRecord().int("moduleLow", identityLow)
					.int("moduleHigh", identityHigh)
					.int("revision", revision));
				revisionNotificationPending = true;
				requestDebugMappings();
			case "REM3":
				var identityLow = input.readInt32();
				var identity = Pointer.make(identityLow, jit.is64 ? input.readInt32() : 0);
				if (!removeDebugModule(identity)) throw new Exception("Unknown REM3 module");
				DebugTrace.write("debugger", "rem3_applied", new JsonRecord().text("module", identity.toString()));
				if (onDebugMappingsChanged != null) onDebugMappingsChanged();
				send("A");
			case "MAP3":
				if (!jit.readRefresh(input, false)) {
					close();
					return;
				}
				DebugTrace.write("debugger", "map3_applied",
					new JsonRecord().int("modules", 1 + jit.debugModules.length)
					.int("breakpoints", breakPoints.length));
				mappingRequestPending = false;
				for (reader in evalByModule)
					reader.forgetMappings();
				if (revisionNotificationPending) applyRevisionMappings() else rebindBreakpoints();
				if (onDebugMappingsChanged != null) onDebugMappingsChanged();
				// Run after SocketConnection.append releases the multi-MB MAP3 receive buffer.
				loop.post(reclaimLargeHeap);
			case "ACK3":
				// confirms the A of the first run, which released the target
				DebugTrace.write("debugger", "ack3_received");
				if (!debugProtocolStarted) throw new Exception("Unexpected ACK3");
			case "BRK3":
				var count = input.readInt32();
				var pendingRebinds = this.pendingRebinds;
				if (pendingRebinds == null || count != pendingRebinds.length)
					throw new Exception("Invalid BRK3 response");
				var bytes = std.bytes.Bytes.alloc(count);
				input.readInto(bytes, 0, count);
				for (index in 0...count) pendingRebinds[index].saved = bytes.get(index);
				DebugTrace.write("debugger", "brk3_received", new JsonRecord().int("count", count));
				this.pendingRebinds = null;
				finishRevisionMappings();
			default:
				close();
		}
	}

	function send(command:String) {
		if (sock != null) sock.send(std.bytes.Bytes.ofString(command));
	}

	/** Attaches to the program through `api`, and says whether it did. **/
	public function init(api:Api):Bool {
		this.api = api;
		eval = makeEval(module, jit);
		if (!api.start())
			return false;
		wait(); // wait first break
		reclaimLargeHeap();
		return true;
	}

	static inline final RECLAIM_MIN_HEAP_BYTES = 128 * 1024 * 1024;
	static inline final RECLAIM_COPY_LIMIT_BYTES = 64 * 1024 * 1024;
	static inline final RECLAIM_LEAST_FREED_BYTES = 32 * 1024 * 1024;

	/**
	 * Reclaims temporary bytecode-loading and MAP3-refresh pages back to the OS when debugging a large module
	 * (such as the compiler itself during hot reload); small sessions stay untouched.
	 */
	static function reclaimLargeHeap():Void {
		if (Collector.heapBytes() < RECLAIM_MIN_HEAP_BYTES)
			return;
		if (!Collector.compactFreeing(RECLAIM_COPY_LIMIT_BYTES, RECLAIM_LEAST_FREED_BYTES, 0.125))
			Collector.collect();
		Collector.trim();
	}

	function makeEval(ownerModule:Module, ownerJit:JitInfo):Eval {
		var out = new Eval(ownerModule, api, ownerJit);
		out.resumeDebug = evalResumeDebug;
		out.setSingleStep = singleStep;
		evalByModule.set(ownerModule, out);
		return out;
	}

	/**
	 * Runs the call an evaluation has written at the stopped thread's instruction, up to the trap that ends it. No breakpoint
	 * stops it on the way, and an exception stops it where it is thrown, before it unwinds into the program's handlers.
	 */
	function evalResumeDebug(code:Pointer, size:Int):Void {
		// the call's code stands where it was written: a breakpoint there is covered by it, and put back with it
		var armed = [for (bp in breakPoints)
			if (bp.codePos != nextStep && bp.saved != null
			&& (bp.codePos.isBelow(code) || !bp.codePos.isBelow(code.offset(size)))) bp];
		var index = armed.length;
		while (--index >= 0) {
			var saved = armed[index].saved;
			if (saved != null)
				setAsm(armed[index].codePos, saved);
		}
		var throws = breakOnThrow;
		breakOnThrow = true;
		callTrap = code.offset(size - jit.arch.trapSize);
		resume();
		wait(false, true);
		callTrap = null;
		if (processExit)
			return;
		breakOnThrow = throws;
		for (bp in armed)
			setAsm(bp.codePos, jit.arch.trap);
	}

	public function functionFromAddr(ptr:Pointer):Null<Int>
		return jit.functionFromAddr(ptr);

	function close() {
		DebugTrace.write("debugger", "socket_close");
		if (sock != null) {
			sock.close();
			sock = null;
		}
	}

	public function run():Api.WaitResult {
		if (stoppedThread != null)
			DebugTrace.write("debugger", "run_enter", new JsonRecord().int("stoppedThread", stoppedThread));
		afterStep = false;
		// closing the socket will unlock waiting thread
		if (jit.protocolVersion < 3)
			close();
		else if (!debugProtocolStarted) {
			debugProtocolStarted = true;
			// A releases an HLD3 target held by --debug-wait, once it is attached and its breakpoints are set.
			// Snapshots are revision-driven and publication-synchronized.
			send("A");
		}
		if (stoppedThread != null)
			resume();
		return wait();
	}

	public function requestDebugMappings() {
		if (jit.protocolVersion < 3 || sock == null || mappingRequestPending) return;
		mappingRequestPending = true;
		DebugTrace.write("debugger", "map3_requested");
		send("R");
	}

	/**
	 * Places the source breakpoints of the modules a hot reload changed again, by the lines they were asked for: their opcode
	 * positions belong to the code replaced. Returns those to write: the traps to set, and those to take back from code that
	 * still runs.
	 */
	function replaceSourceBreakpoints():Array<InstalledBreakpoint> {
		var written:Array<InstalledBreakpoint> = [];
		for (owner in allJitModules()) {
			var identity = owner.moduleIdentity;
			if (identity == null || owner.module.patchCount == (placedPatches.get(owner.module) ?? 0)) continue;
			placedPatches.set(owner.module, owner.module.patchCount);
			var previous =
				breakPoints.filter(bp -> bp.fid >= 0 && bp.functionBreakpoint != true && bp.module == owner.module);
			for (bp in previous)
				breakPoints.remove(bp);
			for (requested in sourceBreakpoints) {
				var breaks = owner.module.getBreaks(requested.file, requested.line, requested.column);
				if (breaks == null) continue;
				for (b in breaks.breaks) {
					if (!owner.hasFunction(b.ifun)
						|| breakPoints.any(a -> a.jit == owner && a.fid == b.ifun && a.pos == b.pos)) continue;
					var codePos = owner.getCodePos(b.ifun, b.pos);
					var kept = previous.find(bp -> bp.codePos == codePos);
					var depth = owner.module.inlineDepth(b.ifun, b.frame);
					var bp:InstalledBreakpoint = {
						depth: depth,
						requests: [{file: requested.file, depth: depth}],
						fid: b.ifun,
						pos: b.pos,
						codePos: codePos,
						saved: kept == null ? null : kept.saved,
						condition: requested.condition,
						jit: owner,
						module: owner.module,
						stableId: owner.module.getStableFunctionId(b.ifun)
					};
					breakPoints.push(bp);
					if (kept == null) written.push(bp);
				}
			}
			for (bp in previous) {
				var ops = owner.module.code.functions[bp.fid].ops.length;
				if (bp.saved != null && bp.pos < ops && owner.hasFunction(bp.fid)
					&& owner.getCodePos(bp.fid, bp.pos) == bp.codePos && !breakPoints.any(a -> a.codePos == bp.codePos))
					{
					bp.restore = true;
					written.push(bp);
				}
			}
		}
		return written;
	}

	function applyRevisionMappings() {
		var pendingRebinds = replaceSourceBreakpoints();
		for (bp in breakPoints) {
			if (bp.fid < 0 || pendingRebinds.indexOf(bp) >= 0) continue;
			var owner = bp.jit == null ? jit : bp.jit;
			var identity = owner.moduleIdentity;
			var current = identity == null ? owner : findJitModule(identity);
			if (current == null) continue;
			var rebound = bp.stableId == null ? bp.fid : current.findFunctionByStableId(bp.stableId);
			// a reload's code has nothing inlined into it: an opcode past it is no place of the function's any more
			if (rebound == null || !current.hasFunction(rebound)
				|| bp.pos >= current.module.code.functions[rebound].ops.length)
				continue;
			bp.fid = rebound;
			var next = current.getCodePos(bp.fid, bp.pos);
			if (next == bp.codePos) continue;
			bp.jit = current;
			bp.module = current.module;
			bp.codePos = next;
			pendingRebinds.push(bp);
		}
		if (pendingRebinds.length == 0) {
			finishRevisionMappings();
			return;
		}
		// The runtime's rebind writes one byte, so a longer trap is written from here: the program's memory can be written
		// while it runs, and the thread that published waits for the acknowledgement.
		if (jit.arch.trapSize > 1) {
			for (bp in pendingRebinds)
				writeRebind(bp);
			finishRevisionMappings();
			return;
		}
		this.pendingRebinds = pendingRebinds;
		DebugTrace.write("debugger", "breakpoints_rebind_requested",
			new JsonRecord().int("count", pendingRebinds.length));
		var output = new std.bytes.BytesBuffer();
		output.addByte("B".code);
		output.addInt32(pendingRebinds.length);
		for (bp in pendingRebinds) {
			output.addInt32(bp.codePos.i64.low);
			if (jit.is64) output.addInt32(bp.codePos.i64.high);
			output.addByte(rebindByte(bp));
		}
		if (sock != null) sock.send(output.getBytes());
	}

	function rebindByte(bp:InstalledBreakpoint):Int
		return bp.restore == true ? bp.saved ?? throw new Exception("assert") : jit.arch.trap;

	function writeRebind(bp:InstalledBreakpoint):Void {
		var byte = rebindByte(bp);
		if (bp.restore != true) {
			bp.saved = getAsm(bp.codePos);
			removedBreakPoints.remove(bp.codePos.toString());
		} else {
			removedBreakPoints.set(bp.codePos.toString(), true);
		}
		setAsm(bp.codePos, byte);
	}

	function finishRevisionMappings() {
		revisionNotificationPending = false;
		DebugTrace.write("debugger", "revision_acknowledged");
		send("A");
	}

	function rebindBreakpoints() {
		for (bp in replaceSourceBreakpoints())
			writeRebind(bp);
		for (bp in breakPoints) {
			if (bp.fid < 0) continue;
			var owner = bp.jit == null ? jit : bp.jit;
			var identity = owner.moduleIdentity;
			var current = identity == null ? owner : findJitModule(identity);
			if (current == null) continue;
			var rebound = bp.stableId == null ? bp.fid : current.findFunctionByStableId(bp.stableId);
			if (rebound == null || current.getFunctionVars(rebound) == null
				|| bp.pos >= current.module.code.functions[rebound].ops.length) continue;
			bp.fid = rebound;
			var next = current.getCodePos(bp.fid, bp.pos);
			if (next == bp.codePos) continue;
			// Old regions may already have been retired; only install the new trap.
			bp.jit = current;
			bp.module = current.module;
			bp.codePos = next;
			bp.saved = getAsm(next);
			setAsm(next, jit.arch.trap);
		}
	}

	function findJitModule(identity:Pointer):Null<JitInfo> {
		if (jit.moduleIdentity == identity) return jit;
		for (item in jit.debugModules) if (item.moduleIdentity == identity) return item;
		return null;
	}

	function removeDebugModule(identity:Pointer):Bool {
		var removed = jit.removeModule(identity);
		if (removed == null) return false;
		for (bp in breakPoints.copy())
			if (bp.jit == removed) breakPoints.remove(bp);
		evalByModule.remove(removed.module);
		return true;
	}

	public function getThreads() {
		var tl = [for (t in threads) t.id];
		std.Comparison.sort(tl);
		return tl;
	}

	public function setCurrentThread(tid:Int) {
		currentThread = tid;
		prepareStack();
	}

	function fallbackThread():Int {
		if (threads.exists(mainThread))
			return mainThread;
		for (t in getThreads())
			return t;
		return 0;
	}

	public function pause():Api.WaitResult {
		if (!api.breakpoint())
			throw new Exception("Failed to break process");
		var r = wait(false, false, true);
		// On Windows, DebugBreakProcess breaks on a transient OS thread that is not an HL VM thread;
		// switch the inspection thread to the main (or first live) VM thread while keeping stoppedThread
		// for ContinueDebugEvent.
		var stopped = stoppedThread;
		if (stopped == null || !threads.exists(stopped)) {
			var target = fallbackThread();
			if (target != 0) {
				currentThread = target;
				prepareStack();
			}
		}
		return r;
	}

	function singleStep(tid:Int, set = true):Void {
		var r = getReg(tid, EFlags).toInt();
		if (set) r |= 256 else r &= ~256;
		if (set) steppingThread = tid else if (steppingThread == tid) steppingThread = null;
		if (DEBUG) trace("SINGLESTEP " + set);
		setReg(tid, EFlags, Pointer.make(r, 0));
	}

	public var exceptionDecodeError(default, null):Null<String>;

	public function hasException():Bool {
		var t = threads.get(currentThread);
		return t != null && t.exception != null;
	}

	public function getException():Null<Value> {
		exceptionDecodeError = null;
		var t = threads.get(currentThread);
		var exception = t == null ? null : t.exception;
		if (exception == null)
			return null;
		try {
			return decodeException(exception);
		} catch (e:Exception) {
			exceptionDecodeError = e.message;
			if (DEBUG) trace("Failed to decode exception: " + exceptionDecodeError);
			return null;
		}
	}

	function decodeException(exc:Pointer):Value {
		var v = eval.readVal(exc, HDyn);
		switch (v.t) {
			case HObj({name: "haxe.ValueException"}):
				try v = eval.readField(v, "value") ?? v catch (_:Exception) {}
			case HObj({name: "SysError"}):
				try {
					switch ((eval.readField(v, "msg") ?? v).v) {
						case VString(msg, p):
							v = new Value(VString("SysError: " + msg, p), v.t);
						default:
					}
				} catch (_:Exception) {}
			default:
		}
		switch (v.v) {
			case VBytes(_, _, p) if (p != null && v.t.match(HBytes)):
				var str = try eval.readUCSBytes(p) catch (_:Exception) "";
				v = new Value(VString(str, p), v.t);
			default:
		}
		return v;
	}

	public function getVMExceptionStack():Null<Array<StackInfo>> {
		var t = threads.get(currentThread);
		if (t == null)
			return null;
		var stack = t.exceptionStack;
		if (stack == null)
			return null;
		var result = [];
		for (e in stack) {
			var owner = e.module ?? module;
			var frame = e.fidx == Eval.TRAMPOLINE_FIDX ? 0 : owner.inlineFrameAt(e.fidx, e.fpos);
			while (frame != 0) {
				result.push(stackInfo(e, frame));
				frame = owner.inlineParent(e.fidx, frame);
			}
			result.push(stackInfo(e, 0));
		}
		return result;
	}

	public function hasStack() {
		return currentStack.length > 0;
	}

	/** Shows the frames of the stopped thread's innermost function up to those inlined `depth` calls deep. **/
	function showInlineDepth(depth:Int):Void {
		var top = frameAt(0);
		hiddenInline = 0;
		hiddenThread = currentThread;
		if (top == null || top.fidx == Eval.TRAMPOLINE_FIDX) return;
		var owner = top.module ?? module;
		var at = owner.inlineDepth(top.fidx, owner.inlineFrameAt(top.fidx, top.fpos));
		if (at > depth) hiddenInline = at - depth;
	}

	/** The innermost frame shown of the function of the stack's frame `raw`. **/
	function shownInlineFrame(raw:Int):Int {
		var f = currentStack[raw];
		if (f.fidx == Eval.TRAMPOLINE_FIDX) return 0;
		var owner = f.module ?? module;
		var frame = owner.inlineFrameAt(f.fidx, f.fpos);
		if (raw == 0 && currentThread == hiddenThread)
			for (_ in 0...hiddenInline)
				if (frame != 0) frame = owner.inlineParent(f.fidx, frame);
		return frame;
	}

	function virtualFrames():Array<VirtualFrame> {
		var frames:Array<VirtualFrame> = [];
		for (raw in 0...currentStack.length) {
			var frame = shownInlineFrame(raw), f = currentStack[raw];
			while (frame != 0) {
				frames.push({raw: raw, inlined: frame});
				frame = (f.module ?? module).inlineParent(f.fidx, frame);
			}
			frames.push({raw: raw, inlined: 0});
		}
		return frames;
	}

	function virtualAt(index:Int):Null<VirtualFrame> {
		var frames = virtualFrames();
		return index < 0 || index >= frames.length ? null : frames[index];
	}

	/** What the expressions of the inline frame `inlined` of `f` read, null for the function's own frame. **/
	function inlineScope(f:StackRawInfo, inlined:Int):Null<Eval.InlineScope> {
		if (inlined == 0) return null;
		var owner = f.module ?? module;
		return {
			functionName: owner.inlineName(f.fidx, inlined),
			locals: owner.getGraph(f.fidx).getInlineLocals(owner.inlineVariables(f.fidx, inlined), f.fpos)
		};
	}

	public function getCurrentVars(args:Bool):Array<String> {
		var frame = virtualAt(currentStackFrame);
		if (frame == null) return [];
		var s = currentStack[frame.raw];
		if (s.fidx == Eval.TRAMPOLINE_FIDX) return [];
		var scope = inlineScope(s, frame.inlined);
		if (scope != null)
			return args ? [] : [for (local in scope.locals) local.name];
		var owner = s.module == null ? module : s.module;
		var g = owner.getGraph(s.fidx);
		if (args)
			return g.getArgs();
		var locals = g.getLocals(s.fpos);
		if (afterStep && currentStackFrame == 0 && g.getReturnReg(s.fpos) != null)
			locals.push("$ret");
		return locals;
	}

	public function getDebugContext():Null<String> {
		if (!setContext(false))
			return null;
		return eval.getContextStr();
	}

	public function getDebugRegs(kind:DebugRegsKind, ?fidx:Int):Array<String> {
		if (kind == NatRegs && fidx != null)
			return eval.getNatRegs(fidx);
		if (!setContext(false))
			return [];
		return switch (kind) {
			case HLRegs: eval.getHLRegs();
			case Regs: eval.getDebugRegs();
			case NatRegs: eval.getNatRegs(fidx);
		}
	}

	public function getOpPositions(fidx:Int, from:Int, to:Int):Array<String> {
		var out = [];
		var start = jit.getFunctionPos(fidx);
		var f = module.code.functions[fidx];
		if (to > f.ops.length) to = f.ops.length;
		for (i in from...to) {
			var s = module.resolveSymbol(fidx, i);
			out.push('@$i [${s.line}] +0x${Format.hex(jit.getCodePos(fidx,i).sub(start)).toUpperCase()} ${f.ops[i]}');
		}
		return out;
	}

	public function getCurrentClass():Null<String> {
		var frame = virtualAt(currentStackFrame);
		if (frame == null) return null;
		var s = currentStack[frame.raw];
		if (s.fidx == Eval.TRAMPOLINE_FIDX)
			return null;
		var owner = s.module == null ? module : s.module;
		if (frame.inlined != 0) {
			// the class of the inlined function, when it has statics to show
			var path = owner.inlineName(s.fidx, frame.inlined).split(".");
			path.pop();
			if (path.length == 0) return null;
			var name = path.join(".");
			var last = path.pop() ?? "";
			path.push("$" + last);
			return owner.resolveType(path.join(".")) == null ? null : name;
		}
		var ctx = owner.getMethodContext(s.fidx);
		if (ctx == null)
			return null;
		var name = ctx.obj.name;
		return name.split("$").join("");
	}

	public function getClassStatics(cl:String):Array<String> {
		var v = getValue(cl, true);
		if (v == null)
			throw new Exception("No such class " + cl);
		var fields = eval.getFields(v) ?? [];
		fields.remove("__name__");
		fields.remove("__type__");
		fields.remove("__meta__");
		fields.remove("__implementedBy__");
		fields.remove("__constructor__");
		return fields;
	}

	function wait(onSingleStep = false, onEvalCall = false, onPause = false):Api.WaitResult {
		var cmd:{r:Api.WaitResult, tid:Int} = {r: Timeout, tid: 0};
		var condition:Null<String> = null;
		var hit:Null<InstalledBreakpoint> = null;
		watchBreak = null;
		while (true) {
			cmd = api.wait(customTimeout == null ? 1000 : Math.ceil(customTimeout * 1000));
			if (cmd.r != Timeout && cmd.r != Handled)
				DebugTrace.write("debugger", "native_wait", new JsonRecord().text("result", '${cmd.r}')
					.int("thread", cmd.tid));

			if (cmd.r == Breakpoint && !onEvalCall && cmd.tid == steppingThread
				&& (jit.isCodePtr(nextStep) || onSingleStep)) {
				// On Linux, singlestep is not reset
				cmd.r = SingleStep;
				singleStep(cmd.tid, false);
			}

			if (DEBUG) switch (cmd.r) {
				case Error:
					trace("**** ERROR ****");
				case Breakpoint:
					trace("BREAK");
				case SingleStep:
					trace("STEP");
				case Exit:
					trace("EXIT");
				case Handled, Timeout:
				default:
					trace(cmd.r);
			}

			var tid = cmd.tid;
			switch (cmd.r) {
				case Timeout, Handled:

					if (customTimeout != null)
						return cmd.r;

				case Interrupted:
					// no trap ran: reported as the breakpoint a pause is to its caller
					cmd.r = Breakpoint;
					break;
				case Breakpoint:
					var codePos = getCodePos(tid).offset(-jit.arch.trapSize);
					// The end of an evaluated call, which may be written where a breakpoint is: no hit of that one, whose code
					// would be put back over the call's and the instruction pointer moved before its end.
					if (codePos == callTrap)
						break;
					// a breakpoint hit ahead of the pause asked for: the thread goes back before it, to hit it again, and the
					// pause's own stop is still to come
					if (onPause && breakPoints.any(function(b) return b.codePos == codePos)) {
						setReg(tid, Eip, codePos);
						stoppedThread = tid;
						resume();
						continue;
					}
					DebugTrace.write("debugger", "trap_received", new JsonRecord().int("thread", tid)
						.text("address", codePos.toString())
						.bool("known", breakPoints.any(function(b) return b.codePos == codePos)));
					var matched = false;
					for (b in breakPoints) {
						var saved = b.saved;
						if (b.codePos == codePos && saved != null) {
							condition = b.condition;
							hit = b;
							matched = true;
							// restore code
							setAsm(codePos, saved);
							// move backward
							setReg(tid, Eip, codePos);
							singleStep(tid);
							nextStep = codePos;
							break;
						}
					}
					if (!matched && removedBreakPoints.exists(codePos.toString())) {
						// A thread hit the trap just before this breakpoint was cleared and its original instruction restored;
						// rewind past the trap size so execution continues at the restored instruction rather than mid-opcode.
						setReg(tid, Eip, codePos);
						stoppedThread = tid;
						resume();
						continue;
					}
					break;
				case SingleStep:
					// restore our breakpoint
					if (jit.isCodePtr(nextStep)) {
						setAsm(nextStep, jit.arch.trap);
						nextStep = Pointer.make(0, 0);
					} else if (watches.length > 0) {

						// check if we have a break on a watchpoint
						var dr6 = api.readRegister(tid, Dr6);
						var watchBits = dr6.toInt() & 15;
						if (watchBits != 0) {
							for (w in watches)
								for (r in w.regs)
									if (watchBits & (1 << HW_REGS.indexOf(r.r)) != 0) {
										watchBreak = w.addr;
										break;
									}
							api.writeRegister(tid, Dr6, Pointer.make(0, 0));
							if (watchBreak != null) {
								cmd.r = Watchbreak;
								break;
							}
						}

					}
					stoppedThread = tid;
					if (onSingleStep)
						return SingleStep;
					resume();
				case Exit:
					processExit = true;
					break;
				case Error, Watchbreak, StackOverflow:
					break;
			}
		}
		stoppedThread = cmd.tid;

		// an exited process has no threads or stack left to read
		if (cmd.r == Exit)
			return Exit;

		// Do not overwrite stack on evalCall
		if (onEvalCall)
			return cmd.r;

		// in thread-disabled we don't know the main thread id in HL:
		// first stop is on a special thread in windows
		// wait for second stop with is user-specific
		if (mainThread == 0)
			mainThread = -1;
		else if (mainThread == -1)
			mainThread = cmd.tid;

		readThreads();
		prepareStack(cmd.r == Watchbreak);
		eval.onBeforeBreak();
		var depth = hit == null ? null : hit.depth;
		if (depth != null) showInlineDepth(depth);

		// if breakpoint has a condition, try to evaluate and do not actually break on false
		if (!onSingleStep && !onEvalCall && !onPause && condition != null) {
			try {
				var value = getValue(condition);
				if (value != null) {
					switch (value.v) {
						case VBool(b) if (!b): return Handled;
						default:
					}
				}
			} catch (e:Exception) {
				trace("Can't evaluate condition (" + condition + ") for breakpoint: " + e.message);
			}
		}
		return cmd.r;
	}

	public function getThreadName(id:Int):String {
		var t = threads.get(id);
		return t == null || t.name == null ? "Thread " + id : t.name + ":" + id;
	}

	function readThreads() {
		threads = new Map();
		var abi = HlRuntimeAbi.forAlign(jit.align);
		var targetAbi = HlRuntimeAbi.targetAbi(jit.align, jit.arch, jit.isWinCall);
		var count = eval.readI32(jit.threads.offset(abi.threadsInfoCount));
		var tinfos = eval.readPointer(jit.threads.offset(abi.threadsInfoThreads));
		var flagsPos = abi.threadInfoFlags;
		var excPos = abi.threadInfoExcValue;
		var excTrapPos = abi.threadInfoTrapCurrent;
		var trapPcOffset = abi.trapCtxPcOffset(targetAbi);
		var excStackCountPos = abi.threadInfoExcStackCount;
		var excStackPos = abi.threadInfoExcStackOffset(jit.hlVersion, targetAbi);
		var namePos = jit.hlVersion >= 1.13 ? abi.threadInfoName : -1;
		var breakPos = abi.threadInfoBreakRipOffset(jit.hlVersion, targetAbi);
		for (i in 0...count) {
			var tinf = eval.readPointer(tinfos.offset(jit.align.ptr * i));
			var tid = eval.readI32(tinf.offset(abi.threadInfoId));
			var flags = eval.readI32(tinf.offset(flagsPos));
			if (flags & HlRuntimeAbi.THREAD_INVISIBLE != 0) continue; // invisible
			if (tid == 0)
				tid = mainThread;
			else if (mainThread <= 0)
				mainThread = tid;
			var name:Null<String> = null;
			if (namePos >= 0) {
				var tname = eval.readMem(tinf.offset(namePos), HlRuntimeAbi.THREAD_NAME_SIZE).readStringUTF8();
				if (tname != "")
					name = tname;
			}
			var trapCtx = eval.readPointer(tinf.offset(excTrapPos));
			var t:DebuggedThread = {
				id: tid,
				stackTop: eval.readPointer(tinf.offset(abi.threadInfoStackTop)),
				exception: flags & HlRuntimeAbi.EXC_IS_THROW == 0 ? null : tinf.offset(excPos),
				exceptionStack: flags & HlRuntimeAbi.EXC_RETHROW == 0 ? null
					: readVMExceptionStack(tinf.offset(excStackPos), eval.readI32(tinf.offset(excStackCountPos))),
				exceptionTrap: trapCtx.isNull() || trapPcOffset < 0
					? null : eval.readPointer(trapCtx.offset(trapPcOffset)),
				breakContext: readBreakContext(tinf.offset(breakPos)),
				name: name
			};
			threads.set(tid, t);
		}
		// Keep non-VM stopping OS threads (such as Windows DebugBreakProcess / attach break threads) out of the
		// VM thread table whenever real HL threads exist; fall back to currentThread only if no VM thread is listed.
		if (!threads.keys().hasNext() && currentThread != 0)
			threads.set(currentThread, {id: currentThread, stackTop: null, exception: null, name: null});
	}

	function readBreakContext(base:Pointer):Null<BreakContext> {
		if (jit.hlVersion < 2)
			return null;
		var abi = HlRuntimeAbi.forAlign(jit.align);
		var rip = eval.readPointer(base);
		if (rip.isNull() || !jit.isCodePtr(rip))
			return null;
		return {
			rip: rip,
			regs: [for (i in 0...HlRuntimeAbi.BREAK_REGS) eval.readPointer(base.offset(abi.breakRegOffset(i)))]
		};
	}

	function readVMExceptionStack(base:Pointer, count:Int):Array<StackRawInfo> {
		var stack = [];
		if (count <= 0 || count >= HlRuntimeAbi.EXC_MAX_STACK || base.isNull())
			return stack;
		for (i in 0...count) {
			var codePtr = eval.readPointer(base.offset(i * jit.align.ptr));
			var e = jit.resolveAsmPos(codePtr);
			if (e != null)
				stack.push(e);
		}
		return [for (s in stack) if (isValidRaw(s)) s];
	}

	function prepareStack(isWatchbreak = false):Void {
		currentStackFrame = 0;
		currentStack = makeStack(currentThread, isWatchbreak);
		var t = threads.get(currentThread);
		var brk = t == null ? null : t.breakContext;
		eval.breakRegs = brk == null ? null : brk.regs;
		eval.nativeBreak = brk == null && stoppedThread != null && jit.resolveAsmPos(getCodePos(currentThread)) == null;
	}

	function skipFunction(fidx:Int, owner:Module):Bool {
		var ctx = owner.getMethodContext(fidx);
		var name = ctx == null
			? Paths.withoutExtension(Paths.withoutDirectory(owner.resolveSymbol(fidx, 0).file))
			: ctx.obj.name.split(".")[0];
		name = name.removePrefix("$");
		return IGNORED_ROOTS.contains(name);
	}

	/** The frame, called in `frame` itself, that the code at `pos` is in, or 0 when it is `frame`'s own code or outside it. **/
	function calledInlineFrame(owner:Module, fidx:Int, pos:Int, frame:Int):Int {
		var at = owner.inlineFrameAt(fidx, pos);
		while (at != frame && at != 0) {
			var parent = owner.inlineParent(fidx, at);
			if (parent == frame) return at;
			at = parent;
		}
		return 0;
	}

	/** Whether stepping into passes over the inlined `frame`, as it does a call of the standard library. **/
	function skipInlined(owner:Module, fidx:Int, frame:Int):Bool {
		var name = owner.inlineName(fidx, frame).split(".")[0];
		return IGNORED_ROOTS.contains(name.removePrefix("$"));
	}

	public function getStepInTargets(frame:Int = 0):Array<{pos:Int, label:String}> {
		if (frame != 0) return [];
		var s = frameAt(frame);
		if (s == null || s.fidx == Eval.TRAMPOLINE_FIDX) return [];
		var owner = s.module == null ? module : s.module;
		var shown = shownInlineFrame(0);
		var graph = owner.getGraph(s.fidx), origin = owner.resolveFrame(s.fidx, s.fpos, shown);
		var todo = [s.fpos], seen = new Map<Int, Bool>(), targets = [], inlinedSeen = new Map<Int, Bool>();
		while (todo.length > 0) {
			var pos = todo.pop() ?? break;
			if (seen.exists(pos)) continue;
			seen.set(pos, true);
			if (!owner.isInInlineFrame(s.fidx, pos, shown)) continue;
			var symbol = owner.resolveFrame(s.fidx, pos, shown);
			if (pos != s.fpos && ((symbol.flags & 1) != 0 || symbol.file != origin.file || symbol.line != origin.line))
				continue;
			var inlined = calledInlineFrame(owner, s.fidx, pos, shown);
			if (inlined != 0) {
				// an inlined call, whose own calls are not this frame's
				if (!inlinedSeen.exists(inlined) && !skipInlined(owner, s.fidx, inlined)) {
					var name = owner.inlineName(s.fidx, inlined).split(".").pop() ?? "";
					targets.push({pos: pos, label: name + " at " + symbol.line + ":" + symbol.column});
				}
				inlinedSeen.set(inlined, true);
				for (next in graph.getNextPos(pos)) todo.push(next);
				continue;
			}
			switch (graph.control(pos)) {
				case CCall(findex):
					var label = "dynamic call";
					if (findex >= 0) {
						var target = owner.functionsIndexes.get(findex);
						if (target == null || target >= owner.code.functions.length || skipFunction(target, owner)) {
							for (next in graph.getNextPos(pos)) todo.push(next);
							continue;
						}
						label = owner.getFunctionDisplayName(target);
					}
					targets.push({pos: pos, label: label + " at " + symbol.line + ":" + symbol.column});
				default:
			}
			for (next in graph.getNextPos(pos)) todo.push(next);
		}
		targets.sort(function(a, b) return a.pos - b.pos);
		return targets;
	}

	public function stepIntoTarget(pos:Int):Api.WaitResult {
		for (target in getStepInTargets()) if (target.pos == pos) return step(Into, pos);
		return step(Next);
	}

	public function step(mode:StepMode, ?targetPos:Int):Api.WaitResult {
		var tid = currentThread;
		var s = frameAt(0);
		var depth = currentStack.length;
		var onException = hasException();

		// no frame to step from: the caller lets the program go on, which may not stop for a long while
		if (s == null || s.fidx == Eval.TRAMPOLINE_FIDX || onException) {
			if (DEBUG) trace("Step not supported, continue.");
			return Handled;
		}

		// The frame's own module: one loaded at run time has functions and code of its own.
		var owner = s.module ?? module, ownerJit = s.jit ?? jit;
		// the frame stepped from: the innermost one shown, which calls inlined into it may be deeper than
		var shown = shownInlineFrame(0), level = owner.inlineDepth(s.fidx, shown);
		// the inlined call stepped into, when the target is one
		var target = targetPos == null ? 0 : calledInlineFrame(owner, s.fidx, targetPos, shown);
		var here = calledInlineFrame(owner, s.fidx, s.fpos, shown);
		if (mode == Into && here != 0
			&& (targetPos == null ? !skipInlined(owner, s.fidx, here) : target == here)) {
			// into a call inlined here: its code is where the thread already is, so only its frame is shown
			showInlineDepth(level + 1);
			currentStackFrame = 0;
			afterStep = true;
			return Breakpoint;
		}
		var orig = owner.resolveFrame(s.fidx, s.fpos, shown);
		var graph = owner.getGraph(s.fidx);
		var marked = new Map<Int, Null<InstalledBreakpoint>>();
		var currentCodePos = getCodePos(tid);
		var onBreakPoint = false;
		var immediateProcess = false;

		for (b in breakPoints)
			if (b.fid == s.fidx && (b.jit == null || b.jit == ownerJit)) {
				if (b.pos == s.fpos) {
					onBreakPoint = true;
				} else
					marked.set(b.pos, null);
			}

		// Add trap breakpoint if current trap is not in current function
		var stepped = threads.get(tid);
		var trap = stepped == null ? null : stepped.exceptionTrap;
		if (trap != null) {
			var e = jit.resolveAsmPos(trap);
			if (e != null && e.fidx != s.fidx) {
				var old = getAsm(trap);
				var bp:InstalledBreakpoint = {fid: -4, pos: e.fpos, codePos: trap, saved: old, condition: null};
				breakPoints.push(bp);
				marked.set(-1, bp);
				setAsm(trap, jit.arch.trap);
			}
		}

		var todo = [s.fpos];
		while (todo.length > 0) {
			var pos = todo.pop() ?? break;
			if (marked.exists(pos))
				continue;
			var within = owner.isInInlineFrame(s.fidx, pos, shown);
			// the depth the stop shows: that of the frame stepped from, of the one it was called in once left, or of a call
			// inlined into it that stepping into enters
			var stopAt = level;
			var l = orig;
			if (within)
				l = owner.resolveFrame(s.fidx, pos, shown);
			else {
				stopAt = level - 1;
				l = owner.resolveFrame(s.fidx, pos, owner.inlineParent(s.fidx, shown));
			}
			var called = within && mode == Into ? calledInlineFrame(owner, s.fidx, pos, shown) : 0;
			var entered = called != 0 && (targetPos == null ? !skipInlined(owner, s.fidx, called) : called == target);
			if (entered) stopAt = level + 1;
			var c = graph.control(pos);
			var hasSpans = orig.start >= 0 && l.start >= 0;
			var sourceChange = mode == Into && hasSpans
				? l.file != orig.file || l.sourceHash != orig.sourceHash || l.start != orig.start || l.end != orig.end
				: l.file != orig.file || l.line != orig.line;
			var lineChange = (l.flags & 1) == 0 && !c.match(CCatch | CJAlways(_))
				&& (targetPos == null ? !within || entered || mode != Out && sourceChange : entered);
			switch (c) {
				case CCall(f) if (f >= 0 && mode == Into):
					// skip calls to std library
					var fid = owner.functionsIndexes.get(f);
					if (fid == null || fid >= owner.code.functions.length /* native */|| skipFunction(fid, owner))
						c = CNo;
				default:
			}
			if (targetPos != null && c.match(CCall(_)) && pos != targetPos) c = CNo;
			if (lineChange || c == CRet || (mode == Into && c.match(CCall(_)))) {
				var codePos = ownerJit.getCodePos(s.fidx, pos);
				var old = getAsm(codePos);
				var bp:InstalledBreakpoint = {
					fid: lineChange ? -1 : (c == CRet ? -2 : -3),
					pos: pos,
					codePos: codePos,
					saved: old,
					condition: null
				};
				if (lineChange) bp.depth = stopAt;
				breakPoints.push(bp);
				marked.set(pos, bp);
				if (codePos == currentCodePos && onBreakPoint) {
					immediateProcess = true;
					bp.saved = null;
				} else
					setAsm(codePos, jit.arch.trap);
				// if we are on same op but after the call (after returning from a finish)
				if (c.match(CCall(_)) && codePos.isBelow(currentCodePos))
					todo.push(pos + 1);
				continue;
			}
			if (!c.match(CNo | CCall(_)))
				marked.set(pos, null);
			for (p in graph.getNextPos(pos))
				todo.push(p);
		}
		function cleanup() {
			for (bp in marked)
				if (bp != null) {
					if (bp.saved == null)
						breakPoints.remove(bp);
					else
						removeBP(bp);
				}
		}
		if (!immediateProcess) {
			while (true) {
				resume();
				var r = wait();
				if (r != Exit && currentStack.length == 0)
					r = wait();
				if ((r != Breakpoint && r != SingleStep) || currentThread != tid || currentStack.length == 0
					|| currentStack[0].fidx != s.fidx) {
					cleanup();
					return r;
				}
				// fix recursive methods that are breaking on the inner function
				if ((mode == Out || mode == Next) && currentStack.length > depth) {
					var isRecursive = false;
					for (b in breakPoints)
						if ((b.fid == -2 || b.fid == -1) && nextStep == b.codePos) {
							isRecursive = true;
							break;
						}
					if (isRecursive) {
						if (DEBUG) trace("RECURSIVE");
						continue;
					}
				}
				break;
			}
		}
		// execute until the end of Call/Ret if we stopped on it !
		for (b in breakPoints) {
			if (nextStep != b.codePos || b.fid >= -1) continue;
			var isRet = b.fid == -2;
			while (true) {
				var returning = atReturn(getReg(tid, Eip));
				singleStep(tid);
				resume();
				var r = wait(true);
				if (r != SingleStep || currentThread != tid) {
					// another thread stopped first: this one's step is abandoned
					if (currentThread != tid) singleStep(tid, false);
					break;
				}
				var st = lastOf(makeStack(tid, false, 1));
				if (isRet) {
					if (returning) {
						if (st == null) {
							// ret on final main() ? - run till exit
							prepareStack();
							if (currentStack.length == 0) {
								resume();
								return wait();
							}
						}
						break;
					}
				} else {
					// call : wait we changed line !
					if (st != null && (st.fidx != s.fidx || st.fpos != b.pos)) break;
				}
			}
			// in case we singleStepped !
			prepareStack();
			// a function entered shows its own frame, even where it begins with an inlined call
			if (!isRet && currentStack.length > depth) showInlineDepth(0);
			break;
		}
		cleanup();
		afterStep = true;
		return Breakpoint;
	}

	function isCallerOf(caller:StackRawInfo, callee:Null<StackRawInfo>):Bool {
		if (callee == null)
			return true;
		var owner = caller.module ?? module;
		var f = owner.code.functions[caller.fidx];
		if (f == null)
			return true;
		var graph = owner.getGraph(caller.fidx);
		for (pos in [caller.fpos, caller.fpos - 1]) {
			if (pos < 0 || pos >= f.ops.length)
				continue;
			switch (graph.control(pos)) {
				case CCall(-1):
					return true;
				case CCall(findex):
					if (owner.functionsIndexes.get(findex) == callee.fidx)
						return true;
				default:
			}
		}
		return false;
	}

	function makeStack(tid:Int, isWatchbreak:Bool, max = 0):Array<StackRawInfo> {
		var stack:Array<StackRawInfo> = [];
		var tinf = threads.get(tid);
		var stackTop = tinf == null ? null : tinf.stackTop;
		if (tinf == null || stackTop == null)
			return stack;
		var brk = tinf.breakContext;
		var esp = brk == null ? getReg(tid, Esp) : brk.regs[(Eval.NativeReg.Esp:Eval.NativeReg).toInt()];
		var ebp = brk == null ? getReg(tid, Ebp) : brk.regs[(Eval.NativeReg.Ebp:Eval.NativeReg).toInt()];
		var size = stackTop.sub(esp) + jit.align.ptr;
		if (size < 0) size = 0;
		var memBase = esp.offset(-jit.align.ptr);
		var whole = tryReadMem(memBase, size);
		if (whole == null) {
			var skip = findReadableBase(memBase, size);
			if (skip >= size)
				throw new Exception("Failed to read stack @" + memBase.toString() + "[" + size + "]");
			memBase = memBase.offset(skip);
			size -= skip;
			whole = readMem(memBase, size);
		}
		final mem = whole;
		var prologPos = esp.sub(memBase) - jit.align.ptr;

		var eip = brk == null ? getReg(tid, Eip) : brk.rip;
		var asmPos = eip;
		if (isWatchbreak || brk != null)
			asmPos = asmPos.offset(-1);
		var e = jit.resolveAsmPos(asmPos);
		var inProlog = false;
		var exc = getException();
		var isExcCantCast = false;
		if (exc != null) {
			switch (exc.v) {
				case VString(v, _):
					if (v.startsWith("Can't cast "))
						isExcCantCast = true;
				default:
			}
		}

		//trace(eip,"0x"+api.readByte(eip, 0), e);

		if (e != null && !isValidRaw(e))
			e = null;

		// if we are on ret, our EBP is wrong, so let's ignore this stack part; ARM64 has the caller in its link register there,
		// and before the frame is set up
		var inLinkRegister = false;
		if (e != null && brk == null) {
			if (jit.arch == Arm64) {
				inLinkRegister = CpuArch.isArm64Frameless(api.read32(eip), e.fpos < 0);
				if (inLinkRegister)
					e = null;
			} else if (atReturn(eip))
				e = null;
		}

		if (e != null) {
			if (e.fpos < 0 && jit.is64) {
				// we can't consider being in a function while we are in the prolog
				// because our regs args have not yet been stored on stack
				e = null;
			} else if (e.fpos < 0) {
				// we are in function prolog
				var ownerJit = e.jit == null ? jit : e.jit;
				var delta = ownerJit.getFunctionPos(e.fidx).sub(asmPos);
				e.fpos = 0;
				if (delta == 0)
					e.ebp = esp.offset(-jit.align.ptr); // not yet pushed ebp
				else
					e.ebp = esp;
				inProlog = true;
			} else
				e.ebp = ebp;
			if (e != null)
				stack.push(e);
		}

		// when requiring only top level stack, do not look further if we are in a C function
		// because we need to step so we don't want false positive
		if (max == 1) return stack;

		if (inLinkRegister) {
			var ret = jit.arch.codeAddress(getReg(tid, Api.Register.makeCpu(30)));
			var caller = jit.resolveAsmPos(ret.offset(-1));
			if (caller != null && caller.fpos >= 0 && isValidRaw(caller)) {
				caller.ebp = ebp;
				stack.push(caller);
			}
		}

		inline function readStack(p:Pointer):Null<Pointer> {
			var offset = p.sub(memBase);
			return offset < 0 || offset + jit.align.ptr > size ? null : mem.getPointer(offset, jit.align);
		}

		function fromNative(f:StackRawInfo) {
			if (f.ebp == null)
				return true;
			var ret = readStack(f.ebp.offset(jit.align.ptr));
			if (ret == null)
				return true;
			var e = jit.resolveAsmPos(jit.arch.codeAddress(ret));
			return e == null || !isValidRaw(e);
		}

		// similar to module/module_capture_stack
		if (is64) {
			// On Unix x86-64/ARM64, both C (-fno-omit-frame-pointer) and JIT keep a standard [fp+0]=saved_fp,
			// [fp+ptr]=ret_addr frame-pointer chain. When stopped inside native code (e.g. hl_debug_break in hl_throw),
			// walking the live chain first avoids stale JIT frames left on the stack by earlier calls (such as
			// `new Exception` -> `StackTrace.takeFrames`), matching module_capture_stack in vendor/hashlink/src/module.c.
			var scanStart = 0;
			if (e == null && !jit.isWinCall && !ebp.isBelow(esp) && ebp.isBelow(stackTop)) {
				var fp = ebp;
				var cleanEnd = false;
				while (!fp.isBelow(esp) && fp.isBelow(stackTop)) {
					var nextFp = readStack(fp);
					var ret = readStack(fp.offset(jit.align.ptr));
					if (ret != null) {
						var f = jit.resolveAsmPos(jit.arch.codeAddress(ret).offset(-1));
						if (f != null && f.fpos >= 0 && isValidRaw(f) && isCallerOf(f, lastOf(stack))) {
							f.ebp = nextFp;
							stack.push(f);
							if (max > 0 && stack.length >= max) return stack;
						}
					}
					if (nextFp == null || nextFp.isNull()) {
						cleanEnd = true;
						break;
					}
					if (!nextFp.isAbove(fp) || !nextFp.isBelow(stackTop))
						break;
					fp = nextFp;
				}
				if (stack.length > 0 && cleanEnd)
					return [for (s in stack) if (s.fidx == Eval.TRAMPOLINE_FIDX || isValidRaw(s)) s];
				if (stack.length > 0) {
					var off = fp.sub(memBase) >> 3;
					if (off > 0) scanStart = off + 2;
				}
			}
			// on windows x64, we can't guarantee a stack pointer for our native funs...
			var skipFirstCheck = (e == null && jit.isWinCall);
			var trampoline = jit.trampoline;
			var atGap = (stack.length == 0) || fromNative(stack[stack.length - 1]);
			for (i in scanStart...(size >> 3) - 1) {
				var val = mem.getPointer(i << 3, jit.align);
				if (atGap && trampoline != null && val == trampoline.marker) {
					var slot = memBase.offset(i << 3);
					var frameEbp = readStack(slot.offset(trampoline.rbpOffset));
					var callSite = readStack(slot.offset(trampoline.callOffset));
					if (frameEbp != null && callSite != null && frameEbp.isAbove(esp) && frameEbp.isBelow(stackTop)) {
						var e = jit.resolveAsmPos(callSite.offset(-1));
						if (e != null && e.fpos >= 0 && isValidRaw(e)) {
							e.ebp = frameEbp;
							stack.push({
								fidx: Eval.TRAMPOLINE_FIDX,
								fpos: 0,
								codePos: val,
								ebp: slot,
								jit: null,
								module: null
							});
							stack.push(e);
							atGap = fromNative(e);
							skipFirstCheck = false;
							if (max > 0 && stack.length >= max) return stack;
							continue;
						}
					}
				}
				if ((val.isAbove(esp) && val.isBelow(stackTop)) || (inProlog && (i << 3) == prologPos)
					|| skipFirstCheck) {
					var codePtr = jit.arch.codeAddress(skipFirstCheck ? val : mem.getPointer((i + 1) << 3, jit.align));
					var e = jit.resolveAsmPos(codePtr);
					if (e != null && e.fpos >= 0 && isCallerOf(e, lastOf(stack))) {
						if (skipFirstCheck) {
							e.ebp = ebp;
							// this ebp might not be good, so let's look for
							// the first potential ebp backup starting after our esi
							var validEsp = esp.offset(i << 3);
							if (ebp.isBelow(validEsp) || ebp.isAbove(stackTop)) {
								var guessed = ebp;
								var k = i - 1;
								if (isExcCantCast && is64 && jit.isWinCall) {
									// Only do this for can't cast, as Null access .xxx has RSP+10h valid but is wrong
									// look first at saved RBP at prev RSP+10h
									var val2 = mem.getPointer((i + 2) << 3, jit.align); // Can't cast xxx to i32
									var val4 = mem.getPointer((i + 4) << 3, jit.align); // Can't cast xxx to obj (e.g String)
									var val:Null<Pointer> = null;
									if (val2.isAbove(validEsp) && val2.isBelow(stackTop)) val = val2;
									if (val4.isAbove(validEsp) && val4.isBelow(stackTop)) val = val4;
									if (val != null) {
										guessed = val;
										k = -1;
									}
								}
								var first = true;
								while (k > 0) {
									var val = mem.getPointer((k--) << 3, jit.align);
									if (val.isAbove(validEsp) && val.isBelow(stackTop)) {
										var code = readMem(val.offset(jit.align.ptr), jit.align.ptr).getPointer(0,
											jit.align);
										if (!jit.isCodePtr(code)) continue;
										if (first || val.isBelow(guessed)) {
											guessed = val;
											first = false;
										}
									}
								}
								e.ebp = guessed;
							}
							skipFirstCheck = false;
						} else
							e.ebp = val;
						var prev = lastOf(stack);
						var previousEbp = prev == null ? null : prev.ebp, frameEbp = e.ebp;
						var ordered = previousEbp == null || frameEbp != null && frameEbp.isAbove(previousEbp);
						if (!ordered && !(inProlog && (i << 3) == prologPos)) continue;
						stack.push(e);
						atGap = fromNative(e);
						if (max > 0 && stack.length >= max) return stack;
					}
				}
			}
		} else {
			var stackBottom = esp.toInt();
			var stackEnd = stackTop.toInt();
			for (i in 0...size >> 2) {
				var val = mem.getI32(i << 2);
				if (val > stackBottom && val < stackEnd || (inProlog && (i << 2) == prologPos)) {
					var codePtr = mem.getPointer((i + 1) << 2, jit.align);
					var e = jit.resolveAsmPos(codePtr);
					if (e != null && e.fpos >= 0) {
						e.ebp = Pointer.make(val, 0);
						stack.push(e);
						if (max > 0 && stack.length >= max) return stack;
					}
				}
			}
		}

		return [for (s in stack) if (s.fidx == Eval.TRAMPOLINE_FIDX || isValidRaw(s)) s];
	}

	function frameAt(index:Int):Null<StackRawInfo>
		return index < 0 || index >= currentStack.length ? null : currentStack[index];

	static function lastOf(stack:Array<StackRawInfo>):Null<StackRawInfo>
		return stack.length == 0 ? null : stack[stack.length - 1];

	function get_stackFrameCount() return virtualFrames().length;

	public function getBackTrace():Array<StackInfo> {
		return [for (frame in virtualFrames()) stackInfo(currentStack[frame.raw], frame.inlined)];
	}

	public function getStackFrame(?frame:Int):StackInfo {
		var found = virtualAt(frame ?? currentStackFrame);
		if (found == null)
			return unknownFrame("???", Pointer.NULL);
		return stackInfo(currentStack[found.raw], found.inlined);
	}

	/** A frame of a place without source. **/
	function unknownFrame(file:String, ebp:Null<Pointer>):StackInfo
		return {
			file: file,
			line: 0,
			column: 0,
			endLine: 0,
			endColumn: 0,
			sourceHash: 0,
			start: -1,
			end: -1,
			ebp: ebp,
			context: null,
			functionName: null
		};

	public function getClosureStack(value:Value.ValueRepr):Array<StackInfo> {
		var stack = eval.getClosureStack(value);
		var out = [];
		for (ptr in stack) {
			var e = jit.resolveAsmPos(ptr);
			if (e == null || e.fpos < 0) continue;
			var owner = e.module == null ? module : e.module;
			if (!owner.isValid(e.fidx, e.fpos)) continue;
			e.ebp = null;
			out.push(stackInfo(e, owner.inlineFrameAt(e.fidx, e.fpos)));
		}
		return out;
	}

	/** What the frame `inlined` of `f` is at: its own function's code, or the call inlined under it. **/
	function stackInfo(f:StackRawInfo, inlined:Int):StackInfo {
		if (f.fidx == Eval.TRAMPOLINE_FIDX)
			return unknownFrame(NATIVE_FRAME, f.ebp);
		var owner:Module = f.module == null ? module : f.module;
		var s = owner.resolveFrame(f.fidx, f.fpos, inlined);
		return {
			file: s.file,
			line: s.line,
			column: s.column,
			endLine: s.endLine,
			endColumn: s.endColumn,
			sourceHash: s.sourceHash,
			start: s.start,
			end: s.end,
			ebp: f.ebp,
			context: inlined == 0 ? owner.getMethodContext(f.fidx) : null,
			functionName: inlined == 0 ? owner.getFunctionDebugName(f.fidx) : owner.inlineName(f.fidx, inlined)
		};
	}

	function setContext(global:Bool) {
		var frame = virtualAt(currentStackFrame);
		if (frame == null) return false;
		var cur = currentStack[frame.raw];
		if (cur.fidx == Eval.TRAMPOLINE_FIDX) return false;
		var ownerModule = cur.module == null ? module : cur.module;
		var ownerJit = cur.jit == null ? jit : cur.jit;
		var ownerEval = evalByModule.get(ownerModule);
		if (ownerEval == null) ownerEval = makeEval(ownerModule, ownerJit);
		ownerEval.useMappings(ownerJit);
		eval = ownerEval;
		eval.currentThread = currentThread;
		eval.globalContext = global;
		var children = [for (i in 0...frame.raw) currentStack[frame.raw - 1 - i]];
		eval.setContext(cur.fidx, cur.fpos, ownerJit.getNativeCodePos(cur.codePos), cur.ebp, children,
			inlineScope(cur, frame.inlined));
		return true;
	}

	public function getValue(expr:String, global = false):Null<Value> {
		if (!setContext(global))
			return null;
		var v = eval.eval(expr);
		eval.globalContext = false;
		return v;
	}

	public function setValue(expr:String, value:String, global = false):Null<Value> {
		if (!setContext(global))
			return null;
		return eval.setValue(expr, value);
	}

	public function getRef(expr:String, global = false):Null<Address> {
		if (!setContext(global))
			return null;
		var v = eval.ref(expr);
		eval.globalContext = global;
		return v;
	}

	public function getWatches() {
		return [for (w in watches) w.addr];
	}

	public function watch(a:Address, forReadWrite = false):WatchPoint {
		var size = jit.align.typeSize(a.t);
		var availableRegs = HW_REGS.copy();
		for (w in watches)
			for (r in w.regs)
				availableRegs.remove(r.r);
		var w:WatchPoint = {
			addr: a,
			regs: [],
			forReadWrite: forReadWrite
		};
		var offset = 0;
		var bitSize = [1, 2, 8, 4];
		while (size > 0) {
			var r = availableRegs.shift();
			if (r == null)
				throw new Exception("Not enough hardware register to watch: remove previous watches");
			var v = if (size >= 8) 2 else if (size >= 4) 3 else if (size >= 2) 1 else 0;
			w.regs.push({r: r, offset: offset, bits: v});
			var delta = bitSize[v];
			size -= delta;
			offset += delta;
		}
		watches.push(w);
		syncDebugRegs();
		return w;
	}

	public function unwatch(a:Address) {
		for (w in watches)
			if (w.addr == a) {
				watches.remove(w);
				syncDebugRegs();
				return true;
			}
		return false;
	}

	function syncDebugRegs() {
		var wasPaused = false;
		if (stoppedThread == null) {
			pause();
			wasPaused = true;
		}
		var dr7 = 0x100;
		for (w in watches) {
			for (r in w.regs) {
				var rid = HW_REGS.indexOf(r.r);
				dr7 |= 1 << (rid * 2);
				dr7 |= ((w.forReadWrite ? 3 : 1) | (r.bits << 2)) << (16 + rid * 4);
			}
		}
		api.writeRegister(currentThread, Dr7, Pointer.make(dr7, 0));
		for (w in watches)
			for (r in w.regs)
				api.writeRegister(currentThread, r.r, w.addr.ptr.offset(r.offset));
		if (wasPaused)
			resume();
	}

	function getCodePos(tid:Int):Pointer {
		return getReg(tid, Eip);
	}

	public function resume():Void {
		hiddenInline = 0;
		var stoppedThread = this.stoppedThread;
		if (stoppedThread == null)
			throw new Exception("No thread stopped");
		if (DEBUG) trace("RUN " + jit.codePtrToString(getCodePos(currentThread)));
		// a thread stepping past a breakpoint whose original byte is back runs alone, so no other thread runs through it
		var alone = jit.isCodePtr(nextStep) && steppingThread == stoppedThread;
		if (!(alone ? api.resumeAlone(stoppedThread) : api.resume(stoppedThread)) && !processExit)
			throw new Exception("Could not resume " + stoppedThread);
		this.stoppedThread = null;
		watchBreak = null;
	}

	/** Whether the program has not ended. **/
	public function targetAlive():Bool
		return api.alive();

	/**
	 * Takes the debugger's traps out of a program that is to go on without it: a breakpoint left in its code, a trap flag, a
	 * watched address or a stop on exceptions would end it.
	 */
	public function release():Void {
		if (processExit || !api.alive())
			return;
		if (stoppedThread == null)
			pause();
		var index = breakPoints.length;
		while (--index >= 0) {
			var bp = breakPoints[index];
			if (bp.saved != null)
				removeBP(bp);
			else
				breakPoints.remove(bp);
		}
		if (steppingThread != null)
			singleStep(steppingThread, false);
		nextStep = Pointer.NULL;
		if (watches.length > 0) {
			watches.truncate(0);
			syncDebugRegs();
		}
		if (breakOnThrow)
			breakOnThrow = false;
	}

	/** Lets the program go on without a debugger: detaches from it and closes the connection. **/
	public function end() {
		close();
		// Teardown also runs after the target has exited or been killed. Resume it
		// when possible, but do not turn an already-gone process into an adapter
		// exception.
		if (stoppedThread != null) {
			api.resume(stoppedThread);
			stoppedThread = null;
		}
		api.stop();
		api = new DetachedApi();
	}

	function tryReadMem(addr:Pointer, size:Int):Null<Buffer> {
		var mem = new Buffer(size);
		return api.read(addr, mem, size) ? mem : null;
	}

	function readMem(addr:Pointer, size:Int) {
		var mem = tryReadMem(addr, size);
		if (mem == null)
			throw new Exception("Failed to read memory @" + addr.toString() + "[" + size + "]");
		return mem;
	}

	function findReadableBase(addr:Pointer, size:Int) {
		var ptr = jit.align.ptr;
		var min = 0, max = (size / ptr).toInt();
		while (min < max) {
			var mid = (min + max) >> 1;
			if (tryReadMem(addr.offset(mid * ptr), size - mid * ptr) != null) max = mid else min = mid + 1;
		}
		return min * ptr;
	}

	/** Whether the instruction at `ptr` returns from its function. **/
	function atReturn(ptr:Pointer):Bool {
		if (jit.arch == Arm64)
			return CpuArch.isArm64Return(api.read32(ptr));
		var op = api.readByte(ptr, 0);
		if (op == 0x48 && jit.is64) // a REX prefix
			op = api.readByte(ptr, 1);
		return op == 0xC3;
	}

	/** What is at `ptr` of the code, as much of it as a trap replaces. **/
	function getAsm(ptr:Pointer):Int {
		if (!jit.isCodePtr(ptr))
			throw new Exception("Assert invalid ptr " + ptr.toString());
		return jit.arch.trapSize == 1 ? api.readByte(ptr, 0) : api.read32(ptr);
	}

	function setAsm(ptr:Pointer, code:Int) {
		if (!jit.isCodePtr(ptr))
			throw new Exception("Assert invalid ptr " + ptr.toString());
		if (DEBUG) trace('Set ${jit.codePtrToString(ptr)}=$code');
		var size = jit.arch.trapSize;
		if (size == 1)
			api.writeByte(ptr, 0, code);
		else {
			var buffer = new Buffer(size);
			buffer.setI32(0, code);
			if (!api.write(ptr, buffer, size))
				throw new Exception("Failed to write code @" + ptr.toString());
		}
		if (!api.flush(ptr, size))
			throw new Exception("Failed to flush code @" + ptr.toString());
		var actual = getAsm(ptr);
		var expected = size == 1 ? code & 0xFF : code;
		if (actual != expected)
			throw new Exception('Failed to verify code write @${ptr.toString()}: expected $expected, got $actual');
		DebugTrace.write("debugger", "code_write", new JsonRecord().text("address", ptr.toString())
			.int("value", expected)
			.int("verified", actual));
	}

	function getReg(tid:Int, reg:Api.Register):Pointer {
		return api.readRegister(tid, reg);
	}

	function setReg(tid:Int, reg:Api.Register, value:Pointer):Void {
		if (!api.writeRegister(tid, reg, value))
			throw new Exception("Failed to set register " + reg.toInt());
	}

	public function checkBreakpointLine(file:String, line:Int) {
		for (owner in allJitModules()) {
			var breaks = owner.module.getBreaks(file, line);
			if (breaks != null) return breaks.line;
		}
		return -1;
	}

	public function checkBreakpointLocation(file:String, line:Int, ?column:Int):Null<{
		line:Int,
		column:Int,
		endLine:Int,
		endColumn:Int,
		sourceHash:Int
	}> {
		for (owner in allJitModules()) {
			var breaks = owner.module.getBreaks(file, line, column);
			if (breaks == null || breaks.breaks.length == 0) continue;
			var point = breaks.breaks[0], symbol = owner.module.resolveSymbol(point.ifun, point.pos);
			return {
				line: breaks.line,
				column: symbol.column,
				endLine: symbol.endLine,
				endColumn: symbol.endColumn,
				sourceHash: symbol.sourceHash
			};
		}
		return null;
	}

	public function getBreakpointLocations(file:String, line:Int, ?column:Int, ?endLine:Int, ?endColumn:Int) {
		var result = [], seen = new Map<String, Bool>();
		for (owner in allJitModules()) {
			var locations = owner.module.getBreakpointLocations(file, line, column, endLine, endColumn);
			if (locations == null) continue;
			for (location in locations) {
				if (!owner.hasFunction(location.ifun)) continue;
				var key = location.line + ":" + location.column + ":" + location.endLine + ":" + location.endColumn;
				if (seen.exists(key)) continue;
				seen.set(key, true);
				result.push({
					line: location.line,
					column: location.column,
					endLine: location.endLine,
					endColumn: location.endColumn,
					sourceHash: location.sourceHash
				});
			}
		}
		result.sort(function(a, b) {
			if (a.line != b.line) return a.line - b.line;
			if (a.column != b.column) return a.column - b.column;
			if (a.endLine != b.endLine) return a.endLine - b.endLine;
			return a.endColumn - b.endColumn;
		});
		return result;
	}

	public function getSourceSnapshot(sourceHash:Int):Null<std.bytes.Bytes> {
		for (owner in allJitModules()) {
			var content = owner.module.getSourceSnapshot(sourceHash);
			if (content != null) return content;
		}
		return null;
	}

	public function getLoadedSourceSnapshots() {
		var result = [], seen = new Map<String, Bool>();
		for (owner in allJitModules())
			for (source in owner.module.getLoadedSourceSnapshots()) {
				var key = source.path + ":" + source.sourceHash;
				if (seen.exists(key)) continue;
				seen.set(key, true);
				result.push(source);
			}
		return result;
	}

	public function getModules() {
		var result = [];
		for (owner in allJitModules()) {
			var active = 0, retired = 0, identity = owner.moduleIdentity;
			for (region in owner.patchRegions) if (region.retired) retired++ else active++;
			result.push({
				id: identity == null ? "legacy" : identity.toString(),
				revision: owner.moduleRevision,
				addressRange: owner.getAddressRange(),
				activeRegions: active,
				retiredRegions: retired,
				sourceSnapshots: owner.module.getSourceSnapshotCount()
			});
		}
		return result;
	}

	public function addBreakpoint(file:String, line:Int, condition:Null<String>, ?column:Int) {
		sourceBreakpoints.push({
			file: file,
			line: line,
			column: column,
			condition: condition
		});
		var resolvedLine = -1;
		var installed = false;
		for (owner in allJitModules()) {
			var breaks = owner.module.getBreaks(file, line, column);
			if (breaks == null) continue;
			resolvedLine = breaks.line;
			for (b in breaks.breaks) {
				if (!owner.hasFunction(b.ifun)) continue;
				var depth = owner.module.inlineDepth(b.ifun, b.frame);
				var request:BreakRequest = {file: file, depth: depth};
				var found = false;
				for (a in breakPoints) {
					if (a.jit == owner && a.fid == b.ifun && a.pos == b.pos) {
						found = true;
						// a line of the call and one of the function inlined there stop in the latter
						var requests = a.requests;
						if (requests != null) {
							requests.push(request);
							if (depth > (a.depth ?? 0)) a.depth = depth;
						}
						break;
					}
				}
				if (found) {
					installed = true;
					continue;
				}
				var codePos = owner.getCodePos(b.ifun, b.pos);
				var old = getAsm(codePos);
				insertBreak(codePos);
				breakPoints.push({
					depth: depth,
					requests: [request],
					fid: b.ifun,
					pos: b.pos,
					saved: old,
					codePos: codePos,
					condition: condition,
					jit: owner,
					module: owner.module,
					stableId: owner.module.getStableFunctionId(b.ifun)
				});
				DebugTrace.write("debugger", "breakpoint_installed", new JsonRecord().text("file", file)
					.int("line", breaks.line)
					.int("functionId", b.ifun)
					.int("opcode", b.pos)
					.text("address", codePos.toString())
					.int("oldByte", old));
				installed = true;
			}
		}
		return installed ? resolvedLine : -1;
	}

	public function addFunctionBreakpoint(name:String, condition:Null<String>):{verified:Bool, message:Null<String>} {
		var exact:Array<FunctionPlace> = [], unqualified:Array<FunctionPlace> = [];
		for (owner in allJitModules()) {
			for (candidate in owner.module.getNamedFunctions()) {
				var place:FunctionPlace = {
					owner: owner,
					name: candidate.name,
					ifun: candidate.ifun,
					pos: 0,
					depth: 0,
					stableId: candidate.stableId
				};
				if (candidate.name == name) exact.push(place);
				if (candidate.field == name) unqualified.push(place);
			}
			// the copies inlined into other functions, besides any function of its own
			for (copy in owner.module.getInlinedCopies(name)) {
				var place:FunctionPlace = {
					owner: owner,
					name: copy.name,
					ifun: copy.ifun,
					pos: copy.pos,
					depth: owner.module.inlineDepth(copy.ifun, copy.frame),
					stableId: owner.module.getStableFunctionId(copy.ifun)
				};
				if (copy.name == name) exact.push(place);
				if (copy.field == name) unqualified.push(place);
			}
		}
		var matches = exact.length > 0 ? exact : unqualified;
		if (matches.length == 0) return {verified: false, message: 'Function "$name" was not found'};
		if (exact.length == 0) {
			var names:Array<String> = [];
			for (match in matches)
				if (names.indexOf(match.name) < 0) names.push(match.name);
			if (names.length > 1) {
				std.Comparison.sort(names);
				return {verified: false, message: 'Function "$name" is ambiguous: ' + names.join(", ")};
			}
		}
		var installed = false;
		var sourceConflict = false;
		for (match in matches) {
			var owner = match.owner;
			if (!owner.hasFunction(match.ifun) || owner.module.code.functions[match.ifun].debug.length == 0)
				continue;
			var codePos = owner.getCodePos(match.ifun, match.pos);
			var existing = breakPoints.find(bp -> bp.jit == owner && bp.fid == match.ifun && bp.pos == match.pos);
			if (existing != null) {
				if (existing.functionBreakpoint == true) installed = true;
				else sourceConflict = true;
				continue;
			}
			var old = getAsm(codePos);
			insertBreak(codePos);
			breakPoints.push({
				depth: match.depth,
				fid: match.ifun,
				pos: match.pos,
				codePos: codePos,
				saved: old,
				condition: condition,
				jit: owner,
				module: owner.module,
				stableId: match.stableId,
				functionBreakpoint: true
			});
			DebugTrace.write("debugger", "function_breakpoint_installed", new JsonRecord().text("name", match.name)
				.int("functionId", match.ifun)
				.int("opcode", match.pos)
				.text("address", codePos.toString())
				.int("oldByte", old));
			installed = true;
		}
		if (!installed && sourceConflict)
			return {verified: false, message: 'Function "$name" conflicts with a source breakpoint at its entry'};
		return installed ? {verified: true, message: null} : {
			verified: false,
			message: 'Function "$name" has no executable debug mapping'
		};
	}

	// Writes a breakpoint at `codePos`; where the stopped thread resumes, it is written once that instruction has run, as on
	// a breakpoint hit: breakpoints set again while stopped on one would otherwise stop there a second time.
	function insertBreak(codePos:Pointer) {
		removedBreakPoints.remove(codePos.toString());
		var stoppedThread = this.stoppedThread;
		if (stoppedThread != null && getCodePos(stoppedThread) == codePos) {
			singleStep(stoppedThread);
			nextStep = codePos;
		} else
			setAsm(codePos, jit.arch.trap);
	}

	public function clearFunctionBreakpoints() {
		for (bp in breakPoints.copy())
			if (bp.functionBreakpoint == true) removeBP(bp);
	}

	function allJitModules():Array<JitInfo> return [jit].concat(jit.debugModules);
	inline function isValidRaw(s:StackRawInfo):Bool {
		var owner = s.module == null ? module : s.module;
		return owner.isValid(s.fidx, s.fpos);
	}

	public function clearBreakpoints(file:String) {
		for (requested in sourceBreakpoints.copy())
			if (requested.file == file) sourceBreakpoints.remove(requested);
		for (owner in allJitModules()) {
			var ffuns = owner.module.getFileFunctions(file);
			if (ffuns == null) continue;
			for (b in breakPoints.copy())
				for (f in ffuns.functions)
					if (b.jit == owner && b.fid == f.ifun && b.functionBreakpoint != true) {
						removeRequests(b, file);
						break;
					}
		}
	}

	/**
		Takes back what `file` asked of the breakpoint. Code inlined from another file has the function's breakpoints of both,
		so one the other asked for stays.
	 **/
	function removeRequests(bp:InstalledBreakpoint, file:String):Void {
		var requests = bp.requests;
		if (requests != null) {
			var remaining = [for (request in requests) if (request.file != file) request];
			if (remaining.length > 0) {
				bp.requests = remaining;
				var depth = 0;
				for (request in remaining)
					if (request.depth > depth) depth = request.depth;
				bp.depth = depth;
				return;
			}
		}
		removeBP(bp);
	}

	function removeBP(bp:InstalledBreakpoint):Void {
		breakPoints.remove(bp);
		var saved = bp.saved;
		if (saved != null) {
			removedBreakPoints.set(bp.codePos.toString(), true);
			setAsm(bp.codePos, saved);
		}
		if (nextStep == bp.codePos) {
			if (steppingThread != null) singleStep(steppingThread, false);
			nextStep = Pointer.make(0, 0);
		}
	}

	public function removeBreakpoint(file:String, line:Int) {
		for (requested in sourceBreakpoints.copy())
			if (requested.file == file && requested.line == line) sourceBreakpoints.remove(requested);
		var rem = false;
		for (owner in allJitModules()) {
			var breaks = owner.module.getBreaks(file, line);
			if (breaks == null) continue;
			for (b in breaks.breaks) for (a in breakPoints.copy())
				if (a.jit == owner && a.fid == b.ifun && a.pos == b.pos) {
				rem = true;
				removeRequests(a, file);
				break;
			}
		}
		return rem;
	}

	function set_breakOnThrow(b:Bool):Bool {
		var abi = HlRuntimeAbi.forAlign(jit.align);
		var count = eval.readI32(jit.threads.offset(abi.threadsInfoCount));
		var tinfos = eval.readPointer(jit.threads.offset(abi.threadsInfoThreads));
		var flagsPos = abi.threadInfoFlags;
		for (i in 0...count) {
			var tinf = eval.readPointer(tinfos.offset(jit.align.ptr * i));
			var flags = eval.readI32(tinf.offset(flagsPos));
			if (b) flags |= HlRuntimeAbi.EXC_CATCH_ALL else flags &= ~HlRuntimeAbi.EXC_CATCH_ALL;
			eval.writeI32(tinf.offset(flagsPos), flags);
		}
		return breakOnThrow = b;
	}

}
