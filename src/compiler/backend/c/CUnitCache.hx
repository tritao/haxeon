package compiler.backend.c;

import compiler.backend.c.CEmitMemo.CBodyDigest;
import compiler.backend.c.CEmitState.CNameIndexes;
import compiler.backend.c.CInlineSites.CInlineCall;
import compiler.backend.c.CInlineSites.CInlineSite;
import compiler.backend.c.CTypes.HlcUsage;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.WideDigest;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.codec.IrBodyCodec;
import compiler.query.StoredBackendUnits;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;

/** Decoded payload of one cached HLC lowered function unit. Its C text stays where it is stored: `textLength` bytes of `bytes`. */
typedef HlcCachedUnit = {
	final bytes:Bytes;
	final textStart:Int;
	final textLength:Int;
	final readsValueArrays:Bool;
	final structs:Array<String>;
	final types:Array<String>;
	final globals:Array<String>;
	final natives:Array<String>;
	final allocations:Array<String>;
	final functions:Array<String>;
	final sourcePaths:Array<String>;
	final inlineSites:Null<Array<CInlineSite>>;
}

/**
 * Fingerprints, serializes, and replays per-function lowered C units against `StoredBackendUnits`. Every cached entry is
 * verified by a 128-bit process-independent `BackendUnitFingerprint` and records its `HlcUsage` by settled C symbol names so
 * cached functions replay cleanly across compiler restarts regardless of table numbering.
 */
class CUnitCache {
	public static inline final FORMAT = "hlc-unit-v9";

	final module:CModule;
	var envFirst = 0;
	var envSecond = 0;
	var envThird = 0;
	var envFourth = 0;

	/** Where each of the module's names is; the last build's when they are the same names. */
	public final indexes:CNameIndexes;

	/** The program declarations, encoded once by the caller. */
	final declarations:Bytes;

	public function new(module:CModule, declarations:Bytes, ?previous:CNameIndexes) {
		this.module = module;
		this.declarations = declarations;
		indexes = previous ?? indexNames(module);

		var digest = new WideDigest();
		digest.reset();
		digestEnvironment(digest);
		digest.finish();
		envFirst = digest.first;
		envSecond = digest.second;
		envThird = digest.third;
		envFourth = digest.fourth;
	}

	static function indexNames(module:CModule):CNameIndexes {
		var structs:Map<String, Int> = [],
			types:Map<String, Int> = [],
			globals:Map<String, Int> = [],
			natives:Map<String, Int> = [],
			allocations:Map<String, Int> = [];
		var structNames = module.types.structNames;
		if (structNames != null)
			for (index in 0...structNames.length)
				structs.set(structNames[index], index);
		for (index in 0...module.typeNames.length)
			types.set(module.typeNames[index], index);
		for (index in 0...module.globalNames.length)
			globals.set(module.globalNames[index], index);
		for (index in 0...module.allocationNames.length)
			allocations.set(module.allocationNames[index], index);
		for (slot in 0...module.nativeNames.length) {
			var name = module.nativeNames[slot];
			if (name != null)
				natives.set(name, slot);
		}
		return {
			structs: structs,
			types: types,
			globals: globals,
			natives: natives,
			allocations: allocations
		};
	}

	/** What the unit fingerprints take from the module as a whole. */
	public function environment():BackendUnitFingerprint
		return {
			first: envFirst,
			second: envSecond,
			third: envThird,
			fourth: envFourth
		};

	/**
	 * The digest of `fn`'s encoded body (`body`): `previous`, the last build's, when it was made of this function and body,
	 * which nothing changes once frozen.
	 */
	public static function bodyDigest(fn:IrFunction, body:IrBody, previous:Null<CBodyDigest>,
			d:WideDigest):CBodyDigest {
		if (previous != null && previous.fn == fn && previous.body == body && body.frozen)
			return previous;
		d.reset();
		d.bytes(IrBodyCodec.encode(fn));
		d.finish();
		return {
			fn: fn,
			body: body,
			first: d.first,
			second: d.second,
			third: d.third,
			fourth: d.fourth
		};
	}

	/**
	 * The 128-bit process-independent fingerprint of lowering `fn` (`body`, whose digest is `encoded`) in `slot`, computed in
	 * caller-owned `d`; it only reads the module, so several threads may fingerprint at once, each with its own digest.
	 */
	public function fingerprint(fn:IrFunction, body:IrBody, encoded:CBodyDigest, slot:Int,
			d:WideDigest):BackendUnitFingerprint {
		d.reset();
		d.digest(envFirst, envSecond, envThird, envFourth);
		d.string(fn.name);
		d.string(module.cNames[slot]);
		digestSignature(module.slotTypes[slot], d);
		var interfaceKey = module.view.typedInterfaceKeyById(fn.symbol.symbolId());
		d.string(interfaceKey == null ? "" : interfaceKey);
		d.digest(encoded.first, encoded.second, encoded.third, encoded.fourth);
		var sources = module.code.sources, seenAnchors:Map<Int, Bool> = [];
		var reachable = [for (_ in 0...body.blockCount()) false];
		var pending = [0];
		while (true) {
			var block = pending.pop() ?? break;
			if (reachable[block])
				continue;
			reachable[block] = true;
			var terminator = body.terminatorRow(block), scan = body.firstRow(block);
			while (scan >= 0 && scan != terminator) {
				if (body.opcode(scan) == IrOpcode.BeginTry)
					pending.push(body.blockIndex(body.auxInt(scan, 0)));
				scan = body.nextRow(scan);
			}
			if (terminator >= 0)
				for (index in 0...body.successorCount(terminator))
					pending.push(body.blockIndex(body.successor(terminator, index)));
		}
		for (block in 0...body.blockCount()) {
			if (!reachable[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				var pos = body.position(row);
				// An inlined row's calls too: the inline table counts them from their anchors as `#line` does.
				while (true) {
					if (pos.located()) {
						var anchor = pos.anchor();
						if (!seenAnchors.exists(anchor)) {
							seenAnchors.set(anchor, true);
							d.string(sources.path(anchor));
							// The `#line`s count from the line the anchor starts on, which the body does not hold.
							d.int(sources.line(anchor));
						}
					}
					if (!pos.isInlined())
						break;
					pos = pos.inlinedAt();
				}
				switch body.opcode(row) {
					case IrOpcode.ConstString:
						digestGlobal(module.stringConstant(body.string(row)), d);
					case IrOpcode.MakeEnum:
						if (HlLoweringDecisions.isEnumConstant(body, row))
							digestGlobal(module.enumConstant(body.symbol(row).name,
								body.auxInt(row, 1)), d);
					case IrOpcode.GlobalGet, IrOpcode.GlobalSet:
						var name = body.symbol(row).name;
						digestGlobal(module.symbols.requireGlobalIndex(name), d);
						// A read the C names by its value rather than by its global.
						d.string(CBootConstants.key(module.bootConstant(name)));
					case IrOpcode.TypeDescriptor:
						digestGlobal(module.symbols
							.requireGlobalIndex(compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row)
							.name)), d);
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						digestGlobal(module.stringConstant(compiler.ir.passes.objects.IrStructureAccess
							.fieldName(body,
							row)), d);
						var helperId = compiler.core.Symbol.SymbolTable
							.known(compiler.ir.passes.objects.IrStructureAccess.helper(body,
							row));
						if (!helperId.isNone()) {
							var helperSlot = module.slots.get(helperId);
							if (helperSlot != null)
								digestSlotRef(helperSlot, d);
						}
					case IrOpcode.CallClosure:
						switch body.valueType(body.operand(row, 0)) {
							case Dyn:
								digestGlobal(module.stringConstant(HlLoweringDecisions.CALL_ERROR), d);
							default:
						}
					case IrOpcode.MethodCall:
						var direct = module.valueMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						if (direct != null) {
							var directId = compiler.core.Symbol.SymbolTable.known(direct);
							if (!directId.isNone()) {
								var directSlot = module.slots.get(directId);
								if (directSlot != null)
									digestSlotRef(directSlot, d);
							}
						}
					case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var symId = body.symbol(row).symbolId();
						var targetSlot = module.slots.get(symId);
						if (targetSlot != null)
							digestSlotRef(targetSlot, d);
						if (body.opcode(row) == IrOpcode.Call)
							d.int(module.returnsFreshArray(symId) ? 1 : 0);
					default:
				}
				row = body.nextRow(row);
			}
		}
		d.finish();
		return StoredBackendUnits.fingerprintOf(d);
	}

	/**
	 * Encodes a lowered function's C text, `readsValueArrays` flag, settled-name `HlcUsage`, `#line` source paths and inline
	 * sites.
	 */
	public function encode(cText:CText, readsValueArrays:Bool, usage:HlcUsage, sourcePaths:SymbolMap<Bool>,
			inlineSites:Null<Array<CInlineSite>>):Bytes {
		var out = new BytesWriter();
		out.writeInt32(cText.length);
		out.writeBytes(cText.storage(), 0, cText.length);
		out.writeUInt8(readsValueArrays ? 1 : 0);
		var structNames = module.types.structNames;
		writeNames(out, usage.structs, index -> structNames == null ? "" : structNames[index]);
		writeNames(out, usage.types, index -> module.typeNames[index]);
		writeNames(out, usage.globals, index -> module.globalNames[index]);
		writeNames(out, usage.natives, slot -> module.nativeNames[slot] ?? "");
		writeNames(out, usage.allocations, index -> module.allocationNames[index]);
		writeNames(out, usage.functions, slot -> module.cNames[slot]);
		var paths = [for (pathId in sourcePaths.keys()) pathId.name()];
		std.Comparison.sort(paths);
		out.writeInt32(paths.length);
		for (path in paths)
			writeString(out, path);
		writeSites(out, inlineSites);
		return out.toBytes();
	}

	static function writeSites(out:BytesWriter, sites:Null<Array<CInlineSite>>):Void {
		if (sites == null) {
			out.writeInt32(0);
			return;
		}
		out.writeInt32(sites.length);
		for (site in sites) {
			writeString(out, site.file);
			out.writeInt32(site.line);
			out.writeInt32(site.column);
			out.writeInt32(site.calls.length);
			for (call in site.calls) {
				writeString(out, call.name);
				writeString(out, call.file);
				out.writeInt32(call.line);
			}
		}
	}

	static function readSites(input:BytesReader):Null<Array<CInlineSite>> {
		var count = input.readInt32();
		if (count == 0)
			return null;
		return [for (_ in 0...count) {
			var file = readString(input), line = input.readInt32(), column = input.readInt32();
			var calls:Array<CInlineCall> = [for (_ in 0...input.readInt32()) {
				var name = readString(input), callFile = readString(input);
				{name: name, file: callFile, line: input.readInt32()};
			}];
			{
				file: file,
				line: line,
				column: column,
				calls: calls
			};
		}];
	}

	/** Whether two functions' inline sites are the same. */
	public static function sameSites(left:Null<Array<CInlineSite>>, right:Null<Array<CInlineSite>>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null || left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a == b)
				continue;
			if (a.line != b.line || a.column != b.column || a.file != b.file
				|| a.calls.length != b.calls.length)
				return false;
			for (callIndex in 0...a.calls.length) {
				var ca = a.calls[callIndex], cb = b.calls[callIndex];
				if (ca.line != cb.line || ca.name != cb.name || ca.file != cb.file)
					return false;
			}
		}
		return true;
	}

	/** Decodes a cached function unit's bytes. */
	public static function decode(bytes:Bytes):HlcCachedUnit {
		var input = new BytesReader(bytes);
		var textLength = input.readInt32(), textStart = input.position;
		input.position = textStart + textLength;
		var readsValueArrays = input.readUInt8() != 0;
		var structs = readNames(input);
		var types = readNames(input);
		var globals = readNames(input);
		var natives = readNames(input);
		var allocations = readNames(input);
		var functions = readNames(input);
		var sourcePaths = readNames(input);
		var inlineSites = readSites(input);
		return {
			bytes: bytes,
			textStart: textStart,
			textLength: textLength,
			readsValueArrays: readsValueArrays,
			structs: structs,
			types: types,
			globals: globals,
			natives: natives,
			allocations: allocations,
			functions: functions,
			sourcePaths: sourcePaths,
			inlineSites: inlineSites
		};
	}

	/** Whether the C text of `unit` is `text`. */
	public static function hasText(unit:HlcCachedUnit, text:CText):Bool
		return text.length == unit.textLength && text.toString() == unit.bytes.getString(unit.textStart,
			unit.textLength);

	/** Replays `unit`'s named usages into `target`, returning false if any name does not exist in this module. */
	public function replayUsage(unit:HlcCachedUnit, target:HlcUsage):Bool {
		var structs:Array<Int> = [];
		for (name in unit.structs) {
			var idx = indexes.structs.get(name);
			if (idx == null)
				return false;
			structs.push(idx);
		}
		var types:Array<Int> = [];
		for (name in unit.types) {
			var idx = indexes.types.get(name);
			if (idx == null)
				return false;
			types.push(idx);
		}
		var globals:Array<Int> = [];
		for (name in unit.globals) {
			var idx = indexes.globals.get(name);
			if (idx == null)
				return false;
			globals.push(idx);
		}
		var natives:Array<Int> = [];
		for (name in unit.natives) {
			var slot = indexes.natives.get(name);
			if (slot == null)
				return false;
			natives.push(slot);
		}
		var allocations:Array<Int> = [];
		for (name in unit.allocations) {
			var idx = indexes.allocations.get(name);
			if (idx == null)
				return false;
			allocations.push(idx);
		}
		var functions:Array<Int> = [];
		for (name in unit.functions) {
			var id = SymbolTable.known(name);
			var slot = id.isNone() ? null : module.cNameSlots.get(id);
			if (slot == null)
				return false;
			functions.push(slot);
		}
		for (idx in structs)
			target.structs.set(idx, true);
		for (idx in types)
			target.types.set(idx, true);
		for (idx in globals)
			target.globals.set(idx, true);
		for (slot in natives)
			target.natives.set(slot, true);
		for (idx in allocations)
			target.allocations.set(idx, true);
		for (slot in functions)
			target.functions.set(slot, true);
		return true;
	}

	/** Copies all entries from `source` into `target`. */
	public static function mergeUsage(source:HlcUsage, target:HlcUsage):Void {
		for (idx in source.structs.keys())
			target.structs.set(idx, true);
		for (idx in source.types.keys())
			target.types.set(idx, true);
		for (idx in source.globals.keys())
			target.globals.set(idx, true);
		for (slot in source.natives.keys())
			target.natives.set(slot, true);
		for (idx in source.allocations.keys())
			target.allocations.set(idx, true);
		for (slot in source.functions.keys())
			target.functions.set(slot, true);
	}

	/** Whether a stored unit's fingerprint is `fingerprint`. */
	public static function sameFingerprint(stored:BackendUnitFingerprint, fingerprint:BackendUnitFingerprint):Bool
		return stored.first == fingerprint.first && stored.second == fingerprint.second
			&& stored.third == fingerprint.third
			&& stored.fourth == fingerprint.fourth;

	/** Checks whether two `HlcUsage` sets contain the exact same indices. */
	public static function sameUsage(left:HlcUsage, right:HlcUsage):Bool
		return sameIntSet(left.structs, right.structs)
			&& sameIntSet(left.types, right.types)
			&& sameIntSet(left.globals, right.globals)
			&& sameIntSet(left.natives, right.natives)
			&& sameIntSet(left.allocations, right.allocations)
			&& sameIntSet(left.functions, right.functions);

	/** Checks whether a captured path map matches a sorted cached path list. */
	public static function samePaths(captured:SymbolMap<Bool>, expected:Array<String>):Bool {
		var count = 0;
		for (_ in captured.keys())
			count++;
		if (count != expected.length)
			return false;
		for (path in expected) {
			var id = SymbolTable.known(path);
			if (id.isNone() || !captured.exists(id))
				return false;
		}
		return true;
	}

	static function sameIntSet(left:Map<Int, Bool>, right:Map<Int, Bool>):Bool {
		var leftCount = 0, rightCount = 0;
		for (key in left.keys()) {
			leftCount++;
			if (!right.exists(key))
				return false;
		}
		for (_ in right.keys())
			rightCount++;
		return leftCount == rightCount;
	}

	function digestEnvironment(d:WideDigest):Void {
		d.string(FORMAT);
		d.bool(module.inlineAllocation);
		d.bool(module.debugLocals);
		var pureNames = [for (id in module.pureCalls.keys()) compiler.ir.IrSymbol.at(id).name];
		std.Comparison.sort(pureNames);
		d.int(pureNames.length);
		for (name in pureNames)
			d.string(name);
		var program = module.program;
		d.bytes(declarations);
		var objectNames = [for (object in program.objects) object.name];
		std.Comparison.sort(objectNames);
		d.int(objectNames.length);
		for (name in objectNames) {
			d.string(name);
			var id = compiler.core.Symbol.SymbolTable.known(name);
			var nonNull = id.isNone() ? null : module.nonNullFieldsOfId(id);
			var fieldNames = nonNull == null ? [] : [for (field in nonNull.keys()) field.name()];
			std.Comparison.sort(fieldNames);
			d.int(fieldNames.length);
			for (field in fieldNames)
				d.string(field);
		}
		// The arguments and returns known non-null, by function: in program order.
		for (fn in program.functions) {
			var proven = module.nonNullArgumentsOfId(fn.symbol.symbolId());
			if (proven.length > 0) {
				d.string(fn.name);
				d.int(proven.length);
				for (index in proven)
					d.int(index);
			}
		}
		d.int(-1);
		for (fn in program.functions)
			if (module.returnsNonNullId(fn.symbol.symbolId()))
				d.string(fn.name);
		d.int(-1);
		for (field in program.staticFields)
			if (module.isNonNullGlobal(field.name))
				d.string(field.name);
		d.int(-1);
		var code = module.code, structNames = module.types.structNames;
		d.int(code.types.length);
		for (index in 0...code.types.length) {
			d.string(structNames == null ? "" : structNames[index]);
			d.string(module.typeNames[index]);
			d.string(module.allocationNames[index]);
			digestTypeDef(code.types[index], d);
		}
		var allocs = [for (index in module.allocationTypes.keys()) module.allocationNames[index]];
		std.Comparison.sort(allocs);
		d.int(allocs.length);
		for (name in allocs)
			d.string(name);
		// Natives and runtime/generated helpers may be called implicitly during lowering.
		var implicitSlots:Array<{name:String, slot:Int}> = [];
		for (slot in 0...module.slotTypes.length) {
			if (module.slotTypes[slot] < 0)
				continue;
			var name = module.slotNames[slot];
			if (module.native[slot]
				|| (name != null && (name.startsWith("__") || name.startsWith("$"))))
				implicitSlots.push({name: name ?? 'slot$slot', slot: slot});
		}
		implicitSlots.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		d.int(implicitSlots.length);
		for (entry in implicitSlots) {
			d.string(entry.name);
			digestSlotRef(entry.slot, d);
		}
	}

	function digestTypeDef(type:HlTypeDef, d:WideDigest):Void {
		var strings = module.code.strings;
		switch type {
			case Simple(kind):
				d.int(1);
				d.int(kind);
			case Flavored(kind, flavor):
				d.int(2);
				d.int(kind);
				d.int(flavor);
			case EnumTag(boxedType, cacheGlobals):
				d.int(3);
				d.int(boxedType);
				d.int(cacheGlobals.length);
				for (global in cacheGlobals)
					digestGlobal(global, d);
			case Parameterized(kind, parameter):
				d.int(4);
				d.int(kind);
				d.int(parameter);
			case Abstract(name):
				d.int(5);
				d.string(strings[name]);
			case Function(arguments, result):
				d.int(6);
				d.int(arguments.length);
				for (arg in arguments)
					d.int(arg);
				d.int(result);
			case Method(arguments, result):
				d.int(7);
				d.int(arguments.length);
				for (arg in arguments)
					d.int(arg);
				d.int(result);
			case Object(name, base, global, fields, methods, bindings, _, _):
				d.int(8);
				d.string(strings[name]);
				d.int(base);
				d.string(global >= 0 && global < module.globalNames.length ? module.globalNames[global] : "");
				d.int(fields.length);
				for (field in fields) {
					d.string(strings[field.name]);
					d.int(field.type);
				}
				d.int(methods.length);
				for (method in methods) {
					d.string(strings[method.name]);
					d.int(method.prototype);
					digestSlotRef(method.functionIndex, d);
				}
				d.int(bindings.length);
				var bi = 0;
				while (bi + 1 < bindings.length) {
					d.int(bindings[bi]);
					digestSlotRef(bindings[bi + 1], d);
					bi += 2;
				}
			case Structure(name, global, fields, _, _, _):
				d.int(9);
				d.string(strings[name]);
				d.string(global >= 0 && global < module.globalNames.length ? module.globalNames[global] : "");
				d.int(fields.length);
				for (field in fields) {
					d.string(strings[field.name]);
					d.int(field.type);
				}
			case Virtual(name, fields):
				d.int(10);
				d.string(strings[name]);
				d.int(fields.length);
				for (field in fields) {
					d.string(strings[field.name]);
					d.int(field.type);
				}
			case Enum(name, global, constructs):
				d.int(11);
				d.string(strings[name]);
				d.string(global >= 0 && global < module.globalNames.length ? module.globalNames[global] : "");
				d.int(constructs.length);
				for (construct in constructs) {
					d.string(strings[construct.name]);
					d.int(construct.params.length);
					for (param in construct.params)
						d.int(param);
				}
		}
	}

	function digestSignature(typeIndex:Int, d:WideDigest):Void {
		var sig = module.types.signature(typeIndex);
		d.int(sig.result);
		d.int(sig.arguments.length);
		for (arg in sig.arguments)
			d.int(arg);
	}

	function digestSlotRef(slot:Int, d:WideDigest):Void {
		if (slot < 0 || slot >= module.slotTypes.length || module.slotTypes[slot] < 0) {
			d.int(-1);
			return;
		}
		var isNative = module.native[slot];
		d.bool(isNative);
		d.string(isNative ? (module.nativeNames[slot] ?? "") : module.cNames[slot]);
		if (isNative)
			d.string(module.nativeSymbols[slot] ?? "");
		digestSignature(module.slotTypes[slot], d);
	}

	function digestGlobal(global:Int, d:WideDigest):Void {
		d.string(module.globalNames[global]);
		d.int(module.code.globals[global]);
	}

	static function writeString(out:BytesWriter, value:String):Void {
		var bytes = Bytes.ofString(value);
		out.writeInt32(bytes.length);
		out.writeBytes(bytes, 0, bytes.length);
	}

	static function readString(input:BytesReader):String {
		var length = input.readInt32();
		return input.readString(length);
	}

	static function writeNames(out:BytesWriter, set:Map<Int, Bool>, nameOf:(Int) -> String):Void {
		var names = [for (index in set.keys()) nameOf(index)];
		std.Comparison.sort(names);
		out.writeInt32(names.length);
		for (name in names)
			writeString(out, name);
	}

	static function readNames(input:BytesReader):Array<String> {
		var count = input.readInt32();
		return [for (_ in 0...count) readString(input)];
	}
}
