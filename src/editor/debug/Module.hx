package editor.debug;

import compiler.core.Paths;
using editor.debug.bytecode.Tools;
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

private typedef OpcodeSourceSpan = {
	var sourcePath:String;
	var start:Int;
	var end:Int;
	var line:Int;
	var column:Int;
	var endLine:Int;
	var endColumn:Int;
	var sourceHash:Int;
	var flags:Int;
}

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
	final opcodeSourceSpans:Map<Int, Map<Int, OpcodeSourceSpan>> = [];
	final sourceSnapshots:Map<Int, haxe.io.Bytes> = [];
	/** By the index the bytecode gives a function: its place in `code.functions`, natives after them. **/
	public final functionsIndexes:Map<Int, Int> = [];
	final isWindows = Sys.systemName() == "Windows";
	var closureContextId:Int = 0;

	/** Reads a program's `bytecode`; `init` completes it once the program said how it lays out memory. **/
	public function new(bytecode:haxe.io.Bytes) {
		var data = HlStaticLink.isSectioned(bytecode) ? HlStaticLink.link(bytecode) : bytecode;
		var version = data.length > 3 ? data.get(3) : 0;
		var input = new haxe.io.BytesInput(data);
		input.bigEndian = false;
		code = new editor.debug.bytecode.Reader(input).read();
		if (!code.hasDebug)
			throw new haxe.Exception("Debug info not available in the bytecode");
		indexFunctions();
		if (version >= 7) readDebugSections(data, input.position);
	}

	public function getMethodContext(fidx:Int):Null<{obj:ObjPrototype, field:String}> {
		return fidx < 0 || fidx >= code.functions.length ? null : methods.get(code.functions[fidx].findex);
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

	public function replaceOpcodeSourceSpans(ifun:Int, spans:Array<{
		file:String,
		line:Int,
		column:Int,
		endLine:Int,
		endColumn:Int,
		sourceHash:Int,
		start:Int,
		end:Int,
		flags:Int
	}>):Void {
		var mappings:Map<Int, OpcodeSourceSpan> = [];
		for (opcode in 0...spans.length) {
			var span = spans[opcode];
			mappings.set(opcode, {
				sourcePath: span.file,
				line: span.line,
				column: span.column,
				endLine: span.endLine,
				endColumn: span.endColumn,
				sourceHash: span.sourceHash,
				start: span.start,
				end: span.end,
				flags: span.flags
			});
		}
		opcodeSourceSpans.set(ifun, mappings);
	}

	public function addSourceSnapshot(sourceHash:Int, content:haxe.io.Bytes):Bool {
		if (sourceHash == 0 || hashSource(content) != sourceHash) return false;
		var existing = sourceSnapshots.get(sourceHash);
		if (existing != null && existing.compare(content) != 0) return false;
		sourceSnapshots.set(sourceHash, content);
		return true;
	}

	public function getSourceSnapshot(sourceHash:Int):Null<haxe.io.Bytes>
		return sourceSnapshots.get(sourceHash);

	public function getLoadedSourceSnapshots() {
		var result = [], seen = new Map<String, Bool>();
		for (mappings in opcodeSourceSpans)
			for (span in mappings) {
				var content = sourceSnapshots.get(span.sourceHash), key = span.sourcePath + ":" + span.sourceHash;
				if (content == null || seen.exists(key)) continue;
				seen.set(key, true);
				result.push({path: span.sourcePath, sourceHash: span.sourceHash, content: content});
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
		for (i in 0...code.debugFiles.length) {
			var f = code.debugFiles[i];
			fileIndexes.set(f, i);
			var low = f.split("\\").join("/").toLowerCase();
			fileIndexes.set(low, i);
			var fileOnly = Paths.withoutDirectory(low);
			if (!fileIndexes.exists(fileOnly)) {
				fileIndexes.set(fileOnly, i);
				if (StringTools.endsWith(fileOnly, ".hx"))
					fileIndexes.set(fileOnly.removeSuffix(".hx"), i);
			}
		}

		for (ifun in 0...code.functions.length) {
			var f = code.functions[ifun];
			var files = new Map();
			functionsIndexes.set(f.findex, ifun);
			for (i in 0...f.debug.length >> 1) {
				var ifile = f.debug[i << 1];
				var dline = f.debug[(i << 1) + 1];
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
		}
		for (i in 0...code.natives.length)
			functionsIndexes.set(code.natives[i].findex, code.functions.length + i);
	}

	function readDebugSections(data:haxe.io.Bytes, position:Int) {
		var input = new haxe.io.BytesInput(data);
		input.position = position;
		input.bigEndian = false;
		var count = readUnsignedIndex(input);
		var sections = [], seen = new Map<String, Bool>();
		for (_ in 0...count) {
			var kind = readUnsignedIndex(input);
			var version = readUnsignedIndex(input);
			var flags = readUnsignedIndex(input);
			var length = readUnsignedIndex(input);
			var key = kind + ":" + version;
			if (kind <= 0 || version <= 0 || length > data.length - input.position || seen.exists(key))
				throw new haxe.Exception("Invalid HLB debug section");
			seen.set(key, true);
			var payload = input.read(length);
			if (flags & 1 != 0) {
				var compressed = new haxe.io.BytesInput(payload);
				var size = readUnsignedIndex(compressed);
				payload = std.compression.Lz4Block.decompress(payload, compressed.position,
					payload.length - compressed.position,
					size);
			}
			sections.push({kind: kind, version: version, payload: payload});
		}
		if (input.position != data.length) throw new haxe.Exception("Trailing data after HLB debug sections");
		for (section in sections)
			if (section.kind == 1 && section.version == 1) readFunctionIdentities(section.payload);
		for (section in sections) if (section.kind == 2 && section.version == 2) readOpcodeSourceSpans(section.payload);
		for (section in sections) if (section.kind == 3 && section.version == 1) readSourceSnapshots(section.payload);
	}

	function readSourceSnapshots(bytes:haxe.io.Bytes) {
		var input = new haxe.io.BytesInput(bytes), seen = new Map<Int, Bool>();
		for (_ in 0...readUnsignedIndex(input)) {
			var sourceHash = input.readInt32(), content = input.read(readUnsignedIndex(input));
			if (seen.exists(sourceHash) || !addSourceSnapshot(sourceHash, content))
				throw new haxe.Exception("Invalid HLB source snapshot");
			seen.set(sourceHash, true);
		}
		if (input.position != input.length) throw new haxe.Exception("Trailing data in HLB source snapshots");
	}

	/** FNV-1a of a source's bytes, as the compiler records it. */
	public static function hashSource(bytes:haxe.io.Bytes):Int {
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...bytes.length) hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	function readFunctionIdentities(bytes:haxe.io.Bytes) {
		var input = new haxe.io.BytesInput(bytes);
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
				throw new haxe.Exception("Invalid HLB function identity");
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
		if (input.position != input.length) throw new haxe.Exception("Trailing data in HLB function identities");
	}

	function readOpcodeSourceSpans(bytes:haxe.io.Bytes) {
		var input = new haxe.io.BytesInput(bytes), files = [];
		for (_ in 0...readUnsignedIndex(input)) files.push(readSizedString(input));
		var seenFunctions = new Map<Int, Bool>();
		for (_ in 0...readUnsignedIndex(input)) {
			var stableId = readUnsignedIndex(input), ifun = functionOfStableId.get(stableId);
			if (ifun == null || seenFunctions.exists(stableId))
				throw new haxe.Exception("Invalid HLB opcode source-span function");
			seenFunctions.set(stableId, true);
			var mappings:Map<Int, OpcodeSourceSpan> = [];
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
				var validRange = start == -1 && end == -1 || start >= 0 && end >= start;
				if (opcode >= code.functions[ifun].ops.length || file >= files.length || mappings.exists(opcode)
					|| line < 1 || column < 1 || endLine < line || endColumn < 1
					|| endLine == line && endColumn < column
					|| !validRange) throw new haxe.Exception("Invalid HLB opcode source span");
				mappings.set(opcode, {
					sourcePath: files[file],
					start: start,
					end: end,
					line: line,
					column: column,
					endLine: endLine,
					endColumn: endColumn,
					sourceHash: sourceHash,
					flags: flags
				});
			}
			opcodeSourceSpans.set(ifun, mappings);
		}
		if (input.position != input.length) throw new haxe.Exception("Trailing data in HLB opcode source spans");
	}

	static function readSizedString(input:haxe.io.BytesInput) {
		var length = readUnsignedIndex(input);
		return input.readString(length);
	}

	static function readUnsignedIndex(input:haxe.io.BytesInput) {
		var value = readIndex(input);
		if (value < 0) throw new haxe.Exception("Negative HLB unsigned index");
		return value;
	}

	static function readIndex(input:haxe.io.BytesInput) {
		var b = input.readByte();
		if (b & 0x80 == 0) return b & 0x7F;
		if (b & 0x40 == 0) {
			var value = input.readByte() | ((b & 31) << 8);
			return b & 0x20 == 0 ? value : -value;
		}
		var value = ((b & 31) << 24) | (input.readByte() << 16) | (input.readByte() << 8) | input.readByte();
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
				default: throw new haxe.Exception("assert");
			}
		}
		if (fid < 0 || fid >= fcount)
			throw new haxe.Exception("assert");
		for (i in 0...pl.length) {
			var o = pl[pl.length - i - 1];
			if (fid < o.fields.length)
				return o.fields[fid].name;
			fid -= o.fields.length;
		}
		throw new haxe.Exception("assert");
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
						if (n0.startsWith("_") && StringTools.endsWith(n1, "_Impl_")) {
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
			default: throw new haxe.Exception("assert");
		};
		var size = parent == null ? (isStruct ? 0 : align.ptr) : parent.size - parent.padSize;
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
						default: throw new haxe.Exception("assert");
					}
				default:
					size += align.padStruct(size, pad);
			}
			fields.set(f.name, {name: f.name, t: f.t, offset: size});
			size += switch (f.t) {
				case HPacked({v: HStruct(o)}): getObjectProto(o, true).size;
				case HPacked(_): throw new haxe.Exception("assert");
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
			var idx = functionsIndexes.get(m.findex) ?? throw new haxe.Exception("assert");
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
		p = [];
		for (c in e.constructs) {
			var size = align.ptr;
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

		var breaks = [];
		var funs = ffuns.functions;
		var matched = [];

		while (breaks.length == 0 && funs.length > 0) {
			for (f in funs) {
				if (f.lmin > line || f.lmax < line) continue;
				matched.push(f);
				var ifun = f.ifun;
				var f = f.f;
				var i = 0;
				var len = f.debug.length >> 1;
				var first = -1;
				/**
					Because of inlining or switch compilation we might have several instances
					of the same code duplicated within the same method, let's match continous
					groups
				 **/
				while (i < len) {
					var dfile = f.debug[i << 1];
					if (dfile != ffuns.fidx) {
						i++;
						continue;
					}
					var dline = f.debug[(i << 1) + 1];
					if (dline != line) {
						i++;
						continue;
					}
					var groupStart = i;
					var op = f.ops[i].getIndex();
					if (first == -1 || first == op) {
						first = op;
						breaks.push({ifun: ifun, pos: i});
					}
					// skip
					i++;
					while (i < len) {
						var dfile = f.debug[i << 1];
						var dline = f.debug[(i << 1) + 1];
						if (dfile == ffuns.fidx) {
							if (dline != line || !sameBreakpointSpan(ifun, groupStart, i)) break;
						}
						i++;
					}
				}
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
				var rank = sourceSpanRank(point.ifun, point.pos, line, column);
				if (rank < best) best = rank;
			}
			breaks = [for (point in breaks) if (sourceSpanRank(point.ifun, point.pos, line, column) == best) point];
		}
		return {breaks: breaks, line: line};
	}

	function sameBreakpointSpan(ifun:Int, first:Int, other:Int):Bool {
		var mappings = opcodeSourceSpans.get(ifun);
		if (mappings == null) return true;
		var a = mappings.get(first), b = mappings.get(other);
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
		var seen = new Map<String, Bool>();
		for (entry in ffuns.functions) {
			var f = entry.f;
			for (pos in 0...(f.debug.length >> 1)) {
				if (f.debug[pos << 1] != ffuns.fidx) continue;
				var symbol = resolveSymbol(entry.ifun, pos);
				if ((symbol.flags & 1) != 0 || symbol.line < line || symbol.line > lastLine) continue;
				if (symbol.line == line && symbol.column < firstColumn) continue;
				if (symbol.line == lastLine && symbol.column > lastColumn) continue;
				var key = symbol.line + ":" + symbol.column + ":" + symbol.endLine + ":" + symbol.endColumn;
				if (seen.exists(key)) continue;
				seen.set(key, true);
				locations.push({
					ifun: entry.ifun,
					line: symbol.line,
					column: symbol.column,
					endLine: symbol.endLine,
					endColumn: symbol.endColumn,
					sourceHash: symbol.sourceHash
				});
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

	function sourceSpanRank(ifun:Int, opcode:Int, line:Int, column:Int):Int {
		var mappings = opcodeSourceSpans.get(ifun), span = mappings == null ? null : mappings.get(opcode);
		if (span == null) return 0x70000000;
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
		var spans = opcodeSourceSpans.get(fidx), span = spans == null ? null : spans.get(fpos);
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
			default: throw new haxe.Exception("assert");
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
