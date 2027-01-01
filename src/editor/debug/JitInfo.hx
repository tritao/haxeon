package editor.debug;

import editor.debug.bytecode.Data;
import platform.HostSystem;
import std.bytes.BytesReader;

private typedef FunctionSourceSpan = {
	var file:String;
	var line:Int;
	var column:Int;
	var endLine:Int;
	var endColumn:Int;
	var sourceHash:Int;
	var start:Int;
	var end:Int;
	var flags:Int;
}
private typedef JitFunctionMapping = {
	var stableId:Int;
	var start:Pointer;
	var large:Bool;
	var offsets:std.bytes.Bytes;
	var vars:Null<std.bytes.Bytes>;
	var ?sourceSpans:Array<FunctionSourceSpan>;
}

private enum abstract DebugFlag(Int) to Int {
	var Is64 = 1; // runs in 64 bit mode
	var Bool4 = 2; // bool = 4 bytes (instead of 1)
	var Threads = 4; // was compiled with threads support
	var IsWinCall = 8;
}

class JitInfo {

	public var is64(default, null):Bool = true;
	/** The processor the code is for, which is this machine's: the program runs here. **/
	public var arch(default, null):CpuArch;
	public var isWinCall(default, null):Bool = false;
	public var align(default, null):Align = new Align(true, 1);
	public var hasThreads(get, never):Bool;
	public var pid(default, null):Int = 0;
	public var protocolVersion(default, null):Int = 0;
	public var moduleRevision(default, null):Int = 0;
	public var moduleIdentity(default, null):Null<Pointer>;
	public var debugModules(default, null):Array<JitInfo> = [];

	var flags:Int = 0;
	var input:BytesReader;

	public var trampoline(default, null):Null<{
		marker:Pointer,
		regsOffset:Int,
		rbpOffset:Int,
		callOffset:Int,
		regs:Array<Eval.NativeReg>
	}>;
	var trampolinePos:Int = -1;

	public var hlVersion:Float = 0;
	public var globals:Pointer = Pointer.NULL;
	var codeStart:Pointer = Pointer.NULL;
	var codeEnd:Pointer = Pointer.NULL;
	public var threads:Pointer = Pointer.NULL;
	var codeSize:Int = 0;
	public var allTypes(default, null):Pointer = Pointer.NULL;

	/** By function index; null where nothing is mapped. **/
	var functions:Array<Null<JitFunctionMapping>> = [];
	var baseFunctions:Array<Null<JitFunctionMapping>> = [];
	var functionByCodePos:Map<Int64, Int> = [];
	public final module:Module;
	var codeRanges:Array<{start:Pointer, end:Pointer}> = [];
	public var patchRegions(default, null):Array<{start:Pointer, end:Pointer, retired:Bool, functionCount:Int}> = [];

	public function new(module:Module, input:BytesReader, ?arch:CpuArch) {
		this.arch = arch ?? CpuArch.host();
		this.module = module;
		this.input = input;
	}

	inline function hasFlag(flag:DebugFlag):Bool
		return flags & (flag:Int) != 0;

	function get_hasThreads() {
		return hasFlag(Threads);
	}

	public function getAddressRange():String {
		return codeEnd.isNull() ? "" : codeStart.toString() + "-" + codeEnd.toString();
	}

	private function readPointer():Pointer {
		if (is64)
			return Pointer.make(input.readInt32(), input.readInt32());
		return Pointer.make(input.readInt32(), 0);
	}

	function readStructSizes() {
		var structSizes = [0];
		for (_ in 1...9)
			structSizes.push(input.readInt32());
		for (_ in 9...(HGUID:HLType).getIndex() + 1)
			structSizes.push(structSizes[(HBytes:HLType).getIndex()]);
		structSizes[(HGUID:HLType).getIndex()] = structSizes[(HI64:HLType).getIndex()];
		align.structSizes = structSizes;
	}

	public function read():Bool {
		if (input.readString(3) != "HLD")
			return false;
		var version = input.readUInt8() - "0".code;
		protocolVersion = version;
		if (version <= 0 || version > 3)
			return false;
		flags = input.readInt32();
		is64 = hasFlag(Is64);
		align = new Align(is64, hasFlag(Bool4) ? 4 : 1);
		isWinCall = hasFlag(IsWinCall) || HostSystem.isWindows() /* todo : disable this for cross platform remote debug */;

		var ver = input.readInt32();
		hlVersion = (ver >> 16) + ((ver >> 8) & 0xFF) / 100;
		if (hlVersion >= 1.07)
			pid = input.readInt32();
		threads = readPointer();

		functions = [];

		if (version == 1) {

			globals = readPointer();
			codeStart = readPointer();
			codeSize = input.readInt32();
			allTypes = readPointer();

			readStructSizes();

			if (!readModule(true))
				return false;

		} else {
			readStructSizes();

			trampolinePos = input.readInt32();

			var nmodules = input.readInt32();
			if (nmodules != 1) {
				return false;
			}

			if (!readModule())
				return false;
			if (version == 3 && !readPatchMappings())
				return false;
		}

		return true;
	}

	function readPatchMappings() {
		moduleIdentity = readPointer();
		var bytecodeSize = input.readInt32();
		if (bytecodeSize < 0) return false;
		input.readBytes(bytecodeSize); // launch module is already loaded by the adapter
		moduleRevision = input.readInt32();
		globals = readPointer();
		allTypes = readPointer();
		if (!readRefreshBase(module, null)) return false;
		var regionCount = input.readInt32();
		if (moduleRevision < 1 || regionCount < 0) return false;
		for (_ in 0...regionCount) {
			var regionStart = readPointer();
			var regionSize = input.readInt32();
			var retired = input.readUInt8() != 0;
			var functionCount = input.readInt32();
			if (regionSize <= 0 || functionCount <= 0) return false;
			codeRanges.push({start: regionStart, end: regionStart.offset(regionSize)});
			patchRegions.push({
				start: regionStart,
				end: regionStart.offset(regionSize),
				retired: retired,
				functionCount: functionCount
			});
			for (_ in 0...functionCount) {
				var functionIndex = input.readInt32();
				if (functionIndex < 0 || functionIndex >= module.code.functions.length) return false;
				var stableId = input.readInt32();
				if (stableId != module.getStableFunctionId(functionIndex)) return false;
				var fn = module.code.functions[functionIndex];
				var nops = input.readInt32();
				var start = regionStart.offset(input.readInt32());
				var varsSize = input.readInt32();
				var large = input.readUInt8() != 0;
				if (nops != fn.debug.length >> 1 || varsSize < 0) return false;
				var offsets = input.readBytes((nops + 1) * (large ? 4 : 2));
				var vars = input.readBytes(varsSize);
				var sourceSpans = readSourceSpans(module, nops);
				if (sourceSpans == null) return false;
				if (!retired) {
					functions[functionIndex] = {
						stableId: stableId,
						start: start,
						large: large,
						offsets: offsets,
						vars: vars,
						sourceSpans: sourceSpans
					};
					functionByCodePos.set(start.i64, functionIndex);
				}
			}
			var snapshotCount = input.readInt32();
			if (snapshotCount < 0) return false;
			for (_ in 0...snapshotCount) {
				var sourceHash = input.readInt32(), length = input.readInt32();
				if (length < 0 || !module.addSourceSnapshot(sourceHash, input.readBytes(length))) return false;
			}
		}
		applySourceSpans(this);
		return true;
	}

	/** Read a complete MAP3 frame. Parsing happens into temporary module mappings so
		an incomplete socket chunk never mutates the live address tables. */
	public function readRefresh(input:BytesReader, readHeader = true):Bool {
		this.input = input;
		if (readHeader && input.readString(4) != "MAP3") return false;
		var count = input.readInt32();
		if (count <= 0) return false;
		var parsed = [];
		for (_ in 0...count) {
			var identity = readPointer();
			var bytecodeSize = input.readInt32();
			if (bytecodeSize < 0) return false;
			var bytecode = input.readBytes(bytecodeSize);
			var revision = input.readInt32();
			var moduleGlobals = readPointer();
			var moduleTypes = readPointer();
			if (revision < 1) return false;
			var target = findModule(identity);
			var targetModule = target == null ? null : target.module;
			if (targetModule == null) {
				if (bytecodeSize == 0) return false;
				targetModule = new Module(bytecode);
				targetModule.init(align);
			}
			var next = cloneForModule(targetModule, identity, revision);
			next.globals = moduleGlobals;
			next.allTypes = moduleTypes;
			if (!readRefreshBase(targetModule, next)) return false;
			var regionCount = input.readInt32();
			if (regionCount < 0) return false;
			for (_ in 0...regionCount) {
				var regionStart = readPointer();
				var regionSize = input.readInt32();
				var retired = input.readUInt8() != 0;
				var functionCount = input.readInt32();
				if (regionSize <= 0 || functionCount <= 0) return false;
				next.codeRanges.push({start: regionStart, end: regionStart.offset(regionSize)});
				next.patchRegions.push({
					start: regionStart,
					end: regionStart.offset(regionSize),
					retired: retired,
					functionCount: functionCount
				});
				for (_ in 0...functionCount) {
					var functionIndex = input.readInt32();
					if (functionIndex < 0 || functionIndex >= targetModule.code.functions.length) return false;
					var stableId = input.readInt32();
					if (stableId != targetModule.getStableFunctionId(functionIndex)) return false;
					var fn = targetModule.code.functions[functionIndex];
					var nops = input.readInt32();
					var start = regionStart.offset(input.readInt32());
					var varsSize = input.readInt32();
					var large = input.readUInt8() != 0;
					if (nops != fn.debug.length >> 1 || varsSize < 0) return false;
					var offsets = input.readBytes((nops + 1) * (large ? 4 : 2));
					var vars = input.readBytes(varsSize);
					var sourceSpans = readSourceSpans(targetModule, nops);
					if (sourceSpans == null) return false;
					if (!retired) {
						next.functions[functionIndex] = {
							stableId: stableId,
							start: start,
							large: large,
							offsets: offsets,
							vars: vars,
							sourceSpans: sourceSpans
						};
						next.functionByCodePos.set(start.i64, functionIndex);
					}
				}
				var snapshotCount = input.readInt32();
				if (snapshotCount < 0) return false;
				for (_ in 0...snapshotCount) {
					var sourceHash = input.readInt32(), length = input.readInt32();
					if (length < 0 || !targetModule.addSourceSnapshot(sourceHash, input.readBytes(length)))
						return false;
				}
			}
			parsed.push(next);
			if (next.codeRanges.length > 0) {
				next.codeStart = next.codeRanges[0].start;
				next.codeEnd = next.codeRanges[0].end;
				for (range in next.codeRanges) if (range.end.isAbove(next.codeEnd)) next.codeEnd = range.end;
			}
		}
		for (next in parsed) replaceModule(next);
		return true;
	}

	function readRefreshBase(targetModule:Module, target:Null<JitInfo>) {
		var start = readPointer();
		var size = input.readInt32();
		var count = input.readInt32();
		if (size <= 0 || count != targetModule.code.functions.length) return false;
		var parsed:Array<Null<JitFunctionMapping>> = [];
		for (index in 0...count) {
			var fn = targetModule.code.functions[index];
			var stableId = input.readInt32();
			if (stableId != targetModule.getStableFunctionId(index)) return false;
			var nops = input.readInt32();
			var fnStart = start.offset(input.readInt32());
			var varsSize = input.readInt32();
			var large = input.readUInt8() != 0;
			if (nops != fn.debug.length >> 1 || varsSize < 0) return false;
			var offsets = input.readBytes((nops + 1) * (large ? 4 : 2)),
				vars = input.readBytes(varsSize),
				sourceSpans = readSourceSpans(targetModule, nops);
			if (sourceSpans == null) return false;
			parsed.push({
				stableId: stableId,
				start: fnStart,
				large: large,
				offsets: offsets,
				vars: vars,
				sourceSpans: sourceSpans
			});
		}
		if (target != null) {
			target.codeStart = start;
			target.codeEnd = start.offset(size);
			target.codeSize = size;
			target.baseFunctions = parsed;
			target.functions = parsed.copy();
			target.functionByCodePos = new Map();
			for (index => fn in parsed) if (fn != null) target.functionByCodePos.set(fn.start.i64, index);
		}
		return true;
	}

	function readSourceSpans(targetModule:Module, nops:Int):Null<Array<FunctionSourceSpan>> {
		var count = input.readInt32();
		if (count != 0 && count != nops) return null;
		var spans = [];
		for (_ in 0...count) {
			var file = input.readInt32(),
				line = input.readInt32(),
				column = input.readInt32(),
				endLine = input.readInt32(),
				endColumn = input.readInt32(),
				sourceHash = input.readInt32(),
				start = input.readInt32(),
				end = input.readInt32(),
				flags = input.readInt32();
			if (file < 0 || file >= targetModule.code.debugFiles.length || line < 1 || column < 1 || endLine < line
				|| endColumn < 1
				|| endLine == line && endColumn < column || flags < 0
				|| !((start == -1 && end == -1) || (start >= 0 && end >= start))) return null;
			spans.push({
				file: targetModule.code.debugFiles[file],
				line: line,
				column: column,
				endLine: endLine,
				endColumn: endColumn,
				sourceHash: sourceHash,
				start: start,
				end: end,
				flags: flags
			});
		}
		return spans;
	}

	function cloneForModule(module:Module, identity:Pointer, revision:Int):JitInfo {
		var out = new JitInfo(module, input, arch);
		out.flags = flags;
		out.is64 = is64;
		out.isWinCall = isWinCall;
		out.align = align;
		out.pid = pid;
		out.protocolVersion = protocolVersion;
		out.hlVersion = hlVersion;
		out.threads = threads;
		out.trampoline = trampoline;
		out.moduleIdentity = identity;
		out.moduleRevision = revision;
		out.patchRegions = [];
		var previous = findModule(identity);
		if (previous != null) out.baseFunctions = previous.baseFunctions;
		out.functions = out.baseFunctions.copy();
		out.functionByCodePos = new Map();
		for (index in 0...out.functions.length) {
			var fn = out.functions[index];
			if (fn != null) out.functionByCodePos.set(fn.start.i64, index);
		}
		return out;
	}

	function findModule(identity:Pointer):Null<JitInfo> {
		if (moduleIdentity == identity) return this;
		for (item in debugModules) if (item.moduleIdentity == identity) return item;
		return null;
	}

	public function removeModule(identity:Pointer):Null<JitInfo> {
		for (item in debugModules)
			if (item.moduleIdentity == identity) {
				debugModules.remove(item);
				return item;
			}
		return null;
	}

	function replaceModule(next:JitInfo) {
		applySourceSpans(next);
		if (moduleIdentity == next.moduleIdentity) {
			moduleRevision = next.moduleRevision;
			functions = next.functions;
			functionByCodePos = next.functionByCodePos;
			codeRanges = next.codeRanges;
			patchRegions = next.patchRegions;
			return;
		}
		for (i in 0...debugModules.length)
			if (debugModules[i].moduleIdentity == next.moduleIdentity) {
				debugModules[i] = next;
				return;
			}
		debugModules.push(next);
	}

	function applySourceSpans(owner:JitInfo) {
		for (index in 0...owner.functions.length) {
			var fn = owner.functions[index];
			if (fn != null && fn.sourceSpans != null && fn.sourceSpans.length > 0)
				owner.module.replaceOpcodeSourceSpans(index, fn.sourceSpans);
		}
	}

	function readModule(skipHeader = false) {

		if (!skipHeader) {
			globals = readPointer();
			codeStart = readPointer();
			codeSize = input.readInt32();
			allTypes = readPointer();
		}

		var nfunctions = input.readInt32();
		if (nfunctions != module.code.functions.length)
			return false;

		functionByCodePos = new Map();
		for (i in 0...nfunctions) {
			var nops = input.readInt32();
			if (module.code.functions[i].debug.length >> 1 != nops)
				return false;
			var start = codeStart.offset(input.readInt32());
			var varsSize = hlVersion >= 2 ? input.readInt32() : 0;
			var large = input.readUInt8() != 0;
			var offsets = input.readBytes((nops + 1) * (large ? 4 : 2));
			var vars = hlVersion >= 2 ? input.readBytes(varsSize) : null;
			functionByCodePos.set(start.i64, i);
			functions.push({
				stableId: module.getStableFunctionId(i),
				start: start,
				large: large,
				offsets: offsets,
				vars: vars
			});
		}

		codeEnd = codeStart.offset(codeSize);
		baseFunctions = functions.copy();
		if (trampolinePos >= 0)
			trampoline = makeTrampoline(codeStart.offset(trampolinePos));
		return true;
	}

	static inline var TRAMPOLINE_STACK_ARGS = 32;

	function makeTrampoline(marker:Pointer) {
		var regs:Array<Eval.NativeReg> = isWinCall ? [Esi, Edi, Ebx, R12, R13, R14, R15] : [Ebx, R12, R13, R14, R15];
		if (isWinCall)
			for (i in 6...16) regs.push(Eval.NativeReg.XMM(i));
		var regsSize = regs.length * align.ptr;
		if (regsSize & 15 != 0) regsSize += 16 - (regsSize & 15);
		var regsOffset = align.ptr + (isWinCall ? 0x20 : 0) + TRAMPOLINE_STACK_ARGS;
		return {
			marker: marker,
			regsOffset: regsOffset,
			rbpOffset: regsOffset + regsSize,
			callOffset: regsOffset + regsSize + align.ptr,
			regs: regs
		};
	}

	public function getFunctionVars(fidx:Int):Null<std.bytes.Bytes> {
		var fn = functionAt(fidx);
		return fn == null ? null : fn.vars;
	}

	public inline function hasFunction(fidx:Int):Bool return functionAt(fidx) != null;
	public function findFunctionByStableId(stableId:Int):Null<Int> {
		for (index in 0...functions.length) {
			var fn = functions[index];
			if (fn != null && fn.stableId == stableId) return index;
		}
		return null;
	}

	function functionAt(fidx:Int):Null<JitFunctionMapping>
		return fidx < 0 || fidx >= functions.length ? null : functions[fidx];

	function mapping(fidx:Int):JitFunctionMapping
		return functionAt(fidx) ?? throw new Exception('Function $fidx has no code');

	public function getFunctionPos(fidx:Int):Pointer {
		return mapping(fidx).start;
	}

	public function getCodePos(fidx:Int, pos:Int):Pointer {
		var dbg = mapping(fidx);
		return dbg.start.offset(dbg.large ? dbg.offsets.getInt32(pos << 2) : dbg.offsets.getUInt16(pos << 1));
	}

	public function isCodePtr(codePtr:Pointer):Bool {
		for (range in codeRanges) if (!codePtr.isBelow(range.start) && !codePtr.isAbove(range.end)) return true;
		for (item in debugModules) if (item.isCodePtr(codePtr)) return true;
		return inBase(codePtr);
	}

	public function getNativeCodePos(codePtr:Pointer) {
		return codePtr.sub(codeStart);
	}

	public function codePtrToString(codePtr:Pointer):String {
		if (!inBase(codePtr))
			return codePtr.toString();
		return '${codePtr.toString()}(${codePtr.sub(codeStart)})';
	}

	inline function inBase(codePtr:Pointer):Bool
		return !codePtr.isBelow(codeStart) && !codePtr.isAbove(codeEnd);

	public function resolveAsmPos(codePtr:Pointer):Null<Debugger.StackRawInfo> {
		for (item in debugModules) {
			var found = item.resolveAsmPos(codePtr);
			if (found != null) return found;
		}
		if (!isCodePtr(codePtr))
			return null;
		var fidx = -1;
		var best:Null<Pointer> = null;
		for (index in 0...functions.length) {
			var candidate = functions[index];
			if (candidate != null && !candidate.start.isAbove(codePtr)
				&& (best == null || candidate.start.isAbove(best))) {
				fidx = index;
				best = candidate.start;
			}
		}
		if (fidx < 0) return null;
		var dbg = mapping(fidx);
		var fdebug = module.code.functions[fidx];
		var min = 0;
		var max = fdebug.debug.length >> 1;
		var relPos = codePtr.sub(dbg.start);
		while (min < max) {
			var mid = (min + max) >> 1;
			var offset = dbg.large ? dbg.offsets.getInt32(mid * 4) : dbg.offsets.getUInt16(mid * 2);
			if (offset <= relPos)
				min = mid + 1;
			else
				max = mid;
		}
		return {fidx: fidx, fpos: min - 1, codePos: codePtr, ebp: null, jit: this, module: module};
	}

	public function functionFromAddr(p:Pointer):Null<Int> {
		return functionByCodePos.get(p.i64);
	}

}
