package editor.debug;

import editor.debug.bytecode.Data;
import platform.HostSystem;
import std.bytes.BytesReader;

private typedef JitFunctionMapping = {
	var stableId:Int;
	var start:Pointer;
	var large:Bool;
	var offsets:std.bytes.Bytes;
	var vars:Null<std.bytes.Bytes>;
	var ?sourceSpans:Array<Null<Module.OpcodeSourceSpan>>;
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

	static final EMPTY_READER = new BytesReader(std.bytes.Bytes.alloc(0));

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
		if (version <= 0 || version > 5)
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
			if (version >= 3 && !readPatchMappings())
				return false;
		}

		this.input = EMPTY_READER;
		return true;
	}

	function skipBytes(count:Int):Void {
		var left = count;
		while (left > 0) {
			var avail = input.remaining;
			if (avail > 0) {
				var take = left < avail ? left : avail;
				input.position += take;
				left -= take;
			} else {
				var chunk = left > 65536 ? 65536 : left;
				input.readBytes(chunk);
				left -= chunk;
			}
		}
	}

	function readPatchMappings() {
		moduleIdentity = readPointer();
		var bytecodeSize = input.readInt32();
		if (bytecodeSize < 0) return false;
		skipBytes(bytecodeSize); // launch module is already loaded by the adapter
		moduleRevision = input.readInt32();
		globals = readPointer();
		allTypes = readPointer();
		if (moduleRevision < 1 || !readAddedTables(module)) return false;
		if (!readRefreshBase(module, null) || !readPatchRegions(this, module)) return false;
		applySourceSpans(this);
		return true;
	}

	/**
		The types and debug files hot reloads added to the module, which HLD4 sends before its functions, and from HLD5 the
		functions they moved to other lines.
	 **/
	function readAddedTables(targetModule:Module):Bool {
		if (protocolVersion < 4) return true;
		skipRecordLength();
		var loadedTypes = input.readInt32(), typeCount = input.readInt32();
		if (typeCount < 0) return false;
		var types = [for (_ in 0...typeCount) readPatchedType()];
		var loadedFiles = input.readInt32(), fileCount = input.readInt32();
		if (fileCount < 0) return false;
		var files = [for (_ in 0...fileCount) readText()];
		if (!targetModule.addPatchedTypes(loadedTypes, types) || !targetModule.addPatchedFiles(loadedFiles, files))
			return false;
		if (protocolVersion < 5) return true;
		var movedCount = input.readInt32();
		if (movedCount < 0) return false;
		var moved:Array<Module.MovedFunction> = [];
		for (_ in 0...movedCount) {
			var ifun = input.readInt32(), nops = input.readInt32();
			if (nops < 0) return false;
			var debug = [];
			for (_ in 0...nops) {
				var file = input.readInt32(), line = input.readInt32();
				if (file < 0 || file >= targetModule.code.debugFiles.length) return false;
				debug.push(file);
				debug.push(line);
			}
			moved.push({ifun: ifun, debug: debug});
		}
		return targetModule.moveFunctions(moved);
	}

	/**
		The byte length before a record, for clients that skip it. Nothing is checked against it: the handshake's reader
		refills its buffer as it goes, so its positions do not measure what was read.
	 **/
	function skipRecordLength():Void
		_ = input.readInt32();

	function readPatchedType():Module.PatchedType {
		var kind = input.readUInt8();
		return switch (kind) {
			case 10, 20:
				var args = [for (_ in 0...input.readInt32()) input.readInt32()];
				PFunction(args, input.readInt32(), kind == 20);
			case 11, 21:
				var name = readText(), parent = input.readInt32();
				PObject(name, parent, readPatchedFields(), kind == 21);
			case 14: PRef(input.readInt32());
			case 15: PVirtual(readPatchedFields());
			case 17: PAbstract(readText());
			case 19: PNull(input.readInt32());
			case 22: PPacked(input.readInt32());
			default: PSimple(kind);
		}
	}

	function readPatchedFields():Array<{name:String, type:Int}>
		return [for (_ in 0...input.readInt32()) {name: readText(), type: input.readInt32()}];

	function readText():String
		return input.readString(input.readInt32());

	/** A patched function's code, after its mapping: the module reads it as the function from here on. **/
	function readPatchedFunction(targetModule:Module, ifun:Int, stableId:Int, codeStart:Pointer,
			nops:Int):Null<Module.PatchedFunction> {
		skipRecordLength();
		var name = readText();
		var types = targetModule.code.types;
		function type():HLType {
			var index = input.readInt32();
			if (index < 0 || index >= types.length) throw new Exception("Invalid patched function type " + index);
			return types[index];
		}
		var signature = type();
		var regs = [for (_ in 0...input.readInt32()) type()];
		var reader = new editor.debug.bytecode.Reader(input);
		var ops = [for (_ in 0...nops) reader.readOp()];
		var debug = [];
		for (_ in 0...nops) {
			var file = input.readInt32();
			if (file < 0 || file >= targetModule.code.debugFiles.length) return null;
			debug.push(file);
			debug.push(input.readInt32());
		}
		var assignNames = [], assigns = [];
		for (_ in 0...input.readInt32()) {
			assignNames.push(readText());
			assigns.push({varName: 0, position: input.readInt32(), scopeEnd: input.readInt32()});
		}
		return {
			ifun: ifun,
			name: name,
			codeStart: codeStart,
			code: {t: signature, findex: stableId, regs: regs, ops: ops, debug: debug, assigns: assigns},
			assignNames: assignNames
		};
	}

	/** The patch regions of a module, mapped into `out`; its retired ones only cover code a stack may still be in. **/
	function readPatchRegions(out:JitInfo, targetModule:Module):Bool {
		var regionCount = input.readInt32();
		if (regionCount < 0) return false;
		var patched:Array<Module.PatchedFunction> = [];
		for (_ in 0...regionCount) {
			var regionStart = readPointer();
			var regionSize = input.readInt32();
			var retired = input.readUInt8() != 0;
			var functionCount = input.readInt32();
			if (regionSize <= 0 || functionCount <= 0) return false;
			out.codeRanges.push({start: regionStart, end: regionStart.offset(regionSize)});
			out.patchRegions.push({
				start: regionStart,
				end: regionStart.offset(regionSize),
				retired: retired,
				functionCount: functionCount
			});
			for (_ in 0...functionCount) {
				var functionIndex = input.readInt32();
				if (functionIndex < 0) return false;
				var stableId = input.readInt32();
				var loaded = targetModule.loadedFunction(functionIndex);
				if (loaded != null && stableId != targetModule.getStableFunctionId(functionIndex)) return false;
				var nops = input.readInt32();
				var start = regionStart.offset(input.readInt32());
				var varsSize = input.readInt32();
				var large = input.readUInt8() != 0;
				if (nops < 0 || varsSize < 0) return false;
				var offsets = input.readBytes((nops + 1) * (large ? 4 : 2));
				var vars = input.readBytes(varsSize);
				var sourceSpans = readSourceSpans(targetModule, nops);
				if (sourceSpans == null) return false;
				if (protocolVersion >= 4) {
					var code = readPatchedFunction(targetModule, functionIndex, stableId, start, nops);
					if (code == null) return false;
					if (!retired) patched.push(code);
				} else if (loaded == null || nops != loaded.debug.length >> 1)
					return false;
				if (!retired) {
					// Functions patches added follow the module's.
					while (out.functions.length <= functionIndex)
						out.functions.push(null);
					out.functions[functionIndex] = {
						stableId: stableId,
						start: start,
						large: large,
						offsets: offsets,
						vars: vars,
						sourceSpans: sourceSpans
					};
					out.functionByCodePos.set(start.i64, functionIndex);
				}
			}
			var snapshotCount = input.readInt32();
			if (snapshotCount < 0) return false;
			for (_ in 0...snapshotCount) {
				var sourceHash = input.readInt32(), length = input.readInt32();
				if (length < 0 || !targetModule.addSourceSnapshot(sourceHash, input.readBytes(length))) return false;
			}
		}
		// Regions are listed by address, so the functions a patch added are put back in the order of their indices.
		patched.sort(function(a, b) return a.ifun - b.ifun);
		for (fn in patched)
			if (!targetModule.patchFunction(fn)) return false;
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
			var target = findModule(identity);
			var targetModule = target == null ? null : target.module;
			var bytecode:Null<std.bytes.Bytes> = null;
			if (targetModule == null)
				bytecode = input.readBytes(bytecodeSize);
			else
				skipBytes(bytecodeSize);
			var revision = input.readInt32();
			var moduleGlobals = readPointer();
			var moduleTypes = readPointer();
			if (revision < 1) return false;
			if (targetModule == null) {
				if (bytecodeSize == 0 || bytecode == null) return false;
				targetModule = new Module(bytecode);
				targetModule.init(align);
			}
			var next = cloneForModule(targetModule, identity, revision);
			next.globals = moduleGlobals;
			next.allTypes = moduleTypes;
			if (!readAddedTables(targetModule) || !readRefreshBase(targetModule, next)
				|| !readPatchRegions(next, targetModule)) return false;
			parsed.push(next);
		}
		for (next in parsed) replaceModule(next);
		this.input = EMPTY_READER;
		return true;
	}

	function readRefreshBase(targetModule:Module, target:Null<JitInfo>) {
		var start = readPointer();
		var size = input.readInt32();
		var count = input.readInt32();
		if (size <= 0 || count != targetModule.loadedFunctionCount()) return false;
		var reuseBase = target != null && target.baseFunctions.length == count && target.codeStart == start
			&& target.codeSize == size;
		var parsed:Null<Array<Null<JitFunctionMapping>>> = target == null || reuseBase ? null : [];
		for (index in 0...count) {
			var fn = targetModule.loadedFunction(index) ?? throw new Exception("assert");
			var stableId = input.readInt32();
			if (stableId != targetModule.getStableFunctionId(index)) return false;
			var nops = input.readInt32();
			var fnStart = start.offset(input.readInt32());
			var varsSize = input.readInt32();
			var large = input.readUInt8() != 0;
			if (nops != fn.debug.length >> 1 || varsSize < 0) return false;
			var offsetsSize = (nops + 1) * (large ? 4 : 2);
			if (target == null) {
				skipBytes(offsetsSize + varsSize);
				if (!skipSourceSpans(targetModule, nops)) return false;
				continue;
			}
			var existing = reuseBase ? target.baseFunctions[index] : null;
			if (reuseBase && existing != null && existing.stableId == stableId && existing.start == fnStart
				&& existing.large == large) {
				skipBytes(offsetsSize + varsSize);
				if (targetModule.hasOpcodeSourceSpans(index)) {
					if (!skipSourceSpans(targetModule, nops)) return false;
				} else {
					var sourceSpans = readSourceSpans(targetModule, nops);
					if (sourceSpans == null) return false;
					if (sourceSpans.length > 0) existing.sourceSpans = sourceSpans;
				}
				continue;
			}
			if (reuseBase && parsed == null) {
				parsed = [for (i in 0...index) target.baseFunctions[i]];
				reuseBase = false;
			}
			var offsets = input.readBytes(offsetsSize),
				vars = input.readBytes(varsSize),
				sourceSpans = readSourceSpans(targetModule, nops);
			if (sourceSpans == null) return false;
			if (parsed != null)
				parsed.push({
					stableId: stableId,
					start: fnStart,
					large: large,
					offsets: offsets,
					vars: vars,
					sourceSpans: sourceSpans.length == 0 ? null : sourceSpans
				});
		}
		if (target != null && parsed != null) {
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

	function skipSourceSpans(targetModule:Module, nops:Int):Bool {
		var count = input.readInt32();
		if (count != 0 && count != nops) return false;
		var debugFileCount = targetModule.code.debugFiles.length;
		for (_ in 0...count) {
			var file = input.readInt32(),
				line = input.readInt32(),
				column = input.readInt32(),
				endLine = input.readInt32(),
				endColumn = input.readInt32(),
				_ = input.readInt32(),
				start = input.readInt32(),
				end = input.readInt32(),
				flags = input.readInt32();
			if (file < 0 || file >= debugFileCount || line < 1 || column < 1 || endLine < line
				|| endColumn < 1
				|| endLine == line && endColumn < column || flags < 0
				|| !((start == -1 && end == -1) || (start >= 0 && end >= start))) return false;
		}
		return true;
	}

	function readSourceSpans(targetModule:Module, nops:Int):Null<Array<Null<Module.OpcodeSourceSpan>>> {
		var count = input.readInt32();
		if (count != 0 && count != nops) return null;
		var spans:Array<Null<Module.OpcodeSourceSpan>> = [];
		var debugFiles = targetModule.code.debugFiles;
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
			if (file < 0 || file >= debugFiles.length || line < 1 || column < 1 || endLine < line
				|| endColumn < 1
				|| endLine == line && endColumn < column || flags < 0
				|| !((start == -1 && end == -1) || (start >= 0 && end >= start))) return null;
			spans.push(new Module.OpcodeSourceSpan(debugFiles[file], start, end, line, column, endLine, endColumn,
				sourceHash, flags));
		}
		return spans;
	}

	function cloneForModule(module:Module, identity:Pointer, revision:Int):JitInfo {
		var out = new JitInfo(module, EMPTY_READER, arch);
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
		if (previous != null) {
			out.codeStart = previous.codeStart;
			out.codeEnd = previous.codeEnd;
			out.codeSize = previous.codeSize;
			out.baseFunctions = previous.baseFunctions;
		}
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
			if (fn != null && fn.sourceSpans != null) {
				if (fn.sourceSpans.length > 0)
					owner.module.replaceOpcodeSourceSpans(index, fn.sourceSpans);
				// Handed off to the module; do not retain a duplicate copy on the JIT mapping.
				fn.sourceSpans = null;
			}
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
