package compiler.backend.c;

import compiler.backend.c.CBootConstants.CBootResult;
import compiler.backend.c.CInlineSites.CInlineSite;
import compiler.backend.c.CTypes.HlcField;
import compiler.backend.c.CTypes.HlcUsage;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.IrFunction;
import compiler.query.StoredBackendUnits;
import std.bytes.Bytes;

/** One thing collecting a function interned (`CModule.collectTypeById` and the others), in the order it did. */
enum CCollectOp {
	CollectType(id:Int);
	CollectHeader(kind:HlRuntimeHeader);
	CollectText(value:String);
	CollectEnumConstant(name:String, constructor:Int);
	CollectAllocation(id:Int);
}

/** The source anchors a body's rows name, with where each was when it was asked about, and the file they group it in. */
typedef CFunctionSource = {
	final anchors:Array<Int>;
	final paths:Array<String>;
	final lines:Array<Int>;
	final file:String;
}

/**
 * What one function's last build made of its body. The thread that fingerprints the function fills `interfaceKey` and
 * `fingerprint`; nothing else changes it. Keyed by `fn` identity (plus `frozen`) rather than a decoded `IrBody`, so bodies
 * packed between builds stay undecoded and reuse cleanly.
 */
class CFunctionRecord {
	public final fn:IrFunction;
	public final frozen:Bool;
	public final source:CFunctionSource;

	/** What collecting the body interned, or null when it was not recorded. */
	public final ops:Null<Array<CCollectOp>>;

	public var interfaceKey = "";
	public var fingerprint:Null<BackendUnitFingerprint> = null;

	public function new(fn:IrFunction, frozen:Bool, source:CFunctionSource, ops:Null<Array<CCollectOp>>) {
		this.fn = fn;
		this.frozen = frozen;
		this.source = source;
		this.ops = ops;
	}
}

/** What one module's files were made of and are: they are taken again when each function's stored unit is the same one. */
typedef CGroupRecord = {
	final names:Array<String>;
	final units:Array<StoredBackendUnit>;
	final files:Array<{file:HlcFile, usage:HlcUsage}>;
	final sourcePaths:SymbolMap<Bool>;
	final inlineSites:Array<CFunctionSites>;
	final readsValueArrays:Bool;
}

/** The inline chains of the function in `slot` (`CInlineSites`). */
typedef CFunctionSites = {
	final slot:Int;
	final sites:Array<CInlineSite>;
}

/** The positions of the module's names, which replaying a stored unit's names looks up (`CUnitCache.replayUsage`). */
typedef CNameIndexes = {
	final structs:Map<String, Int>;
	final types:Map<String, Int>;
	final globals:Map<String, Int>;
	final natives:Map<String, Int>;
	final allocations:Map<String, Int>;
}

/** The function slots and their C names. */
typedef CSlotTables = {
	final names:Array<Null<String>>;
	final types:Array<Int>;
	final native:Array<Bool>;
	final symbols:Array<Null<String>>;
	final cNames:Array<String>;
	final cNameSlots:SymbolMap<Int>;
}

/** The C names `CStableNames` settled, by table position. */
typedef CSettledNames = {
	final structs:Array<String>;
	final structPointers:Array<String>;
	final types:Array<String>;
	final globals:Array<String>;
	final allocations:Array<String>;
	final natives:Array<Null<String>>;
	final pointers:Array<Null<String>>;
	final globalOffsets:Array<Int>;
}

/** `image.c` and what it was made of besides the module's tables. */
typedef CImageRecord = {
	final file:HlcFile;
	final usage:HlcUsage;
	final usedTypes:Array<Int>;
	final usedGlobals:Array<Int>;
	final usedNatives:Array<Int>;
	final allocationTypes:Array<Int>;
	final sourcePaths:Array<String>;

	/** The inline frames' table `image.c` holds, or null for none. */
	final inlineTable:Null<Bytes>;

	/** The per-slot inline sites `inlineTable` was encoded from, to skip re-encoding when unchanged. */
	final inlineSites:Map<Int, Array<CInlineSite>>;
}

/** What one build leaves for the next to compare its own tables with and take again (`CModule.emit`). */
typedef CEmitState = {
	/** 128-bit digest of the program declarations collecting reads (`CUnitCache.walkTablesDigest`). */
	final declarations:BackendUnitFingerprint;

	/** The unit cache's environment digest. */
	final environment:BackendUnitFingerprint;

	final entryPoint:String;
	final inlineAllocation:Bool;
	final debugLocals:Bool;
	final readsValueArrays:Bool;
	/** The module's tables without its functions (`CEmitTables.snapshot`). */
	final code:HlCode;

	/** Each function's slot and type (`CEmitTables.functionSlots`). */
	final functionSlots:Array<Int>;

	final globalSymbols:Array<Null<String>>;
	final slots:CSlotTables;
	final settled:CSettledNames;
	final fieldCache:Map<Int, Array<HlcField>>;
	final indexes:CNameIndexes;
	final boot:CBootResult;
	final freshArrayReturns:SymbolMap<Bool>;
	final freshReturnKeys:Map<String, String>;
	final freshArrayCandidateCount:Int;
	final nonNullFields:compiler.ir.analysis.IrNonNullFields;
	final allocationTypes:Map<Int, Bool>;
	final programFunctionNames:Array<String>;
	final pureCalls:Null<Map<Int, Bool>>;
	final functions:Map<String, CFunctionRecord>;
	final groups:Map<String, CGroupRecord>;
	final functionPaths:Array<String>;
	final functionFiles:Array<String>;
	final image:CImageRecord;
}

/**
 * Whether two builds' tables say the same. Each build assembles its tables afresh, so they are compared by what they hold, and
 * a kept text is taken again only when everything it was written from is the same.
 */
class CEmitTables {
	/** The tables of `code` the next build compares with, without the functions' code. */
	public static function snapshot(code:HlCode):HlCode {
		var result = new HlCode();
		result.types = code.types;
		result.strings = code.strings;
		result.ints = code.ints;
		result.globals = code.globals;
		result.natives = code.natives;
		result.constants = code.constants;
		result.functionNames = code.functionNames;
		result.typeLifetimes = code.typeLifetimes;
		result.entryPoint = code.entryPoint;
		return result;
	}

	public static function functionSlots(code:HlCode):Array<Int> {
		var result:Array<Int> = [];
		for (fn in code.functions) {
			result.push(fn.functionIndex);
			result.push(fn.type);
		}
		return result;
	}

	public static function sameInts(left:Array<Int>, right:Array<Int>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	public static function sameBools(left:Array<Bool>, right:Array<Bool>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	public static function sameTexts(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	public static function sameOptionalTexts(left:Array<Null<String>>, right:Array<Null<String>>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	public static function sameSlots(left:CSlotTables, right:CSlotTables):Bool
		return sameInts(left.types, right.types) && sameBools(left.native, right.native)
			&& sameTexts(left.cNames, right.cNames)
			&& sameOptionalTexts(left.names, right.names)
			&& sameOptionalTexts(left.symbols, right.symbols);

	/** The type tables, with the strings their names are; type and global positions must be the same too. */
	public static function sameTypes(left:HlCode, right:HlCode):Bool {
		if (left.types.length != right.types.length)
			return false;
		for (index in 0...left.types.length)
			if (!sameType(left, right, left.types[index], right.types[index]))
				return false;
		return true;
	}

	static function sameType(left:HlCode, right:HlCode, a:HlTypeDef, b:HlTypeDef):Bool {
		return switch a {
			case Simple(kind): switch b {
					case Simple(other): kind == other;
					default: false;
				};
			case Flavored(kind, flavor): switch b {
					case Flavored(other, otherFlavor): kind == other && flavor == otherFlavor;
					default: false;
				};
			case EnumTag(boxed, caches): switch b {
					case EnumTag(other, otherCaches): boxed == other && sameInts(caches, otherCaches);
					default: false;
				};
			case Parameterized(kind, parameter): switch b {
					case Parameterized(other, otherParameter): kind == other && parameter == otherParameter;
					default: false;
				};
			case Abstract(name): switch b {
					case Abstract(other): sameString(left, right, name, other);
					default: false;
				};
			case Function(arguments, result): switch b {
					case Function(other, otherResult): result == otherResult && sameInts(arguments, other);
					default: false;
				};
			case Method(arguments, result): switch b {
					case Method(other, otherResult): result == otherResult && sameInts(arguments, other);
					default: false;
				};
			case Object(name, base, global, fields, methods, bindings, id, interfaces): switch b {
					case Object(otherName, otherBase, otherGlobal, otherFields, otherMethods, otherBindings, otherId,
						otherInterfaces):
						sameString(left, right, name, otherName) && base == otherBase && global == otherGlobal
							&& id == otherId && sameInts(bindings, otherBindings) && sameInts(interfaces,
							otherInterfaces)
							&& sameFields(left, right, fields, otherFields)
							&& sameMethods(left, right, methods, otherMethods);
					default: false;
				};
			case Structure(name, global, fields, methods, bindings, interfaces): switch b {
					case Structure(otherName, otherGlobal, otherFields, otherMethods, otherBindings, otherInterfaces):
						sameString(left, right, name, otherName) && global == otherGlobal
							&& sameInts(bindings, otherBindings) && sameInts(interfaces, otherInterfaces)
							&& sameFields(left, right, fields, otherFields)
							&& sameMethods(left, right, methods, otherMethods);
					default: false;
				};
			case Virtual(name, fields): switch b {
					case Virtual(otherName, otherFields):
						if (!sameString(left, right, name, otherName) || fields.length != otherFields.length)
							false;
						else {
							var same = true;
							for (index in 0...fields.length)
								if (fields[index].type != otherFields[index].type
									|| !sameString(left, right, fields[index].name, otherFields[index].name))
									same = false;
							same;
						}
					default: false;
				};
			case Enum(name, global, constructors): switch b {
					case Enum(otherName, otherGlobal, others):
						if (!sameString(left, right, name, otherName) || global != otherGlobal
							|| constructors.length != others.length)
							false;
						else {
							var same = true;
							for (index in 0...constructors.length)
								if (!sameString(left, right, constructors[index].name, others[index].name)
									|| !sameInts(constructors[index].params, others[index].params))
									same = false;
							same;
						}
					default: false;
				};
		}
	}

	static function sameFields(left:HlCode, right:HlCode, a:Array<compiler.backend.hl.HlCode.HlObjectField>,
			b:Array<compiler.backend.hl.HlCode.HlObjectField>):Bool {
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (a[index].type != b[index].type || !sameString(left, right, a[index].name, b[index].name))
				return false;
		return true;
	}

	static function sameMethods(left:HlCode, right:HlCode, a:Array<compiler.backend.hl.HlCode.HlObjectMethod>,
			b:Array<compiler.backend.hl.HlCode.HlObjectMethod>):Bool {
		if (a.length != b.length)
			return false;
		for (index in 0...a.length)
			if (a[index].functionIndex != b[index].functionIndex || a[index].prototype != b[index].prototype
				|| !sameString(left, right, a[index].name, b[index].name))
				return false;
		return true;
	}

	static function sameString(left:HlCode, right:HlCode, a:Int, b:Int):Bool
		return a == b && text(left, a) == text(right, b);

	static function text(code:HlCode, index:Int):Null<String>
		return index >= 0 && index < code.strings.length ? code.strings[index] : null;

	public static function sameNatives(left:HlCode, right:HlCode):Bool {
		if (left.natives.length != right.natives.length)
			return false;
		for (index in 0...left.natives.length) {
			var a = left.natives[index], b = right.natives[index];
			if (a.type != b.type || a.functionIndex != b.functionIndex
				|| !sameString(left, right, a.library, b.library) || !sameString(left, right, a.name, b.name))
				return false;
		}
		return true;
	}

	/**
	 * Every table `image.c` is written from besides the types, natives and function slots: global types, function names, constants
	 * with the numbers and strings their fields name, lifetime groups and the entry point.
	 */
	public static function sameImageTables(left:HlCode, right:HlCode):Bool {
		if (left.entryPoint != right.entryPoint || !sameInts(left.globals, right.globals)
			|| !sameTexts(left.functionNames, right.functionNames)
			|| left.constants.length != right.constants.length
			|| left.typeLifetimes.length != right.typeLifetimes.length)
			return false;
		for (index in 0...left.constants.length) {
			var a = left.constants[index], b = right.constants[index];
			if (a.global != b.global || !sameInts(a.fields, b.fields))
				return false;
			for (field in a.fields) {
				if (field >= 0 && text(left, field) != text(right, field))
					return false;
				var number = field >= 0 && field < left.ints.length ? left.ints[field] : null,
					other = field >= 0 && field < right.ints.length ? right.ints[field] : null;
				if (number != other)
					return false;
			}
		}
		for (index in 0...left.typeLifetimes.length) {
			var a = left.typeLifetimes[index], b = right.typeLifetimes[index];
			if (a.group != b.group || !sameInts(a.types, b.types))
				return false;
		}
		return true;
	}
}
