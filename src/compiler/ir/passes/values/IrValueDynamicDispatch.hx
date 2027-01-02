package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.passes.objects.IrTypeHashDispatch;
import compiler.ir.pipeline.IrDerivedHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;
import compiler.ir.reuse.IrWarmRecords.IrValueDynamicDispatchCache;

/**
 * Select a boxed struct's declared equality at a Dynamic boundary. Per function (`IrFunctionPass`): a function's summary says
 * whether it calls `__dynamic_equal`, and the rewrite of one that does reads whether any struct registers (`REGISTERED`). The
 * dispatcher is derived (`IrDerivedHelpers`): it reads what it dispatches over (`DISPATCH`), so a session keeps last build's
 * while that prints the same.
 */
class IrValueDynamicDispatch extends IrFunctionPass {
	public static inline final STAGE = "value-dynamic-dispatch";

	static inline final EQUAL = "$value-dynamic-equal";

	/** The summary of a function that calls `__dynamic_equal`. */
	static inline final CALLS_EQUAL = 1;

	/** The summary of a function that may box or expose a non-primitive value into `Dynamic` (`ToDyn`, dynamic cast, dynamic array, or export). */
	static inline final HAS_VALUE_ESCAPE = 2;

	/** The summary of a function that constructs an enum (`MakeEnum`), relevant only when enum reflection is reached. */
	static inline final HAS_ENUM_ESCAPE = 4;

	/** The summary of a function that reads a field/structure through a `Dynamic` receiver. */
	static inline final HAS_DYN_FIELD = 8;

	/** The program-wide fact: 1 when a struct registers a Dynamic equality, so `__dynamic_equal` calls the dispatcher. */
	static inline final REGISTERED = 0;

	/** The dispatcher's fact (`IrDerivedHelpers`): each requested struct, and the equality it calls or the failure it throws. */
	static inline final DISPATCH = 0;

	final objects:Array<IrObject>;
	final unreached:Null<Map<String, Bool>>;
	final createdClasses:Null<Map<String, Bool>>;
	final reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	/** Each struct a Dynamic equality can meet, in type order, with the equality it declares. */
	var requested:Array<IrValueDynamicRequest> = [];
	var needsEqual = false;
	var names:Null<IrFunctionIndex> = null;
	var objectsByName:Null<IrObjectTable> = null;

	static function isValueEquality(fn:IrFunction):Bool
		return switch fn.provides {
			case Serves(type, operation): !type.match(Enum(_))
				&& IrProviders.base(operation) == ProviderOperation.Equals;
			case None: false;
		};

	/** With `unreached` (the functions a plain build's walk did not reach) and `createdClasses`, only reached equality helpers and structs that can exist register; otherwise every one does. */
	final declarations:IrProgramIndex;

	final builder:Null<IrBodyBuilder>;
	final helpers:Null<IrDerivedHelpers>;
	final stageMemos:Null<IrStageMemos>;
	var cacheHit:Null<IrValueDynamicDispatchCache> = null;
	var pendingCache:Null<IrValueDynamicDispatchCache> = null;
	var currentRunNumber = 0;
	var currentRunSince = 0;
	var currentRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		currentRunNumber = run.number;
		currentRunSince = run.since;
		currentRunChanged = run.changed;
		prepare(functions, summaries, names);
		currentRunChanged = null;
	}

	/** In a session `stageMemos` derives the dispatcher (`IrDerivedHelpers`) lazily; without, it is made. */
	public function new(declarations:IrProgramIndex, ?unreached:Map<String, Bool>, ?createdClasses:Map<String, Bool>,
			?builder:IrBodyBuilder, ?helpers:IrDerivedHelpers, ?stageMemos:IrStageMemos,
			?reachedNatives:compiler.core.Symbol.SymbolMap<Bool>) {
		this.declarations = declarations;
		this.builder = builder;
		this.helpers = helpers;
		this.stageMemos = stageMemos;
		objects = declarations.objects();
		this.unreached = unreached;
		this.createdClasses = createdClasses;
		this.reachedNatives = reachedNatives;
	}

	override public function skipsEmptySummary():Bool
		return true;

	override public function skipsSummary(summary:Int):Bool
		return (summary & CALLS_EQUAL) == 0;

	override public function summarize(fn:IrFunction):Int {
		var flags = fn.retention != Reachable ? HAS_VALUE_ESCAPE : 0;
		var hasCall = fn.mayContain(IrOpcode.Call);
		var mayEscape = fn.mayContain(IrOpcode.ToDyn) || fn.mayContain(IrOpcode.SafeCast)
			|| fn.mayContain(IrOpcode.MakeEnum) || fn.mayContain(IrOpcode.FieldGet)
			|| fn.mayContain(IrOpcode.StructureGet);
		if (!hasCall && !mayEscape)
			return flags;
		var allFlags = CALLS_EQUAL | HAS_VALUE_ESCAPE | HAS_ENUM_ESCAPE | HAS_DYN_FIELD;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (name == "__dynamic_equal")
						flags |= CALLS_EQUAL;
					else if ((flags & HAS_VALUE_ESCAPE) == 0 && isDynamicArrayEscapeCall(name)
						&& body.operandCount(row) > 0
						&& mayContainValueType(body.valueType(body.operand(row, 0))))
						flags |= HAS_VALUE_ESCAPE;
				} else {
					switch op {
						case IrOpcode.ToDyn:
							if ((flags & HAS_VALUE_ESCAPE) == 0
								&& mayContainValueType(body.valueType(body.operand(row, 0))))
								flags |= HAS_VALUE_ESCAPE;
						case IrOpcode.MakeEnum:
							flags |= HAS_ENUM_ESCAPE;
						case IrOpcode.SafeCast:
							if ((flags & HAS_VALUE_ESCAPE) == 0) {
								var out = body.output(row);
								if (out.exists() && isDynamicTargetType(body.valueType(out))
									&& mayContainValueType(body.valueType(body.operand(row, 0))))
									flags |= HAS_VALUE_ESCAPE;
							}
						case IrOpcode.FieldGet | IrOpcode.StructureGet:
							if ((flags & HAS_DYN_FIELD) == 0 && body.operandCount(row) > 0
								&& body.valueType(body.operand(row, 0)).match(Dyn))
								flags |= HAS_DYN_FIELD;
						default:
					}
				}
				if (flags == allFlags)
					return flags;
				row = body.nextRow(row);
			}
		}
		return flags;
	}

	static inline function mayContainValueType(type:IrType):Bool
		return switch type {
			case Void | Bool | I32 | I64 | F32 | F64 | Bytes | EnumTag(_): false;
			default: true;
		};

	static inline function isDynamicTargetType(type:IrType):Bool
		return switch type {
			case Dyn | SharedRef | Array(Dyn): true;
			default: false;
		};

	static inline function isDynamicArrayEscapeCall(name:String):Bool
		return name == "__array_check_cast" || name == "__array_get_any" || name == "__array_pop_any"
			|| name == "__array_shift_any" || name == "__array_concat_any";

	static inline function callsEqual(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.symbol(row).name == "__dynamic_equal";

	static function isFieldReflectionNative(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_object_field", "__reflect_get_property",
				"__reflect_copy", "__reflect_object_copy", "__reflect_call_method",
				"__type_class_create", "__type_class_create_empty": true;
			default: false;
		};

	static function collectFunctionEscapeSignature(fn:IrFunction, reflectsEnums:Bool):Array<Int> {
		var seen:Null<Map<Int, Bool>> = null, ids:Array<Int> = [];
		inline function addId(id:Int):Void {
			if (seen != null) {
				if (!seen.exists(id)) {
					seen.set(id, true);
					ids.push(id);
				}
			} else if (ids.indexOf(id) < 0) {
				ids.push(id);
				if (ids.length == 16) {
					seen = [for (existing in ids) existing => true];
				}
			}
		}
		inline function addType(type:IrType):Void
			if (mayContainValueType(type))
				addId(compiler.ir.IrTypeIds.id(type));
		if (fn.retention != Reachable) {
			addType(fn.result);
			for (arg in fn.arguments)
				addType(arg.type);
		}
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ToDyn:
						var operand = body.operand(row, 0);
						if (mayContainValueType(body.valueType(operand)))
							addId(body.valueTypeId(operand));
					case IrOpcode.SafeCast:
						var out = body.output(row);
						if (out.exists() && isDynamicTargetType(body.valueType(out))) {
							var operand = body.operand(row, 0);
							if (mayContainValueType(body.valueType(operand)))
								addId(body.valueTypeId(operand));
						}
					case IrOpcode.MakeEnum if (reflectsEnums):
						var out = body.output(row);
						if (out.exists())
							addId(-1 - body.valueTypeId(out));
						for (k in 0...body.operandCount(row))
							addId(-1 - body.valueTypeId(body.operand(row, k)));
					case IrOpcode.FieldGet | IrOpcode.StructureGet:
						if (body.operandCount(row) > 0 && body.valueType(body.operand(row, 0)).match(Dyn))
							addId(-1000000000);
					case IrOpcode.Call if (isDynamicArrayEscapeCall(body.symbol(row).name)
						&& body.operandCount(row) > 0):
						var operand = body.operand(row, 0);
						if (mayContainValueType(body.valueType(operand)))
							addId(body.valueTypeId(operand));
					default:
				}
				row = body.nextRow(row);
			}
		}
		ids.sort((a, b) -> a - b);
		return ids;
	}

	static function sameIntArray(a:Null<Array<Int>>, b:Null<Array<Int>>):Bool {
		var aLen = a == null ? 0 : a.length, bLen = b == null ? 0 : b.length;
		if (aLen != bLen)
			return false;
		if (a != null && b != null)
			for (i in 0...aLen)
				if (a[i] != b[i])
					return false;
		return true;
	}

	static function sameFunctionEscapes(left:IrFunction, right:IrFunction, reflectsEnums:Bool,
			cachedRight:Null<Array<Int>>, hasCached:Bool):Bool {
		var a = collectFunctionEscapeSignature(left, reflectsEnums);
		var b = hasCached ? cachedRight : collectFunctionEscapeSignature(right, reflectsEnums);
		return sameIntArray(a, b);
	}

	function reachesEnumReflection():Bool {
		if (reachedNatives == null)
			return true;
		for (native in declarations.nativesByName())
			if (native.symbol == "__type_enum_parameters"
				&& reachedNatives.exists(SymbolTable.intern(native.name)))
				return true;
		return false;
	}

	static function sameNameSetExcept(prev:Null<Map<String, Bool>>, next:Null<Map<String, Bool>>,
			removed:Map<String, Bool>, added:Map<String, Bool>):Bool {
		if (prev == next)
			return true;
		if (prev == null || next == null)
			return false;
		for (name in prev.keys())
			if (!next.exists(name) && !removed.exists(name))
				return false;
		for (name in next.keys())
			if (!prev.exists(name) && !added.exists(name))
				return false;
		return true;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		this.names = names;
		var memos = stageMemos,
			cache = memos != null ? memos.valueDynamicDispatchCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& summaries.length == functions.length
			&& IrWalkTables.sameObjectList(cache.objectsIn, objects)
			&& IrDeclarationEquality.sameInterfaces(cache.interfacesIn, declarations.interfaces())
			&& IrDeclarationEquality.sameEnums(cache.enumsIn, declarations.enums())
			&& IrDeclarationEquality.sameNameSet(cache.createdClasses, createdClasses)
			&& IrDeclarationEquality.sameSymbolSet(cache.reachedNatives, reachedNatives)) {
			var hasValues = false;
			for (object in objects)
				if (object.isValue) {
					hasValues = true;
					break;
				}
			var reflectsEnums = cache.needsEqual && hasValues && reachesEnumReflection();
			var escapeMask = HAS_VALUE_ESCAPE | HAS_DYN_FIELD | (reflectsEnums ? HAS_ENUM_ESCAPE : 0);
			var cachedEscapes = cache.escapeSigs;
			var prevFns = cache.functionsIn,
				prevSums = cache.summariesIn,
				curLen = functions.length,
				prevLen = prevFns.length;
			if (curLen == prevLen && IrDeclarationEquality.sameNameSet(cache.unreached, unreached)) {
				var ok = true, dirty:Null<Array<Int>> = null;
				var fastChanged = (currentRunSince != 0
					&& cache.preparedRun == currentRunSince) ? currentRunChanged : null;
				var scanCount = fastChanged != null ? fastChanged.length : curLen;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					var fn = functions[i], prev = prevFns[i];
					if (fn != prev) {
						var declMatters = fn.retention != Reachable || prev.retention != Reachable
							|| isValueEquality(fn) || isValueEquality(prev);
						if (fn.symbol.functionKey() != prev.symbol.functionKey()
							|| summaries[i] != prevSums[i]
							|| (declMatters && !IrWalkTables.sameDeclaration(fn, prev))
							|| (cache.needsEqual && hasValues
							&& (unreached == null || !unreached.exists(fn.name))
							&& ((summaries[i] | prevSums[i]) & escapeMask) != 0
							&& !sameFunctionEscapes(fn, prev, reflectsEnums,
							cachedEscapes == null ? null : cachedEscapes.get(i), cachedEscapes != null))) {
							ok = false;
							break;
						}
						if (dirty == null)
							dirty = [];
						dirty.push(i);
					}
				}
				if (ok) {
					memos.valueDynamicDispatchCache.changeInPlace();
					if (dirty != null)
						for (idx in dirty)
							prevFns[idx] = functions[idx];
					cache.preparedRun = currentRunNumber;
					requested = cache.requested;
					needsEqual = cache.needsEqual;
					cacheHit = cache;
					return;
				}
			} else if (curLen > prevLen ? curLen - prevLen <= 32 : prevLen - curLen <= 32) {
				var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
				while (prefixLen < minLen
					&& functions[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
					.symbol.functionKey())
					suffixLen++;
				var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= 32 && midPrev <= 32) {
					var ok = true,
						removedNames:Map<String, Bool> = [],
						addedNames:Map<String, Bool> = [];
					inline function inertFn(fn:IrFunction, sum:Int, unr:Null<Map<String, Bool>>):Bool
						return (unr != null && unr.exists(fn.name))
							|| ((sum & (CALLS_EQUAL | escapeMask)) == 0 && !isValueEquality(fn)
							&& fn.retention == Reachable);
					inline function samePair(i:Int, old:Int):Bool {
						var fn = functions[i], prev = prevFns[old];
						if (fn == prev)
							return true;
						var declMatters = fn.retention != Reachable || prev.retention != Reachable
							|| isValueEquality(fn) || isValueEquality(prev);
						return summaries[i] == prevSums[old]
							&& (!declMatters || IrWalkTables.sameDeclaration(fn, prev))
							&& (!cache.needsEqual || !hasValues
							|| (unreached != null && unreached.exists(fn.name))
							|| ((summaries[i] | prevSums[old]) & escapeMask) == 0
							|| sameFunctionEscapes(fn, prev, reflectsEnums,
							cachedEscapes == null ? null : cachedEscapes.get(old), cachedEscapes != null));
					}
					for (i in 0...prefixLen)
						if (!samePair(i, i)) {
							ok = false;
							break;
						}
					var shift = prevLen - curLen;
					if (ok)
						for (i in (curLen - suffixLen)...curLen)
							if (!samePair(i, i + shift)) {
								ok = false;
								break;
							}
					if (ok) {
						var midPrevByKey = new Map<Int, Int>(), matchedPrev = new Map<Int, Bool>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevByKey.set(prevFns[old].symbol.functionKey(), old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevByKey.get(fn.symbol.functionKey());
							if (old != null) {
								matchedPrev.set(old, true);
								if (!samePair(i, old)) {
									ok = false;
									break;
								}
							} else {
								if (!inertFn(fn, summaries[i], unreached)) {
									ok = false;
									break;
								}
								addedNames.set(fn.name, true);
							}
						}
						if (ok)
							for (old in prefixLen...prefixLen + midPrev)
								if (!matchedPrev.exists(old)) {
									var prev = prevFns[old];
									if (!inertFn(prev, prevSums[old], cache.unreached)) {
										ok = false;
										break;
									}
									removedNames.set(prev.name, true);
								}
					}
					if (ok && sameNameSetExcept(cache.unreached, unreached, removedNames, addedNames)) {
						memos.valueDynamicDispatchCache.changeInPlace();
						if (midCur == 1 && midPrev == 0) {
							prevFns.insert(prefixLen, functions[prefixLen]);
							prevSums.insert(prefixLen, summaries[prefixLen]);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else if (midCur == 0 && midPrev == 1) {
							prevFns.splice(prefixLen, 1);
							prevSums.splice(prefixLen, 1);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else {
							cache.functionsIn = functions.copy();
							cache.summariesIn = summaries.copy();
						}
						cache.escapeSigs = null;
						cache.unreached = unreached;
						cache.preparedRun = currentRunNumber;
						requested = cache.requested;
						needsEqual = cache.needsEqual;
						cacheHit = cache;
						return;
					}
				}
			}
		}
		for (index in 0...functions.length)
			if ((summaries[index] & CALLS_EQUAL) != 0
				&& (unreached == null || !unreached.exists(functions[index].name))) {
				needsEqual = true;
				break;
			}
		var found:Array<IrValueDynamicRequest> = [];
		var recordedEscapes:Null<Map<Int, Array<Int>>> = null;
		if (needsEqual) {
			var values:Map<String, Bool> = [], hasValues = false;
			for (object in objects)
				if (object.isValue) {
					values.set(object.name, true);
					hasValues = true;
				}
			if (memos != null && !memos.checks && hasValues)
				recordedEscapes = new Map<Int, Array<Int>>();
			var escapedValues = collectEscapedValues(functions, summaries, values, recordedEscapes);
			var registeredValues:Map<String, Bool> = [];
			function valueType(type:IrType):Null<IrType> return switch type {
				case Nullable(inner): valueType(inner);
				case Obj(nameSym) if (values.exists(nameSym.name())): type;
				default: null;
			};
			// A request per equality a struct declares (`isValueEquality`; two source types can lower to one struct), or one with none,
			// for a struct that can box into Dynamic.
			function register(type:IrType, equality:Null<String>):Void {
				var name = switch valueType(type) {
					case Obj(nameSym): nameSym.name();
					default: throw new InternalError('Dynamic struct boundary "${IrTypeIdentity.text(type)}" has no value type');
				};
				if (!escapedValues.exists(name))
					return;
				found.push({type: Obj(SymbolTable.intern(name)), equality: equality});
				registeredValues.set(name, true);
			}
			for (fn in functions) if ((unreached == null || !unreached.exists(fn.name)) && isValueEquality(fn)
				&& fn.arguments.length == 2
				&& (switch fn.arguments[0].type {
					case Obj(nameSym): values.exists(nameSym.name());
					default: false;
				}))
					register(fn.arguments[0].type, fn.name);
			// Still reject equality for a nonconforming struct that can reach Dynamic.
			for (object in objects) if (object.isValue && !registeredValues.exists(object.name)
				&& escapedValues.exists(object.name)
				&& (createdClasses == null || createdClasses.exists(object.name)))
				register(Obj(SymbolTable.intern(object.name)), null);
			// In type order; a struct's equalities in the order of their names, which only keeps the order fixed (the first is called).
			found.sort((a, b) -> {
				var order = std.Comparison.compare(IrTypeIdentity.text(a.type), IrTypeIdentity.text(b.type));
				return order != 0 ? order : std.Comparison.compare(a.equality ?? "", b.equality ?? "");
			});
		}
		requested = found;
		if (memos != null && !memos.checks) {
			pendingCache = {
				preparedRun: currentRunNumber,
				objectsIn: objects.copy(),
				interfacesIn: declarations.interfaces().copy(),
				enumsIn: declarations.enums().copy(),
				unreached: unreached,
				createdClasses: createdClasses,
				reachedNatives: reachedNatives,
				functionsIn: compiler.ir.pipeline.IrFunctionStages.copyWithHeadroom(functions),
				summariesIn: compiler.ir.pipeline.IrFunctionStages.copyWithHeadroom(summaries),
				escapeSigs: recordedEscapes,
				requested: requested,
				needsEqual: needsEqual,
				hasEqualOut: false,
				generatedEqual: null,
				derivedSlot: -1
			};
			memos.valueDynamicDispatchCache.set(pendingCache);
		}
	}

	/**
	 * Computes the value structs (`values`) that can reach a `Dynamic` boundary from reached functions: direct `ToDyn`,
	 * `SafeCast` to `Dynamic`/`Array<Dynamic>`, interface boxing (`ToDyn(Virtual)`), dynamic array views, enum payloads
	 * (via `Type.enumParameters` or boxed enums), `@:keep`/`@:expose` boundaries, and (when field reflection is reached)
	 * fields of created objects.
	 */
	function collectEscapedValues(functions:Array<IrFunction>, summaries:Array<Int>,
			values:Map<String, Bool>, ?recordedEscapes:Map<Int, Array<Int>>):Map<String, Bool> {
		var escapedValues:Map<String, Bool> = [];
		var reflectsFields = reachedNatives == null,
			reflectsEnums = reachedNatives == null;
		if (reachedNatives != null) {
			for (native in declarations.nativesByName())
				if (reachedNatives.exists(SymbolTable.intern(native.name))) {
					if (isFieldReflectionNative(native.symbol))
						reflectsFields = true;
					if (native.symbol == "__type_enum_parameters")
						reflectsEnums = true;
				}
		}
		var map = objectsMap(),
			enumsByName = declarations.enumsByName(),
			seenObjects:Map<String, Bool> = [],
			seenInterfaces:Map<String, Bool> = [],
			seenEnums:Map<String, Bool> = [],
			pendingTypes:Array<IrType> = [];
		function expandObjectFields(name:String):Void {
			if (seenObjects.exists(name))
				return;
			seenObjects.set(name, true);
			var current = map.get(name);
			while (current != null) {
				for (field in current.fields)
					pendingTypes.push(compiler.ir.IrTypeTools.valueType(field.type));
				current = current.base == null ? null : map.get(current.base);
			}
		}
		function drainTypes():Void {
			while (pendingTypes.length > 0) {
				var type = pendingTypes.pop();
				if (type == null)
					break;
				switch type {
					case Obj(nameSym):
						var name = nameSym.name();
						if (values.exists(name))
							escapedValues.set(name, true);
						if (reflectsFields)
							expandObjectFields(name);
					case Structure(nameSym):
						expandObjectFields(nameSym.name());
					case Virtual(ifaceSym):
						var name = ifaceSym.name();
						if (!seenInterfaces.exists(name)) {
							seenInterfaces.set(name, true);
							for (implementor in declarations.implementorsOf(name))
								if (createdClasses == null || createdClasses.exists(implementor.name))
									pendingTypes.push(Obj(SymbolTable.intern(implementor.name)));
						}
					case Nullable(inner) | Array(inner) | Iterator(inner):
						pendingTypes.push(inner);
					case Enum(enumSym):
						var name = enumSym.name();
						if (!seenEnums.exists(name)) {
							seenEnums.set(name, true);
							var decl = enumsByName.get(name);
							if (decl != null)
								for (c in decl.cases)
									for (param in c.params)
										pendingTypes.push(param);
						}
					case Function(args, result):
						for (arg in args)
							pendingTypes.push(arg);
						pendingTypes.push(result);
					default:
				}
			}
		}
		function markType(type:IrType):Void {
			pendingTypes.push(type);
			drainTypes();
		}
		var enumPayloads:Array<IrType> = [];
		var escapeMask = HAS_VALUE_ESCAPE | HAS_DYN_FIELD | (reflectsEnums ? HAS_ENUM_ESCAPE : 0);
		for (index in 0...functions.length) {
			if ((summaries[index] & escapeMask) == 0)
				continue;
			var fn = functions[index];
			if (unreached != null && unreached.exists(fn.name))
				continue;
			var sigIds:Null<Array<Int>> = recordedEscapes != null ? [] : null;
			var sigSeen:Null<Map<Int, Bool>> = null;
			inline function recordId(id:Int):Void {
				if (sigIds != null) {
					if (sigSeen != null) {
						if (!sigSeen.exists(id)) {
							sigSeen.set(id, true);
							sigIds.push(id);
						}
					} else if (sigIds.indexOf(id) < 0) {
						sigIds.push(id);
						if (sigIds.length == 16)
							sigSeen = [for (existing in sigIds) existing => true];
					}
				}
			}
			if (fn.retention != Reachable) {
				markType(fn.result);
				if (mayContainValueType(fn.result))
					recordId(compiler.ir.IrTypeIds.id(fn.result));
				for (arg in fn.arguments) {
					markType(arg.type);
					if (mayContainValueType(arg.type))
						recordId(compiler.ir.IrTypeIds.id(arg.type));
				}
			}
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.ToDyn:
							var op = body.operand(row, 0), t = body.valueType(op);
							markType(t);
							if (mayContainValueType(t))
								recordId(body.valueTypeId(op));
						case IrOpcode.SafeCast:
							var out = body.output(row);
							if (out.exists() && isDynamicTargetType(body.valueType(out))) {
								var op = body.operand(row, 0), t = body.valueType(op);
								markType(t);
								if (mayContainValueType(t))
									recordId(body.valueTypeId(op));
							}
						case IrOpcode.MakeEnum:
							if (reflectsEnums) {
								var out = body.output(row);
								if (out.exists()) {
									enumPayloads.push(body.valueType(out));
									recordId(-1 - body.valueTypeId(out));
								}
								for (k in 0...body.operandCount(row)) {
									var op = body.operand(row, k);
									enumPayloads.push(body.valueType(op));
									recordId(-1 - body.valueTypeId(op));
								}
							}
						case IrOpcode.FieldGet | IrOpcode.StructureGet:
							if (body.operandCount(row) > 0 && body.valueType(body.operand(row, 0)).match(Dyn)) {
								reflectsFields = true;
								recordId(-1000000000);
							}
						case IrOpcode.Call
							if (isDynamicArrayEscapeCall(body.symbol(row).name) && body.operandCount(row) > 0):
							var op = body.operand(row, 0), t = body.valueType(op);
							markType(t);
							if (mayContainValueType(t))
								recordId(body.valueTypeId(op));
						default:
					}
					row = body.nextRow(row);
				}
			}
			if (recordedEscapes != null && sigIds != null && sigIds.length > 0) {
				sigIds.sort((a, b) -> a - b);
				recordedEscapes.set(index, sigIds);
			}
		}
		for (payload in enumPayloads)
			markType(payload);
		if (reflectsFields) {
			for (object in objects)
				if (!object.isValue && (createdClasses == null || createdClasses.exists(object.name)))
					expandObjectFields(object.name);
			// Also expand any already-escaped struct's fields (in case `reflectsFields` turned true mid-scan).
			var pending = [for (name in escapedValues.keys()) name];
			for (name in pending)
				expandObjectFields(name);
			drainTypes();
		}
		return escapedValues;
	}

	override public function fact(kind:Int, key:String):Int
		return requested.length > 0 ? 1 : 0;

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameFlag(requested.length > 0);

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if ((summary & CALLS_EQUAL) == 0 || reader.read(REGISTERED, "") == 0)
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(fn.encodedBody(), workerBuilder),
			body = edit.acquire(workerBuilder);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (callsEqual(body, row))
					body.setOperation(row, IrOpcode.Call, IrSymbol.of(EQUAL).id);
				row = body.nextRow(row);
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var memos = stageMemos, cached = cacheHit;
		if (cached != null && cached.hasEqualOut && memos != null) {
			var equalFn = cached.generatedEqual;
			if (equalFn == null)
				return functions;
			if (cached.derivedSlot >= 0)
				memos.sharedStage("ir-derived", true).functions.hold(memos.database, cached.derivedSlot);
			memos.stageFacts.markStageLive(memos.database, STAGE + ":helpers");
			var result = functions.copy();
			result.push(equalFn);
			return result;
		}
		if (needsEqual && requested.length > 0 && names != null) {
			var helperSet = helpers ?? new IrDerivedHelpers(STAGE, memos, builder);
			helperSet.print = (_, _) -> [
				for (request in requested)
					'${IrTypeIdentity.text(request.type)} ${request.equality ?? "-"} ${declaredEquatable(request.type)}'
			].join("\n");
			// The array may be the one the stage was given.
			var result = functions.copy();
			var equalFn = helperSet.make(EQUAL, reader -> {
				reader.read(DISPATCH, "");
				dispatcher(requested, declaredEquatable);
			});
			result.push(equalFn);
			var pending = pendingCache;
			if (pending != null && memos != null && !memos.checks) {
				var derivedQueries = memos.sharedStage("ir-derived", true);
				pending.derivedSlot = derivedQueries.functions.slotOf(derivedQueries.sharedKey(STAGE,
					equalFn.symbol.functionKey()));
				pending.generatedEqual = equalFn;
				pending.hasEqualOut = true;
			}
			return result;
		}
		var pending = pendingCache;
		if (pending != null)
			pending.hasEqualOut = true;
		return functions;
	}

	function objectsMap():IrObjectTable {
		var known = objectsByName;
		if (known == null) {
			known = IrObjectTable.ofIndex(declarations);
			objectsByName = known;
		}
		return known;
	}

	/** A struct that declares Equatable has an equality provider; one that does not must still throw at run time when compared. */
	function declaredEquatable(type:IrType):Bool {
		var map = objectsMap();
		var current = switch type {
			case Obj(nameSym): var name = nameSym.name();
				map.get(name);
			default: null;
		};
		while (current != null) {
			if (current.interfaces.indexOf(StdlibNames.EQUATABLE) >= 0)
				return true;
			current = current.base == null ? null : map.get(current.base);
		}
		return false;
	}

	static function dispatcher(requested:Array<IrValueDynamicRequest>, declaredEquatable:(IrType) -> Bool):IrFunction {
		var builder = new IrBuilder(), left = builder.argument("left", Dyn), right = builder.argument("right", Dyn);
		var byId:Map<Int, Array<IrValueDynamicRequest>> = [];
		for (request in requested) {
			var id = IrTypeIdentity.id(request.type), group = byId.get(id);
			if (group == null) byId.set(id, group = []);
			group.push(request);
		}
		var ids = [for (id in byId.keys()) id];
		var actual = builder.call("__dynamic_object_type_id", [left], I32),
			fallback = builder.createBlock(),
			returnFalse = builder.createBlock(),
			nonEquatable:Null<compiler.ir.IrBlockId> = null;
		IrTypeHashDispatch.emit(builder, actual, ids, id -> {
			// Every id is one of byId's.
			for (request in byId.get(id) ?? []) {
				var type = request.type,
					typeVal = builder.typeValue(type),
					matched = builder.createBlock(),
					next = builder.createBlock(),
					equality = request.equality;
				builder.branch(builder.call("__std_is_exact_type", [left, typeVal], Bool), matched, next);
				builder.select(matched);
				if (equality != null) {
					var same = builder.createBlock();
					builder.branch(builder.call("__std_is_exact_type", [right, typeVal], Bool), same, returnFalse);
					builder.select(same);
					builder.returnValue(builder.call(equality, [
						builder.safeCast(left, type),
						builder.safeCast(right, type)
					], Bool));
				} else if (declaredEquatable(type)) {
					throw new InternalError('internal error: struct "${compiler.ir.IrTypeIdentity.text(type)}" declares Equatable but has no reached equality provider');
				} else {
					var failBlock = nonEquatable;
					if (failBlock == null) {
						failBlock = builder.createBlock();
						nonEquatable = failBlock;
					}
					builder.branch(builder.call("__std_is_exact_type", [right, typeVal], Bool), failBlock,
						returnFalse);
				}
				builder.select(next);
			}
			builder.jump(fallback);
		}, fallback);
		builder.select(returnFalse);
		builder.returnValue(builder.constBool(false));
		if (nonEquatable != null) {
			builder.select(nonEquatable);
			builder.throwValue(builder.toDyn(builder.constString("Struct value does not conform to Equatable")));
		}
		builder.select(fallback);
		builder.returnValue(builder.call("__dynamic_equal", [left, right], Bool));
		return builder.finish(EQUAL, Bool, GeneratedHelper);
	}
}

/** A struct a Dynamic equality can meet (`IrValueDynamicDispatch`): its type, and the equality it declares, or null for none. */
typedef IrValueDynamicRequest = {
	final type:IrType;
	final equality:Null<String>;
}
