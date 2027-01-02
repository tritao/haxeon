package editor.debug;

import compiler.core.Paths;
import platform.HostSystem;
import std.bytes.BytesReader;
using editor.debug.bytecode.Tools;
import compiler.backend.hl.HlModuleReader;
import compiler.backend.hl.HlStaticLink;
import editor.debug.bytecode.Data;

private typedef FunctionIdentity = {
	var stableId:Int;
	var name:String;
	var displayName:String;
	var ifun:Int;
	var sourcePath:String;
	var start:Int;
	var end:Int;
	var line:Int;
	var flags:Int;
}

class OpcodeSourceSpan {
	public final sourcePath:String;
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
	public final sourceHash:Int;
	public final flags:Int;

	public function new(sourcePath:String, start:Int, end:Int, line:Int, column:Int, endLine:Int, endColumn:Int,
			sourceHash:Int, flags:Int) {
		this.sourcePath = sourcePath;
		this.start = start;
		this.end = end;
		this.line = line;
		this.column = column;
		this.endLine = endLine;
		this.endColumn = endColumn;
		this.sourceHash = sourceHash;
		this.flags = flags;
	}
}

/** A function's code of other functions the compiler copied into it. **/
private typedef InlinedCode = {
	/** Frame `i + 1` of the function, frame 0 being the function itself: the frame it was called in comes earlier. **/
	final frames:Array<{parent:Int, name:String, call:Null<OpcodeSourceSpan>}>;
	/** By opcode, its innermost frame. **/
	final instances:Array<Int>;
	final variables:Array<{frame:Int, name:String, register:Int, position:Int}>;
}

/** A variable of an inlined function: `position` is the opcode that sets it, or -1 when it is set on entry. **/
typedef InlineVariable = {name:String, register:Int, position:Int};

private typedef GlobalAccess = {
	var sub:Null<Map<String, GlobalAccess>>;
	var gid:Null<Int>;
}

typedef ModuleProto = {
	var name:String;
	var size:Int;
	var padSize:Int;
	var largestField:Int;
	var fieldNames:Array<String>;
	var parent:Null<ModuleProto>;
	var fields:Map<String, {var name:String;
	var t:HLType;
	var offset:Int;
	}>;
	var methods:Map<String, {t:HLType, index:Int, pindex:Int}>;
}

typedef ModuleEProto = Array<{name:String, size:Int, params:Array<{offset:Int, t:HLType}>}>;

typedef NamedFunction = {stableId:Int, name:String, field:String, ifun:Int};

/** A function's opcodes inlined into another, at `pos` of it, as frame `frame` of it. **/
typedef InlinedCopy = {ifun:Int, pos:Int, frame:Int, name:String, field:String};

/** A function a hot reload compiled, as the VM describes it: `codeStart` is where its compiled code is. **/
typedef PatchedFunction = {
	final ifun:Int;
	final name:String;
	final codeStart:Pointer;
	final code:HLFunction;
	/** The names `code.assigns` index, in their order. **/
	final assignNames:Array<String>;
}

/** A function a hot reload moved to other lines without changing its code: by opcode, a debug file and line. **/
typedef MovedFunction = {
	final ifun:Int;
	final debug:Array<Int>;
}

/** A type a hot reload added, by the indices of the types it names. **/
enum PatchedType {
	PFunction(args:Array<Int>, result:Int, method:Bool);
	PRef(parameter:Int);
	PNull(parameter:Int);
	PPacked(parameter:Int);
	PAbstract(name:String);
	PObject(name:String, parent:Int, fields:Array<{name:String, type:Int}>, isStruct:Bool);
	PVirtual(fields:Array<{name:String, type:Int}>);
	PSimple(kind:Int);
}

class Module {

	public final code:editor.debug.bytecode.Data;
	final fileIndexes:Map<String, Int> = [];
	final functionsByFile:Map<Int, Array<{f:HLFunction, ifun:Int, lmin:Int, lmax:Int}>> = [];
	var globalsOffsets:Array<Int> = [];
	var globalTable:GlobalAccess = {sub: null, gid: null};
	var typeCache:Map<String, HLType> = [];
	final protoCache:Map<String, ModuleProto> = [];
	final eprotoCache:Map<String, ModuleEProto> = [];
	final functionRegsCache:Map<Int, Array<{t:HLType, offset:Int}>> = [];
	var align:Align = new Align(true, 1);
	var reversedHashes:Null<Map<Int, String>>;
	final graphCache:Map<Int, CodeGraph> = [];
	/** By the index the bytecode gives a function. **/
	final methods:Map<Int, {obj:ObjPrototype, field:String}> = [];
	final functionIdentities:Array<FunctionIdentity> = [];
	// The identities by function and by stable id: a module of a whole program has as many as functions, which a scan per lookup
	// would make quadratic to load.
	final identityOfFunction:Map<Int, FunctionIdentity> = [];
	final functionOfStableId:Map<Int, Int> = [];
	/** By function, as its code was compiled: `spanAt` gives where hot reloads have put them since. **/
	final opcodeSourceSpans:Map<Int, Array<Null<OpcodeSourceSpan>>> = [];
	/** Unparsed HLB section-2 span payload and per-function byte offsets, decoded lazily on demand. **/
	var rawSpanBytes:Null<std.bytes.Bytes>;
	var rawSpanFiles:Array<String> = [];
	final rawSpanOffsets:Map<Int, Int> = [];
	final spanSourcePairs:Map<String, {path:String, sourceHash:Int}> = [];
	/** By function, the code inlined into it. **/
	final inlined:Map<Int, InlinedCode> = [];
	/** The lines, as its `debug`, the code of a function a hot reload moved was compiled at. **/
	final compiledLines:Map<Int, Array<Int>> = [];
	/** The hashes of the compiled sources, and by path that of the last one a hot reload brought. **/
	final knownHashes:Map<Int, Bool> = [];
	final publishedHashes:Map<String, Int> = [];
	final sourceSnapshots:Map<Int, std.bytes.Bytes> = [];
	/** By the index the bytecode gives a function: its place in `code.functions`, natives after them. **/
	public final functionsIndexes:Map<Int, Int> = [];
	/** The functions, types and debug files as the module was loaded, which hot reloads change and add to. **/
	final loadedFunctions:Array<HLFunction>;
	final loadedTypeCount:Int;
	final loadedDebugFileCount:Int;
	/** Where the compiled code of each function a hot reload replaced is, so that a mapping read again changes nothing. **/
	final patchedStarts:Map<Int, Pointer> = [];
	final stringIndexes:Map<String, Int> = [];
	/** How many times hot reloads have changed a function's code or its lines. **/
	public var patchCount(default, null):Int = 0;
	final isWindows = HostSystem.isWindows();
	var closureContextId:Int = 0;

	/** Reads a program's `bytecode`; `init` completes it once the program said how it lays out memory. **/
	public function new(bytecode:std.bytes.Bytes) {
		var data = HlStaticLink.isSectioned(bytecode) ? HlStaticLink.link(bytecode) : bytecode;
		var version = data.length > 3 ? data.get(3) : 0;
		var input = new BytesReader(data);
		code = new editor.debug.bytecode.Reader(input).read();
		if (!code.hasDebug)
			throw new Exception("Debug info not available in the bytecode");
		loadedFunctions = code.functions.copy();
		loadedTypeCount = code.types.length;
		loadedDebugFileCount = code.debugFiles.length;
		indexFunctions();
		if (version >= 7) readDebugSections(data, input.position);
	}

	public function getMethodContext(fidx:Int):Null<{obj:ObjPrototype, field:String}> {
		return fidx < 0 || fidx >= code.functions.length ? null : methods.get(code.functions[fidx].findex);
	}

	/**
	 * The function of the static `name` (`Class.field` or `pkg.Class.field`) as the function `from` would write it: the one of that
	 * full name, else that of `from`'s package, else the only one whose full name ends with it. A function with a method context is
	 * an instance method, which, as a constructor, takes an object, so neither is one of them.
	 */
	public function resolveStaticFunction(name:String, from:Int):Null<Int> {
		var packaged:Null<String> = null, context = identityOfFunction.get(from);
		if (context != null) {
			var parts = context.name.split(".");
			if (parts.length > 2) {
				parts.truncate(parts.length - 2);
				packaged = parts.join(".") + "." + name;
			}
		}
		var suffix = "." + name;
		var inPackage:Null<Int> = null;
		var ending:Array<FunctionIdentity> = [];
		for (identity in functionIdentities) {
			if (identity.displayName == "new" || getMethodContext(identity.ifun) != null)
				continue;
			if (identity.name == name)
				return identity.ifun;
			if (identity.name == packaged)
				inPackage = identity.ifun;
			else if (identity.name.endsWith(suffix) && !identity.name.startsWith("$"))
				ending.push(identity);
		}
		if (inPackage != null)
			return inPackage;
		if (ending.length > 1) {
			var names = [for (identity in ending) identity.name];
			std.Comparison.sort(names);
			throw new Exception('Function "$name" is ambiguous: ' + names.join(", "));
		}
		return ending.length == 0 ? null : ending[0].ifun;
	}

	public function getNamedFunctions():Array<NamedFunction> {
		var result = [];
		var explicit = new Map<Int, Bool>();
		for (identity in functionIdentities) {
			result.push({
				stableId: identity.stableId,
				name: identity.name,
				field: identity.displayName,
				ifun: identity.ifun
			});
			explicit.set(identity.ifun, true);
		}
		for (ifun in 0...code.functions.length) {
			if (explicit.exists(ifun)) continue;
			var context = getMethodContext(ifun);
			if (context == null) continue;
			var objectName = context.obj.name.split("$").join("");
			var field = context.field == "__constructor__" ? "new" : context.field;
			result.push({
				stableId: code.functions[ifun].findex,
				name: objectName + "." + field,
				field: field,
				ifun: ifun
			});
		}
		return result;
	}

	public function getStableFunctionId(ifun:Int):Int {
		var identity = identityOfFunction.get(ifun);
		return identity != null ? identity.stableId : code.functions[ifun].findex;
	}

	public function getFunctionDebugName(ifun:Int):Null<String> {
		var identity = identityOfFunction.get(ifun);
		return identity != null ? identity.name : null;
	}

	public function getFunctionDisplayName(ifun:Int):String {
		var identity = identityOfFunction.get(ifun);
		if (identity != null) return identity.displayName;
		var context = getMethodContext(ifun);
		if (context != null) return context.obj.name.split("$").join("") + "." + (context.field == "__constructor__"
			? "new" : context.field);
		return "function " + code.functions[ifun].findex;
	}

	public function hasOpcodeSourceSpans(ifun:Int):Bool
		return opcodeSourceSpans.exists(ifun) || rawSpanOffsets.exists(ifun);

	function ensureOpcodeSourceSpans(ifun:Int):Null<Array<Null<OpcodeSourceSpan>>> {
		var mappings = opcodeSourceSpans.get(ifun);
		if (mappings != null) return mappings;
		var offset = rawSpanOffsets.get(ifun), bytes = rawSpanBytes;
		if (offset == null || bytes == null) return null;
		var input = new BytesReader(bytes, offset);
		var nops = code.functions[ifun].ops.length;
		mappings = [for (_ in 0...nops) null];
		for (_ in 0...readUnsignedIndex(input)) {
			var opcode = readUnsignedIndex(input),
				file = readUnsignedIndex(input),
				start = readIndex(input) - 1,
				end = readIndex(input) - 1,
				line = readUnsignedIndex(input),
				column = readUnsignedIndex(input),
				endLine = readUnsignedIndex(input),
				endColumn = readUnsignedIndex(input),
				sourceHash = input.readInt32(),
				flags = readUnsignedIndex(input);
			mappings[opcode] = new OpcodeSourceSpan(rawSpanFiles[file], start, end, line, column, endLine, endColumn,
				sourceHash, flags);
		}
		rawSpanOffsets.remove(ifun);
		opcodeSourceSpans.set(ifun, mappings);
		return mappings;
	}

	public function replaceOpcodeSourceSpans(ifun:Int, spans:Array<Null<OpcodeSourceSpan>>):Void {
		for (span in spans) {
			if (span == null) continue;
			if (span.sourceHash != 0 && !knownHashes.exists(span.sourceHash)) {
				knownHashes.set(span.sourceHash, true);
				publishedHashes.set(span.sourcePath, span.sourceHash);
			}
			recordSpanSource(span.sourcePath, span.sourceHash);
		}
		rawSpanOffsets.remove(ifun);
		opcodeSourceSpans.set(ifun, spans);
	}

	function recordSpanSource(path:String, sourceHash:Int):Void {
		if (sourceHash == 0) return;
		var key = path + ":" + sourceHash;
		if (!spanSourcePairs.exists(key))
			spanSourcePairs.set(key, {path: path, sourceHash: sourceHash});
	}

	/**
		The source of the opcode as the program now has it. A function a hot reload left as it was is as the last source of its
		file it brought says, at the lines it moved to.
	 **/
	function spanAt(ifun:Int, opcode:Int):Null<OpcodeSourceSpan> {
		var mappings = ensureOpcodeSourceSpans(ifun),
			span = mappings == null || opcode < 0 || opcode >= mappings.length ? null : mappings[opcode];
		if (span == null) return null;
		var compiled = compiledLines.get(ifun), line = (opcode << 1) + 1;
		var moved = compiled == null ? 0 : code.functions[ifun].debug[line] - compiled[line];
		// With no new source of a moved function's file, there is none to compare the file with.
		var hash = publishedHashes.get(span.sourcePath) ?? (moved == 0 ? span.sourceHash : 0);
		if (moved == 0 && hash == span.sourceHash) return span;
		return new OpcodeSourceSpan(span.sourcePath, span.start, span.end, span.line + moved, span.column,
			span.endLine + moved, span.endColumn, hash, span.flags);
	}

	public function addSourceSnapshot(sourceHash:Int, content:std.bytes.Bytes):Bool {
		if (sourceHash == 0 || hashSource(content) != sourceHash) return false;
		var existing = sourceSnapshots.get(sourceHash);
		if (existing != null && existing.compare(content) != 0) return false;
		sourceSnapshots.set(sourceHash, content);
		return true;
	}

	public function getSourceSnapshot(sourceHash:Int):Null<std.bytes.Bytes>
		return sourceSnapshots.get(sourceHash);

	public function getLoadedSourceSnapshots() {
		var result = [];
		for (pair in spanSourcePairs) {
			var content = sourceSnapshots.get(pair.sourceHash);
			if (content == null) continue;
			result.push({path: pair.path, sourceHash: pair.sourceHash, content: content});
		}
		return result;
	}

	public function getSourceSnapshotCount():Int {
		var count = 0;
		for (_ in sourceSnapshots) count++;
		return count;
	}

	function indexFunctions():Void {
		for (t in code.types)
			switch (t) {
				case HObj(o), HStruct(o):
					for (f in o.proto)
						methods.set(f.findex, {obj: o, field: f.name});
					for (b in o.bindings)
						methods.set(b.mid, {obj: o, field: fieldName(o, b.fid)});
				default:
			}

		// init files
		for (i in 0...code.debugFiles.length)
			indexFile(i);

		for (ifun in 0...code.functions.length)
			indexFunction(ifun);
		indexNatives();
	}

	function indexFile(i:Int):Void {
		var f = code.debugFiles[i];
		fileIndexes.set(f, i);
		var low = f.split("\\").join("/").toLowerCase();
		fileIndexes.set(low, i);
		var fileOnly = Paths.withoutDirectory(low);
		if (!fileIndexes.exists(fileOnly)) {
			fileIndexes.set(fileOnly, i);
			if (fileOnly.endsWith(".hx"))
				fileIndexes.set(fileOnly.removeSuffix(".hx"), i);
		}
	}

	/** Records the function and the lines it spans in each file. **/
	function indexFunction(ifun:Int):Void {
		var f = code.functions[ifun];
		var files = new Map();
		functionsIndexes.set(f.findex, ifun);
		function add(ifile:Int, dline:Int) {
			var inf = files.get(ifile);
			if (inf == null) {
				inf = {f: f, ifun: ifun, lmin: 1000000, lmax: -1};
				files.set(ifile, inf);
				var fl = functionsByFile.get(ifile);
				if (fl == null) {
					fl = [];
					functionsByFile.set(ifile, fl);
				}
				fl.push(inf);
			}
			if (dline < inf.lmin) inf.lmin = dline;
			if (dline > inf.lmax) inf.lmax = dline;
		}
		for (i in 0...f.debug.length >> 1)
			add(f.debug[i << 1], f.debug[(i << 1) + 1]);
		var code = inlined.get(ifun);
		if (code != null)
			for (frame in code.frames) {
				var call = frame.call;
				if (call == null) continue;
				var ifile = fileIndexes.get(call.sourcePath);
				if (ifile != null) add(ifile, call.line);
			}
	}

	/** Natives come after the functions, so adding a function moves them. **/
	function indexNatives():Void {
		for (i in 0...code.natives.length)
			functionsIndexes.set(code.natives[i].findex, code.functions.length + i);
	}

	/** The function as the module was loaded with it, which the module's compiled code still holds. **/
	public function loadedFunction(ifun:Int):Null<HLFunction>
		return ifun < 0 || ifun >= loadedFunctions.length ? null : loadedFunctions[ifun];

	public function loadedFunctionCount():Int
		return loadedFunctions.length;

	/** Adds the debug files hot reloads brought, numbered on from the `loaded` ones. False when the numbering disagrees. **/
	public function addPatchedFiles(loaded:Int, files:Array<String>):Bool {
		if (files.length == 0) return true;
		if (loaded != loadedDebugFileCount) return false;
		for (i in 0...files.length)
			if (loaded + i == code.debugFiles.length) {
				code.debugFiles.push(files[i]);
				indexFile(loaded + i);
			}
		return true;
	}

	/** Adds the types hot reloads brought, numbered on from the `loaded` ones. False when the numbering disagrees. **/
	public function addPatchedTypes(loaded:Int, types:Array<PatchedType>):Bool {
		if (types.length == 0) return true;
		if (loaded != loadedTypeCount) return false;
		var first = code.types.length, end = loaded + types.length;
		if (end <= first) return true;
		for (_ in first...end) code.types.push(HVoid);
		var built = new Map<Int, Bool>();
		function build(index:Int):HLType {
			if (index < 0 || index >= end) throw new Exception("Invalid patched type " + index);
			if (index < first || built.exists(index)) return code.types[index];
			var type:HLType = switch (types[index - loaded]) {
				case PFunction(args, result, method):
					var fun = {args: [for (a in args) HAt(a)], ret: HAt(result)};
					method ? HMethod(fun) : HFun(fun);
				case PRef(parameter): HRef(build(parameter));
				case PNull(parameter): HNull(build(parameter));
				case PPacked(parameter): HPacked({v: HAt(parameter)});
				case PAbstract(name): HAbstract(name);
				case PObject(name, parent, fields, isStruct):
					var proto:ObjPrototype = {
						name: name,
						tsuper: parent < 0 ? null : HAt(parent),
						fields: [for (f in fields) {name: f.name, t: HAt(f.type)}],
						proto: [],
						globalValue: null,
						bindings: []
					};
					isStruct ? HStruct(proto) : HObj(proto);
				case PVirtual(fields): HVirtual([for (f in fields) {name: f.name, t: HAt(f.type)}]);
				case PSimple(kind): simpleType(kind);
			};
			built.set(index, true);
			code.types[index] = type;
			return type;
		}
		for (index in first...end) build(index);
		function fix(type:HLType):HLType
			return switch (type) {
				case HAt(i): build(i);
				default: type;
			}
		for (index in first...end)
			switch (code.types[index]) {
				case HFun(fun), HMethod(fun):
					for (i in 0...fun.args.length) fun.args[i] = fix(fun.args[i]);
					fun.ret = fix(fun.ret);
				case HObj(o), HStruct(o):
					var parent = o.tsuper;
					if (parent != null) o.tsuper = fix(parent);
					for (f in o.fields) f.t = fix(f.t);
					if (!typeCache.exists(o.name)) typeCache.set(o.name, code.types[index]);
				case HVirtual(fields):
					for (f in fields) f.t = fix(f.t);
				case HPacked(packed):
					packed.v = fix(packed.v);
				default:
			}
		return true;
	}

	/** The type of a kind that names no other. **/
	static function simpleType(kind:Int):HLType
		return switch (kind) {
			case 0: HVoid;
			case 1: HUi8;
			case 2: HUi16;
			case 3: HI32;
			case 4: HI64;
			case 5: HF32;
			case 6: HF64;
			case 7: HBool;
			case 8: HBytes;
			case 9: HDyn;
			case 12: HArray;
			case 13: HType;
			case 16: HDynObj;
			case 23: HGUID;
			default: throw new Exception("Unsupported patched type kind " + kind);
		}

	/**
		Reads the function as a hot reload compiled it from now on: its code, lines and locals. Functions hot reloads add
		are appended, in the order of their indices. False when the index names none.
	 **/
	public function patchFunction(patched:PatchedFunction):Bool {
		var ifun = patched.ifun;
		if (ifun < 0 || ifun > code.functions.length) return false;
		var added = ifun == code.functions.length;
		var movedOnly = false;
		if (!added) {
			var start = patchedStarts.get(ifun), current = code.functions[ifun];
			if (start != null && start == patched.codeStart) {
				if (sameLines(current.debug, patched.code.debug))
					return true;
				movedOnly = true;
				if (!compiledLines.exists(ifun)) compiledLines.set(ifun, current.debug);
			}
		}
		if (!movedOnly) compiledLines.remove(ifun);
		var fn = patched.code;
		for (i in 0...fn.assigns.length)
			fn.assigns[i].varName = internString(patched.assignNames[i]);
		patchedStarts.set(ifun, patched.codeStart);
		patchCount++;
		graphCache.remove(ifun);
		functionRegsCache.remove(ifun);
		opcodeSourceSpans.remove(ifun);
		rawSpanOffsets.remove(ifun);
		inlined.remove(ifun);
		if (added) {
			code.functions.push(fn);
			indexNatives();
			var identity = {
				stableId: fn.findex,
				name: patched.name,
				displayName: patched.name.split(".").pop() ?? patched.name,
				ifun: ifun,
				sourcePath: "",
				start: -1,
				end: -1,
				line: 0,
				flags: 0
			};
			if (patched.name != "") {
				functionIdentities.push(identity);
				identityOfFunction.set(ifun, identity);
				functionOfStableId.set(fn.findex, ifun);
			}
		} else {
			code.functions[ifun] = fn;
			unindexFunction(ifun);
		}
		indexFunction(ifun);
		return true;
	}

	/**
		Takes the lines the program now has the functions at that hot reloads moved without changing them. One moved before and
		not listed is back where it was compiled. False when a function or its opcode count is not the module's.
	 **/
	public function moveFunctions(moved:Array<MovedFunction>):Bool {
		var listed = [for (entry in moved) entry.ifun => true];
		for (ifun => compiled in compiledLines)
			if (!patchedStarts.exists(ifun) && !listed.exists(ifun))
				moved.push({ifun: ifun, debug: compiled});
		for (entry in moved) {
			var ifun = entry.ifun, loaded = loadedFunction(ifun);
			if (loaded == null || entry.debug.length != loaded.debug.length) return false;
			var current = code.functions[ifun];
			// a patched function comes with its code, lines included
			if (patchedStarts.exists(ifun) || sameLines(current.debug, entry.debug)) continue;
			code.functions[ifun] = {
				t: loaded.t,
				findex: loaded.findex,
				regs: loaded.regs,
				ops: loaded.ops,
				debug: entry.debug,
				assigns: loaded.assigns
			};
			if (sameLines(loaded.debug, entry.debug))
				compiledLines.remove(ifun);
			else
				compiledLines.set(ifun, loaded.debug);
			unindexFunction(ifun);
			indexFunction(ifun);
			patchCount++;
		}
		return true;
	}

	/** Takes the function out of the files' lists, to be indexed again. **/
	function unindexFunction(ifun:Int):Void {
		for (functions in functionsByFile)
			for (entry in functions.copy())
				if (entry.ifun == ifun) functions.remove(entry);
	}

	static function sameLines(a:Array<Int>, b:Array<Int>):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length)
			if (a[i] != b[i]) return false;
		return true;
	}

	function internString(value:String):Int {
		if (!stringIndexes.keys().hasNext())
			for (i in 0...code.strings.length)
				stringIndexes.set(code.strings[i], i);
		var index = stringIndexes.get(value);
		if (index != null) return index;
		index = code.strings.length;
		code.strings.push(value);
		stringIndexes.set(value, index);
		reversedHashes = null;
		return index;
	}

	function readDebugSections(data:std.bytes.Bytes, position:Int) {
		var input = new BytesReader(data, position);
		var count = readUnsignedIndex(input);
		var sections = [], seen = new Map<String, Bool>();
		for (_ in 0...count) {
			var kind = readUnsignedIndex(input);
			var version = readUnsignedIndex(input);
			var flags = readUnsignedIndex(input);
			var length = readUnsignedIndex(input);
			var key = kind + ":" + version;
			if (kind <= 0 || version <= 0 || length > data.length - input.position || seen.exists(key))
				throw new Exception("Invalid HLB debug section");
			seen.set(key, true);
			var payload = input.readBytes(length);
			if (flags & 1 != 0) {
				var compressed = new BytesReader(payload);
				var size = readUnsignedIndex(compressed);
				payload = std.compression.Lz4Block.decompress(payload, compressed.position,
					payload.length - compressed.position,
					size);
			}
			sections.push({kind: kind, version: version, payload: payload});
		}
		if (input.position != data.length) throw new Exception("Trailing data after HLB debug sections");
		for (section in sections)
			if (section.kind == 1 && section.version == 1) readFunctionIdentities(section.payload);
		for (section in sections) if (section.kind == 2 && section.version == 2) readOpcodeSourceSpans(section.payload);
		for (section in sections) if (section.kind == 3 && section.version == 1) readSourceSnapshots(section.payload);
		for (section in sections) if (section.kind == 5 && section.version == 1) readInlineFrames(section.payload);
	}

	function readSourceSnapshots(bytes:std.bytes.Bytes) {
		var input = new BytesReader(bytes), seen = new Map<Int, Bool>();
		for (_ in 0...readUnsignedIndex(input)) {
			var sourceHash = input.readInt32(), content = input.readBytes(readUnsignedIndex(input));
			if (seen.exists(sourceHash) || !addSourceSnapshot(sourceHash, content))
				throw new Exception("Invalid HLB source snapshot");
			seen.set(sourceHash, true);
		}
		if (input.position != input.length) throw new Exception("Trailing data in HLB source snapshots");
	}

	/** FNV-1a of a source's bytes, as the compiler records it. */
	public static function hashSource(bytes:std.bytes.Bytes):Int {
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...bytes.length) hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	function readFunctionIdentities(bytes:std.bytes.Bytes) {
		var input = new BytesReader(bytes);
		var count = readUnsignedIndex(input);
		var functionIds = new Map<Int, Bool>();
		for (_ in 0...count) {
			var stableId = readUnsignedIndex(input);
			var functionIndex = readUnsignedIndex(input);
			var name = readSizedString(input);
			var displayName = readSizedString(input);
			var sourcePath = readSizedString(input);
			var start = readIndex(input) - 1;
			var end = readIndex(input) - 1;
			var line = readUnsignedIndex(input);
			var flags = readUnsignedIndex(input);
			var ifun = functionsIndexes.get(functionIndex);
			if (ifun == null || ifun >= code.functions.length || name == "" || displayName == ""
				|| functionOfStableId.exists(stableId) || functionIds.exists(functionIndex))
				throw new Exception("Invalid HLB function identity");
			functionIds.set(functionIndex, true);
			var identity = {
				stableId: stableId,
				name: name,
				displayName: displayName,
				ifun: ifun,
				sourcePath: sourcePath,
				start: start,
				end: end,
				line: line,
				flags: flags
			};
			functionIdentities.push(identity);
			identityOfFunction.set(ifun, identity);
			functionOfStableId.set(stableId, ifun);
		}
		if (input.position != input.length) throw new Exception("Trailing data in HLB function identities");
	}

	function readOpcodeSourceSpans(bytes:std.bytes.Bytes) {
		var input = new BytesReader(bytes), files = [];
		for (_ in 0...readUnsignedIndex(input)) files.push(readSizedString(input));
		var seenFunctions = new Map<Int, Bool>();
		var seenOpcodes:Array<Int> = [];
		var stamp = 0;
		for (_ in 0...readUnsignedIndex(input)) {
			var stableId = readUnsignedIndex(input), ifun = functionOfStableId.get(stableId);
			if (ifun == null || seenFunctions.exists(stableId))
				throw new Exception("Invalid HLB opcode source-span function");
			seenFunctions.set(stableId, true);
			var entryOffset = input.position;
			var nops = code.functions[ifun].ops.length;
			stamp++;
			while (seenOpcodes.length < nops) seenOpcodes.push(0);
			for (_ in 0...readUnsignedIndex(input)) {
				var opcode = readUnsignedIndex(input),
					file = readUnsignedIndex(input),
					start = readIndex(input) - 1,
					end = readIndex(input) - 1,
					line = readUnsignedIndex(input),
					column = readUnsignedIndex(input),
					endLine = readUnsignedIndex(input),
					endColumn = readUnsignedIndex(input),
					sourceHash = input.readInt32(),
					flags = readUnsignedIndex(input);
				knownHashes.set(sourceHash, true);
				var validRange = start == -1 && end == -1 || start >= 0 && end >= start;
				if (opcode >= nops || file >= files.length || seenOpcodes[opcode] == stamp
					|| line < 1 || column < 1 || endLine < line || endColumn < 1
					|| endLine == line && endColumn < column || flags < 0
					|| !validRange) throw new Exception("Invalid HLB opcode source span");
				seenOpcodes[opcode] = stamp;
				recordSpanSource(files[file], sourceHash);
			}
			rawSpanOffsets.set(ifun, entryOffset);
		}
		if (input.position != input.length) throw new Exception("Trailing data in HLB opcode source spans");
		rawSpanBytes = bytes;
		rawSpanFiles = files;
	}

	function readInlineFrames(bytes:std.bytes.Bytes) {
		var section = HlModuleReader.inlineFrames(bytes);
		function text(names:Array<String>, index:Int):String {
			if (index >= names.length) throw new Exception("Invalid HLB inline frame name");
			return names[index];
		}
		for (entry in section.functions) {
			var ifun = functionsIndexes.get(entry.functionIndex);
			if (ifun == null || ifun >= code.functions.length || inlined.exists(ifun))
				throw new Exception("Invalid HLB inline frame function");
			var ops = code.functions[ifun].ops.length;
			var instances = [for (_ in 0...ops) 0];
			for (range in entry.ranges) {
				if (range.first + range.count > ops || range.frame >= entry.frames.length)
					throw new Exception("Invalid HLB inline frame range");
				for (opcode in range.first...range.first + range.count) instances[opcode] = range.frame + 1;
			}
			var frames = [];
			for (index in 0...entry.frames.length) {
				var frame = entry.frames[index], call = frame.call;
				if (frame.parent > index) throw new Exception("Invalid HLB inline frame parent");
				frames.push({
					parent: frame.parent,
					name: text(section.names, frame.name),
					call: call == null ? null : new OpcodeSourceSpan(text(section.files, call.file), call.start,
						call.end, call.line, call.column, call.endLine, call.endColumn, call.sourceHash, 0)
				});
				if (call != null) knownHashes.set(call.sourceHash, true);
			}
			var variables = [for (variable in entry.variables) {
				if (variable.frame >= frames.length
					|| variable.register >= code.functions[ifun].regs.length || variable.position >= ops)
					throw new Exception("Invalid HLB inline variable");
				{
					frame: variable.frame + 1,
					name: text(section.names, variable.name),
					register: variable.register,
					position: variable.position
				}
			}];
			inlined.set(ifun, {frames: frames, instances: instances, variables: variables});
			// a call may be the only code of its line
			indexFunction(ifun);
		}
	}

	/** The innermost inlined frame of the opcode, or 0 for the function's own code. **/
	public function inlineFrameAt(ifun:Int, pos:Int):Int {
		var code = inlined.get(ifun);
		return code == null || pos < 0 || pos >= code.instances.length ? 0 : code.instances[pos];
	}

	/** The frame that `frame`, not 0, was called in. **/
	public function inlineParent(ifun:Int, frame:Int):Int {
		var code = inlined.get(ifun) ?? throw new Exception("assert");
		return code.frames[frame - 1].parent;
	}

	/** How many calls were inlined to make `frame`. **/
	public function inlineDepth(ifun:Int, frame:Int):Int {
		var depth = 0;
		while (frame != 0) {
			frame = inlineParent(ifun, frame);
			depth++;
		}
		return depth;
	}

	/** Whether the opcode is in `frame`, its own code or that of a call inlined into it. **/
	public function isInInlineFrame(ifun:Int, pos:Int, frame:Int):Bool {
		var at = inlineFrameAt(ifun, pos);
		while (at != frame && at != 0)
			at = inlineParent(ifun, at);
		return at == frame;
	}

	/** The name of the function inlined as `frame`, not 0. **/
	public function inlineName(ifun:Int, frame:Int):String {
		var code = inlined.get(ifun) ?? throw new Exception("assert");
		return code.frames[frame - 1].name;
	}

	/** The variables of the inlined `frame`, not 0, in the order the code records them. **/
	public function inlineVariables(ifun:Int, frame:Int):Array<InlineVariable> {
		var code = inlined.get(ifun) ?? throw new Exception("assert");
		return [for (variable in code.variables)
			if (variable.frame == frame)
			{name: variable.name, register: variable.register, position: variable.position}];
	}

	/** The source of `frame` at the opcode, which is in it: its own, or that of the call the opcode is inlined under. **/
	public function resolveFrame(ifun:Int, pos:Int, frame:Int) {
		var at = inlineFrameAt(ifun, pos);
		if (at == frame) return resolveSymbol(ifun, pos);
		while (at != 0 && inlineParent(ifun, at) != frame)
			at = inlineParent(ifun, at);
		var code = inlined.get(ifun), call = at == 0 || code == null ? null : code.frames[at - 1].call;
		if (call == null) {
			var own = resolveSymbol(ifun, pos);
			return {
				file: own.file,
				line: 0,
				column: 0,
				endLine: 0,
				endColumn: 0,
				sourceHash: 0,
				start: -1,
				end: -1,
				flags: 1
			};
		}
		var moved = movedLines(ifun, call.sourcePath);
		return {
			file: call.sourcePath,
			line: call.line + moved,
			column: call.column,
			endLine: call.endLine + moved,
			endColumn: call.endColumn,
			sourceHash: publishedHashes.get(call.sourcePath) ?? (moved == 0 ? call.sourceHash : 0),
			start: call.start,
			end: call.end,
			flags: call.flags
		};
	}

	/** How far a hot reload moved the function's own code of `path` without changing it. **/
	function movedLines(ifun:Int, path:String):Int {
		var compiled = compiledLines.get(ifun), file = fileIndexes.get(path);
		if (compiled == null || file == null) return 0;
		var debug = code.functions[ifun].debug;
		for (pos in 0...(debug.length >> 1))
			if (debug[pos << 1] == file && inlineFrameAt(ifun, pos) == 0)
				return debug[(pos << 1) + 1] - compiled[(pos << 1) + 1];
		return 0;
	}

	/** Where each inlined copy of the function `name` begins: `field` is the name without its class. **/
	public function getInlinedCopies(name:String):Array<InlinedCopy> {
		var result:Array<InlinedCopy> = [];
		for (ifun => code in inlined) {
			for (index in 0...code.frames.length) {
				var full = code.frames[index].name, field = full.split(".").pop() ?? full;
				if (full != name && field != name) continue;
				for (pos in 0...code.instances.length)
					if (isInInlineFrame(ifun, pos, index + 1)) {
						result.push({ifun: ifun, pos: pos, frame: index + 1, name: full, field: field});
						break;
					}
			}
		}
		result.sort(function(a, b) return a.ifun != b.ifun ? a.ifun - b.ifun : a.pos - b.pos);
		return result;
	}

	static function readSizedString(input:BytesReader) {
		var length = readUnsignedIndex(input);
		return input.readString(length);
	}

	static function readUnsignedIndex(input:BytesReader) {
		var value = readIndex(input);
		if (value < 0) throw new Exception("Negative HLB unsigned index");
		return value;
	}

	static function readIndex(input:BytesReader) {
		var b = input.readUInt8();
		if (b & 0x80 == 0) return b & 0x7F;
		if (b & 0x40 == 0) {
			var value = input.readUInt8() | ((b & 31) << 8);
			return b & 0x20 == 0 ? value : -value;
		}
		var value = ((b & 31) << 24) | (input.readUInt8() << 16) | (input.readUInt8() << 8) | input.readUInt8();
		return b & 0x20 == 0 ? value : -value;
	}

	function fieldName(o:ObjPrototype, fid:Int):String {
		var pl = [];
		var fcount = 0;
		while (true) {
			pl.push(o);
			fcount += o.fields.length;
			if (o.tsuper == null) break;
			switch (o.tsuper) {
				case HObj(s): o = s;
				default: throw new Exception("assert");
			}
		}
		if (fid < 0 || fid >= fcount)
			throw new Exception("assert");
		for (i in 0...pl.length) {
			var o = pl[pl.length - i - 1];
			if (fid < o.fields.length)
				return o.fields[fid].name;
			fid -= o.fields.length;
		}
		throw new Exception("assert");
	}

	public function init(align:Align) {
		this.align = align;

		// init globals
		var globalsPos = 0;
		globalsOffsets = [];
		for (g in code.globals) {
			globalsPos += align.padSize(globalsPos, g);
			globalsOffsets.push(globalsPos);
			globalsPos += align.typeSize(g);
		}

		globalTable = {
			sub: new Map(),
			gid: null
		};
		function addGlobal(path:Array<String>, gid:Int) {
			var t = globalTable;
			for (p in path) {
				var sub = t.sub;
				if (sub == null)
					t.sub = sub = new Map();
				var next = sub.get(p);
				if (next == null) {
					next = {sub: null, gid: null};
					sub.set(p, next);
				}
				t = next;
			}
			t.gid = gid;
		}
		typeCache = [];
		for (t in code.types)
			switch (t) {
				case HObj(o), HStruct(o):
					typeCache.set(o.name, t);
					var global = o.globalValue;
					if (global == null)
						continue;
					var path = o.name.split(".");
					addGlobal(path, global);
					// Add abstract type's original name as alias
					var hasAlias = false;
					var apath = [path[0]];
					for (i in 1...path.length) {
						var n0 = apath[apath.length - 1];
						var n1 = path[i];
						if (n0.startsWith("_") && n1.endsWith("_Impl_")) {
							hasAlias = true;
							n1 = n1.removeSuffix("_Impl_");
							apath.pop();
						}
						apath.push(n1);
					}
					if (hasAlias) addGlobal(apath, global);
				case HEnum(e):
					var name = e.name, global = e.globalValue;
					if (name == null)
						continue;
					typeCache.set(name, t);
					if (global != null)
						addGlobal(name.split("."), global);
				default:
			}
	}

	public function getObjectProto(o:ObjPrototype, isStruct:Bool):ModuleProto {

		var p = protoCache.get(o.name);
		if (p != null)
			return p;

		var parent = o.tsuper == null ? null : switch (o.tsuper) {
			case HObj(o), HStruct(o): getObjectProto(o, isStruct);
			default: throw new Exception("assert");
		};
		var abi = HlRuntimeAbi.forAlign(align);
		var size = parent == null ? (isStruct ? 0 : abi.vobjSize) : parent.size - parent.padSize;
		var largestField = parent == null ? size : parent.largestField;
		var fields:Map<String, {name:String, t:HLType, offset:Int}> = parent == null ? [] : parent.fields.copy();
		var mindex = 0;
		var methods:Map<String, {t:HLType, index:Int, pindex:Int}> = parent == null ? [] : parent.methods.copy();
		for (_ in methods) mindex++;

		for (f in o.fields) {
			var pad = f.t;
			switch (pad) {
				case HPacked(t):
					// align on packed largest field
					switch (t.v) {
						case HStruct(o):
							var large = getObjectProto(o, true).largestField;
							var pad = size % large;
							if (pad != 0)
								size += large - pad;
							if (large > largestField)
								largestField = large;
						default: throw new Exception("assert");
					}
				default:
					size += align.padStruct(size, pad);
			}
			fields.set(f.name, {name: f.name, t: f.t, offset: size});
			size += switch (f.t) {
				case HPacked({v: HStruct(o)}): getObjectProto(o, true).size;
				case HPacked(_): throw new Exception("assert");
				default:
					var sz = align.typeSize(f.t);
					if (sz > largestField) largestField = sz;
					sz;
			}
		}

		var padSize = 0;
		if (largestField > 0) {
			var pad = size % largestField;
			if (pad != 0) {
				padSize = largestField - pad;
				size += padSize;
			}
		}

		for (m in o.proto) {
			var idx = functionsIndexes.get(m.findex) ?? throw new Exception("assert");
			var f = code.functions[idx];
			// parent methods are placed before child
			if (parent != null && m.pindex >= 0) {
				var v = parent.methods.get(m.name);
				if (v != null)
					methods.set(m.name, {t: f.t, index: v.index, pindex: m.pindex});
				else
					methods.set(m.name, {t: f.t, index: mindex++, pindex: m.pindex});
			} else {
				methods.set(m.name, {t: f.t, index: mindex++, pindex: m.pindex});
			}
		}

		p = {
			name: o.name,
			size: size,
			padSize: padSize,
			largestField: largestField,
			parent: parent,
			fields: fields,
			methods: methods,
			fieldNames: [for (o in o.fields) o.name]
		};
		protoCache.set(p.name, p);

		return p;
	}

	public function getEnumProto(e:EnumPrototype):ModuleEProto {
		var name = e.name;
		if (name == null)
			e.name = name = "$Closure:" + closureContextId++;
		var p = eprotoCache.get(name);
		if (p != null)
			return p;
		var abi = HlRuntimeAbi.forAlign(align);
		p = [];
		for (c in e.constructs) {
			var size = abi.venumIndex;
			size += align.padStruct(size, HI32);
			size += 4; // index
			var params = [];
			for (t in c.params) {
				size += align.padStruct(size, t);
				params.push({offset: size, t: t});
				size += align.typeSize(t);
			}
			p.push({name: c.name, size: size, params: params});
		}
		eprotoCache.set(name, p);
		return p;
	}

	public function resolveGlobal(path:Array<String>) {
		var g = globalTable;
		while (path.length > 0) {
			if (g.sub == null) break;
			var p = path[0];
			var n = g.sub.get(p);
			if (n == null) break;
			path.shift();
			g = n;
		}
		return g == globalTable || g.gid == null ? null : {type: code.globals[g.gid], offset: globalsOffsets[g.gid]};
	}

	public function resolveType(path:String):Null<HLType> {
		return typeCache.get(path);
	}

	public function resolveEnum(path:String):Null<EnumPrototype> {
		var et = typeCache.get(path);
		return switch (et) {
			case HEnum(e): e;
			default: null;
		}
	}

	public function getFileFunctions(file:String) {
		var ifile = fileIndexes.get(file);
		if (ifile == null)
			ifile = fileIndexes.get(file.split("\\").join("/").toLowerCase());
		if (ifile == null)
			return null;
		var functions = functionsByFile.get(ifile);
		if (functions == null)
			return null;
		return {functions: functions, fidx: ifile};
	}

	public function getBreaks(file:String, line:Int, ?column:Int) {
		var ffuns = getFileFunctions(file);
		if (ffuns == null)
			return null;

		var breaks:Array<{ifun:Int, pos:Int, frame:Int}> = [];
		var funs = ffuns.functions;
		var matched = [];

		while (breaks.length == 0 && funs.length > 0) {
			for (f in funs) {
				if (f.lmin > line || f.lmax < line) continue;
				matched.push(f);
				collectBreaks(f.ifun, ffuns.fidx, line, breaks);
			}
			// breakpoint not found ? move to the next line
			if (breaks.length == 0) {
				funs = matched;
				matched = [];
				line++;
			}
		}
		if (column != null && breaks.length > 0) {
			var best = 0x7FFFFFFF;
			for (point in breaks) {
				var rank = sourceSpanRank(point.ifun, point.pos, point.frame, line, column);
				if (rank < best) best = rank;
			}
			breaks = [for (point in breaks)
				if (sourceSpanRank(point.ifun, point.pos, point.frame, line, column) == best) point];
		}
		return {breaks: breaks, line: line};
	}

	/**
		Adds where the function runs the code of line `line` of the file `file`: once for itself and once for each copy of
		another function inlined into it, in which the calls inlined into the copy are the line they are called from.

		Because of inlining or switch compilation we might have several instances of the same code duplicated within the same
		method, let's match continous groups.
	 **/
	function collectBreaks(ifun:Int, file:Int, line:Int, breaks:Array<{ifun:Int, pos:Int, frame:Int}>):Void {
		var f = code.functions[ifun];
		var copies = inlined.get(ifun), frames = copies == null ? 0 : copies.frames.length;
		for (frame in 0...frames + 1) {
			var first = -1, grouped = false, groupSpan = -1;
			for (pos in 0...(f.debug.length >> 1)) {
				var own = inlineFrameAt(ifun, pos) == frame;
				if (!own && !isInInlineFrame(ifun, pos, frame)) continue;
				var dfile = f.debug[pos << 1], dline = f.debug[(pos << 1) + 1];
				if (!own) {
					var call = resolveFrame(ifun, pos, frame);
					var index = fileIndexes.get(call.file);
					if (index == null) continue;
					dfile = index;
					dline = call.line;
				}
				if (dfile != file) continue;
				if (dline != line) {
					grouped = false;
					continue;
				}
				// the code of an inlined call is part of the group around it, whose spans it does not compare with
				if (grouped) {
					if (!own) continue;
					if (groupSpan < 0) groupSpan = pos;
					if (sameBreakpointSpan(ifun, groupSpan, pos)) continue;
				}
				grouped = true;
				groupSpan = own ? pos : -1;
				var op = f.ops[pos].getIndex();
				if (first != -1 && first != op) continue;
				first = op;
				// the same opcode for a frame and one around it stops in the innermost
				var known = -1;
				for (i in 0...breaks.length)
					if (breaks[i].ifun == ifun && breaks[i].pos == pos) known = i;
				if (known < 0)
					breaks.push({ifun: ifun, pos: pos, frame: frame});
				else if (inlineDepth(ifun, frame) > inlineDepth(ifun, breaks[known].frame))
					breaks[known] = {ifun: ifun, pos: pos, frame: frame};
			}
		}
	}

	function sameBreakpointSpan(ifun:Int, first:Int, other:Int):Bool {
		if (!hasOpcodeSourceSpans(ifun)) return true;
		var a = spanAt(ifun, first), b = spanAt(ifun, other);
		if (a == null) return b == null;
		return b != null && a.sourcePath == b.sourcePath && a.start == b.start && a.end == b.end
			&& a.line == b.line && a.column == b.column && a.endLine == b.endLine && a.endColumn == b.endColumn;
	}

	public function getBreakpointLocations(file:String, line:Int, ?column:Int, ?endLine:Int, ?endColumn:Int) {
		var ffuns = getFileFunctions(file);
		if (ffuns == null) return null;
		var lastLine = endLine == null ? line : endLine;
		var firstColumn = column == null ? 1 : column;
		var lastColumn = endColumn == null ? 0x7FFFFFFF : endColumn;
		var locations = [];
		var seen = new Map<String, Bool>(), fileIndex = ffuns.fidx;
		function addLocation(ifun:Int, path:String, atLine:Int, atColumn:Int, atEndLine:Int, atEndColumn:Int,
				sourceHash:Int, flags:Int) {
			if (fileIndexes.get(path) != fileIndex) return;
			if ((flags & 1) != 0 || atLine < line || atLine > lastLine) return;
			if (atLine == line && atColumn < firstColumn) return;
			if (atLine == lastLine && atColumn > lastColumn) return;
			var key = atLine + ":" + atColumn + ":" + atEndLine + ":" + atEndColumn;
			if (seen.exists(key)) return;
			seen.set(key, true);
			locations.push({
				ifun: ifun,
				line: atLine,
				column: atColumn,
				endLine: atEndLine,
				endColumn: atEndColumn,
				sourceHash: sourceHash
			});
		}
		for (entry in ffuns.functions) {
			var f = entry.f;
			for (pos in 0...(f.debug.length >> 1)) {
				var frame = inlineFrameAt(entry.ifun, pos);
				while (true) {
					var symbol = resolveFrame(entry.ifun, pos, frame);
					addLocation(entry.ifun, symbol.file, symbol.line, symbol.column, symbol.endLine, symbol.endColumn,
						symbol.sourceHash, symbol.flags);
					if (frame == 0) break;
					frame = inlineParent(entry.ifun, frame);
				}
			}
		}
		locations.sort(function(a, b) {
			if (a.line != b.line) return a.line - b.line;
			if (a.column != b.column) return a.column - b.column;
			if (a.endLine != b.endLine) return a.endLine - b.endLine;
			return a.endColumn - b.endColumn;
		});
		return locations;
	}

	function sourceSpanRank(ifun:Int, opcode:Int, frame:Int, line:Int, column:Int):Int {
		if (!hasOpcodeSourceSpans(ifun)) return 0x70000000;
		var span = resolveFrame(ifun, opcode, frame);
		var generated = (span.flags & 1) == 0 ? 0 : 0x10000000;
		if (line < span.line || line > span.endLine) return generated + 0x08000000;
		if (line == span.line && column < span.column) return generated + span.column - column;
		if (line == span.endLine && column > span.endColumn) return generated + 0x01000000 + column - span.endColumn;
		return generated;
	}

	/** Whether an opcode has a source; a position before the first one, in the function's prolog, does. **/
	public function isValid(fidx:Int, fpos:Int):Bool {
		if (fpos < 0) return true;
		var f = code.functions[fidx];
		var fid = f.debug[fpos << 1];
		return code.debugFiles[fid] != "?";
	}

	public function resolveSymbol(fidx:Int, fpos:Int) {
		var f = code.functions[fidx];
		var at = fpos < 0 ? 0 : fpos;
		var fid = f.debug[at << 1];
		var fline = f.debug[(at << 1) + 1];
		var span = spanAt(fidx, fpos);
		return span == null ? {
			file: code.debugFiles[fid],
			line: fline,
			column: 1,
			endLine: fline,
			endColumn: 1,
			sourceHash: 0,
			start: -1,
			end: -1,
			flags: 0
		}
			: {
				file: span.sourcePath,
				line: span.line,
				column: span.column,
				endLine: span.endLine,
				endColumn: span.endColumn,
				sourceHash: span.sourceHash,
				start: span.start,
				end: span.end,
				flags: span.flags
			};
	}

	public function getFunctionRegs(fidx:Int) {
		var regs = functionRegsCache.get(fidx);
		if (regs != null)
			return regs;
		var f = code.functions[fidx];
		var nargs = switch (f.t) {
			case HFun(f): f.args.length;
			default: throw new Exception("assert");
		};
		regs = [];

		var argsSize = 0;
		var size = 0;
		var floatRegs = 0, intRegs = 0;
		for (i in 0...nargs) {
			var t = f.regs[i];
			if (align.is64 && !isWindows) {
				var isFloat = t.match(HF32 | HF64);
				if ((isFloat ? ++floatRegs : ++intRegs) <= 6) {
					// stored in locals
					size += align.typeSize(t);
					size += align.padSize(size, t);
					regs.push({t: t, offset: -size});
					continue;
				}
			}
			regs.push({t: t, offset: argsSize + align.ptr * 2});
			argsSize += align.stackSize(t);
		}
		for (i in nargs...f.regs.length) {
			var t = f.regs[i];
			size += align.typeSize(t);
			size += align.padSize(size, t);
			regs.push({t: t, offset: -size});
		}
		functionRegsCache.set(fidx, regs);
		return regs;
	}

	public function reverseHash(h:Int):Null<String> {
		var reversedHashes = this.reversedHashes;
		if (reversedHashes == null) {
			this.reversedHashes = reversedHashes = new Map();
			for (s in code.strings)
				reversedHashes.set(s.hash(), s);
		}
		return reversedHashes.get(h);
	}

	public function getGraph(fidx:Int):CodeGraph {
		var g = graphCache.get(fidx);
		if (g != null)
			return g;
		g = new CodeGraph(code, code.functions[fidx]);
		graphCache.set(fidx, g);
		return g;
	}

}
