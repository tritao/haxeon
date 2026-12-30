package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.IrTargetLowering;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrDerivedHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.TargetProfile;

private typedef ReflectedLayout = {
	final name:String;
	final isValue:Bool;
	/** The fields as the class declares them (`IrNullableScalarFlow.declaredFields`). */
	final fields:Array<IrObjectField>;

	/** The arrays held erased, by name, each with the hidden field beside it that holds their element type (`ProgramFacts.elementsField`). */
	final elements:Map<String, String>;

	/** The scalar of each field stored as a flag and a payload, by its name. */
	final split:Map<String, IrType>;

	/** The optional fields of a structure's record that can hold null, by name: reflection lists one only while it holds a value. */
	final optional:Map<String, Bool>;

	final methods:Array<{name:String, functionName:String, type:IrType}>;
	final payload:Null<String>;
	final observable:Bool;
	final observableBits:Null<compiler.core.Symbol.SymbolMap<Int>>;
}

/** What a store or a delete by name must not do to a field, which HashLink's runtime does not know. */
private class StoreGuards {
	/** Whether the native writes fields at all: a store or a delete. */
	public final any:Bool;

	final checksArrays:Bool;

	function new(any:Bool, checksArrays:Bool) {
		this.any = any;
		this.checksArrays = checksArrays;
	}

	/** The guards of the native with `symbol`; `arrayChecks` where the target's arrays record their element type. */
	public static function of(symbol:String, arrayChecks:Bool):StoreGuards {
		var isSet = symbol == "__reflect_set_field";
		return new StoreGuards(isSet || symbol == "__reflect_delete_field", isSet && arrayChecks);
	}

	/** Whether `field`, a field of `layout`, does not take every value of its runtime type, or null. */
	public function guarded(layout:ReflectedLayout, field:IrObjectField):Bool
		return (any && field.nonNull == true) || checksElements(field) || checksErased(layout, field);

	/** Whether some layout with the field `field` of an object guards it, or the array the hidden field `field` is beside. */
	public function guardsObjectField(field:IrObjectField):Bool
		return (any && field.nonNull == true) || checksElements(field)
			|| (checksArrays && field.name.startsWith(ProgramFacts.ELEMENTS_PREFIX));

	/** Whether a store into `field` checks the elements of the array it stores against those `layout`'s instance was made with. */
	public function checksErased(layout:ReflectedLayout, field:IrObjectField):Bool
		return checksArrays && layout.elements.exists(field.name);

	/** Whether a store into `field` checks the elements of the array it stores. */
	public function checksElements(field:IrObjectField):Bool
		return checksArrays && IrTargetLowering.isCheckedArray(IrTypeTools.valueType(field.type));
}

/**
 * How a HashLink dispatcher finds a value's layout from its class id (`IrClassIds`), where the ids are the program's: a class's
 * subclasses have the ids after its own, so the layout of each id is the nearest layout among the class and the classes it extends.
 */
private typedef LayoutDispatch = {
	/** Sorted half-open runs of class ids that take one layout, with the layout's index. */
	final runs:Array<{first:Int, end:Int, layout:Int}>;

	/**
	 * What a value without a class id can be, tested in turn: an object of a class the build numbered none for (one made by
	 * reflection), by its exact class and the index of the layout it takes, then the layouts that are no class (values).
	 */
	final exact:Array<{name:String, layout:Int}>;
	final tested:Array<Int>;
}

/**
 * Field reflection over compiled object layouts, for runtimes that cannot look up object fields by
 * name (Wasm). Each `__reflect_object_*` native a program declares becomes a generated function
 * that tests the value against every reflectable object type, most derived first, and calls that
 * layout's generated function to compare field names. HashLink reflects through its own runtime and never declares these natives.
 *
 * Where the runtime's own reflection would show a HashLink object other than as Haxe does (`hasSpecialFields`), its natives get a
 * dispatcher too, to a function per layout. With the program's class ids it reads the value's id once and finds the layout by a binary
 * search over runs of ids (`LayoutDispatch`), so a reflective access to anything else, such as a dynamic object, costs the same however
 * many layouts the program has; without them, as in a live session, it tests the layouts in turn.
 */
class IrObjectReflection {
	public static inline final STAGE = "object-reflection";

	/** What a helper reads (`IrDerivedHelpers`): the native it implements, by name. */
	static inline final NATIVE = 0;

	/** What a helper reads: a reflected layout, by name. */
	static inline final LAYOUT = 1;

	/** What a helper reads: the layouts a native's dispatcher tests, in order, and how it finds them by class id, by the native's name. */
	static inline final LAYOUTS = 2;

	/** What a HashLink guard checks and which one it goes on to, by its name; and which guard a dispatcher calls for each layout, by the native's. */
	static inline final GUARDS = 3;

	/**
	 * With `profile.nativeReflectionDispatch`, only the per-layout functions are generated and each native stays declared, listing
	 * them as the functions its backend implementation calls: the backend finds a value's layout from the type id in its header
	 * (linear Wasm), which costs the same however many layouts the program has. The helpers are lowered for `profile`'s target as
	 * the program's functions were before (`IrTargetLowering`), so a store by name checks an array's elements as a cast does. Each helper is made through `helpers`
	 * (`IrDerivedHelpers`), which a session gives so a helper whose declarations are unchanged is last build's. `classIds`, when they
	 * are the program's and numbered from the class tree (`IrClassIdState.subtrees`), let HashLink's dispatchers search by class id.
	 */
	public static function generate(facts:ProgramFacts, natives:Array<IrNative>, objects:Array<IrObject>,
			reflectable:Array<String>, functions:Array<IrFunction>, profile:TargetProfile, index:IrProgramIndex,
			?reached:compiler.core.Symbol.SymbolMap<Bool>,
			checking:Bool = false, ?helpers:IrDerivedHelpers, ?classIds:IrClassIdState):Array<IrNative> {
		var tableDispatch = profile.nativeReflectionDispatch,
			derived = helpers ?? new IrDerivedHelpers(STAGE),
			nativesByName:Map<String, IrNative> = [for (native in natives) native.name => native],
			layoutsByName:Map<String, ReflectedLayout> = [],
			dispatched:Map<String, Array<ReflectedLayout>> = [],
			dispatches:Map<String, LayoutDispatch> = [],
			guardPrints:Map<String, String> = [];
		// Outside a session the helpers may be made on threads (`IrDerivedHelpers.makeAll`), each of which edits with its own builder.
		derived.lower = fn -> IrTargetLowering.lowerFunction(fn, profile, index,
			derived.kept() ? derived.builder : null);
		derived.print = (kind, key) -> switch kind {
			case NATIVE:
				var native = nativesByName.get(key);
				native == null ? "" : nativePrint(native, profile);
			case LAYOUT:
				var layout = layoutsByName.get(key);
				layout == null ? "" : layoutPrint(layout);
			case GUARDS: guardPrints.get(key) ?? "";
			case _:
				var used = dispatched.get(key), dispatch = dispatches.get(key);
				used == null ? "" : [for (layout in used) layout.name].join("\n")
					+ (dispatch == null ? "" : "\n" + dispatchPrint(dispatch));
		};
		var symbols = helperSymbols();
		var objectTable:Null<IrObjectTable> = null;
		inline function objectsByName():IrObjectTable {
			var known = objectTable;
			if (known == null)
				objectTable = known = IrObjectTable.ofIndex(IrProgramIndex.ofTables(objects));
			return known;
		}
		// When the compile checks its reuse (`checking`): the helpers generated for one native call exactly what its layouts need,
		// and the walk was told at least that.
		function verify(native:IrNative, used:Array<ReflectedLayout>, start:Int,
				?skipSplit:Map<String, Bool>):Void
			if (checking)
				checkHelpers(native.symbol, used, functions.slice(start), objectsByName(),
					facts.observableFieldBitsById, skipSplit);
		var remaining:Array<IrNative> = [],
			layouts:Null<Array<ReflectedLayout>> = null;
		for (native in natives) {
			// A helper is generated for a native that reached code calls, which is also the native whose dependencies the walk reached; a native
			// nothing calls stays a declaration.
			// A literal's own store is the runtime's, for the runtime's own object (`IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD`).
			if (native.name == IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD
				|| (reached != null && symbols.indexOf(native.symbol) >= 0
				&& !reached.exists(compiler.core.Symbol.SymbolTable.intern(native.name)))) {
				remaining.push(native);
				continue;
			}
			var start = functions.length;
			// Field listings keep their allocation-free constant names; the native helpers allocate field arrays.
			var projectValues = switch native.symbol {
				case "__reflect_field", "__reflect_set_field", "__reflect_field_count", "__reflect_field_name": true;
				default: false;
			};
			var guards = StoreGuards.of(native.symbol, profile.nativeArrayChecks);
			var listsFields = switch native.symbol {
				case "__reflect_has_field", "__reflect_field_count", "__reflect_field_name": true;
				default: false;
			};
			if (isHashLinkReflection(native.symbol)
				&& hasSpecialFields(objects, projectValues, guards, listsFields)) {
				if (layouts == null)
					layouts = layoutsOf(facts, objects, reflectable, functions, layoutsByName);
				var affected = affectedLayouts(layouts, objects, projectValues, guards, listsFields);
				if (affected.length > 0) {
					var fallback = OPTIONAL_PREFIX + native.name;
					remaining.push({
						name: fallback,
						library: native.library,
						symbol: native.symbol,
						arguments: native.arguments,
						result: native.result
					});
					dispatched.set(native.name, affected);
					var dispatch = classIds == null ? null : dispatchOf(affected, classIds, objects, objectsByName());
					if (dispatch != null)
						dispatches.set(native.name, dispatch);
					var guardOnly = new Map<String, Bool>();
					functions.push(hashLinkReflection(native, fallback, affected, objects, objectsByName(),
						projectValues, functions, derived, dispatch, guards, guardOnly, guardPrints, classIds));
					verify(native, affected, start, guardOnly);
					continue;
				}
			}
			if (!native.symbol.startsWith("__reflect_object_")) {
				remaining.push(native);
				continue;
			}
			if (layouts == null)
				layouts = layoutsOf(facts, objects, reflectable, functions, layoutsByName);
			dispatched.set(native.name, layouts);
			// Copying allocates a value of the matching layout, so it keeps the per-layout dispatcher instead of joining the table.
			if (tableDispatch && native.symbol != "__reflect_object_copy") {
				remaining.push({
					name: native.name,
					library: native.library,
					symbol: native.symbol,
					arguments: native.arguments,
					result: native.result,
					generatedFunctionDependencies: tableLayoutFunctions(native, layouts, functions, derived)
				});
				verify(native, layouts, start);
				continue;
			}
			functions.push(switch native.symbol {
				case "__reflect_object_copy": copy(native, layouts, functions, derived);
				case "__reflect_object_field": field(native, layouts, functions, derived);
				case "__reflect_object_set_field": setField(native, layouts, functions, derived);
				case "__reflect_object_field_count": fieldCount(native, layouts, derived);
				case "__reflect_object_field_name": fieldName(native, layouts, functions, derived);
				case "__reflect_object_delete_field": deleteField(native, layouts, functions, derived);
				default: throw new InternalError('Unknown object reflection native "${native.symbol}"');
			});
			verify(native, layouts, start);
		}
		if (dispatches.iterator().hasNext()
			&& !remaining.any(native -> native.name == IrClassTypeTests.CLASS_ID))
			remaining.push(IrClassTypeTests.CLASS_ID_NATIVE);
		return remaining;
	}

	/** The text of what a helper reads of `native`: its declaration, and the target it is made for. */
	static function nativePrint(native:IrNative, profile:TargetProfile):String
		return [
			native.name,
			native.symbol,
			[for (argument in native.arguments) IrTypeIdentity.text(argument)].join(","),
			IrTypeIdentity.text(native.result),
			profile.key()
		].join("\n");

	/** The text of everything a helper reads of `layout`. */
	static function layoutPrint(layout:ReflectedLayout):String {
		var parts = [
			layout.name,
			layout.isValue ? "value" : "object",
			layout.payload ?? "",
			layout.observable ? "observable" : ""
		];
		for (field in layout.fields)
			parts.push('field ${field.name} ${IrTypeIdentity.text(IrTypeTools.valueType(field.type))}${layout.split.exists(field.name) ? " split" : ""}${field.nonNull == true ? " non-null" : ""}${layout.optional.exists(field.name) ? " optional" : ""}${layout.elements.exists(field.name) ? " elements" : ""}');
		for (method in layout.methods)
			parts.push('method ${method.name} ${method.functionName} ${IrTypeIdentity.text(method.type)}');
		var bits = layout.observableBits;
		if (bits != null) {
			var entries = [for (fid in bits.keys()) {name: fid.name(), bit: bits.get(fid)}];
			entries.sort((a, b) -> std.Comparison.compare(a.name, b.name));
			for (entry in entries)
				parts.push('bit ${entry.name} ${entry.bit}');
		}
		return parts.join("\n");
	}

	/** The functions the helpers of `symbol` call for these layouts: the one definition of what a generated body needs (`guardObservableWrite`, `recordObservableCreation`). */
	static function expectedCallees(layouts:Array<ReflectedLayout>, symbol:String,
			?skipSplit:Map<String, Bool>):Map<String, Bool> {
		var result:Map<String, Bool> = [], access = splitAccess(symbol);
		for (layout in layouts) {
			// Guard-only HashLink setters/deleters delegate split-field writes and clears to the C runtime fallback.
			if ((skipSplit == null || !skipSplit.exists(layout.name))
				&& (layout.payload == null || access != SPLIT_COPY))
				addSplitCallees(result, layout.split, access);
			if (!layout.observable)
				continue;
			switch symbol {
				case "__reflect_copy", "__reflect_object_copy":
					result.set(StdlibNames.RECORD_OBSERVABLE_CREATION, true);
				case "__reflect_set_field", "__reflect_delete_field", "__reflect_object_set_field",
					"__reflect_object_delete_field":
					var bits = layout.observableBits;
					if (bits != null && layout.fields.any(field -> {
						var fid = compiler.core.Symbol.SymbolTable.known(field.name);
						!fid.isNone() && bits.exists(fid);
					}))
						result.set(StdlibNames.OBSERVABLE_WRITE_STATUS, true);
				default:
			}
		}
		return result;
	}

	/**
	 * Check mode: the helpers generated for one native call exactly the functions its layouts need (not one more, not one fewer), nothing but those,
	 * helpers generated with them and runtime natives, and the walk was told every one of them (`dependencies`), so none is missing at link time.
	 */
	static function checkHelpers(symbol:String, used:Array<ReflectedLayout>, generated:Array<IrFunction>,
			objects:IrObjectTable,
			observableBits:compiler.core.Symbol.SymbolMap<compiler.core.Symbol.SymbolMap<Int>>,
			?skipSplit:Map<String, Bool>):Void {
		var names:Map<String, Bool> = [for (fn in generated) fn.name => true], emitted:Map<String, Bool> = [];
		for (fn in generated) {
			var body = fn.encodedBody();
			for (row in body.rows()) {
				if (body.opcode(row) != IrOpcode.Call)
					continue;
				var target = body.symbol(row).name;
				if (names.exists(target) || target.startsWith("__")
					|| target.startsWith(OPTIONAL_PREFIX))
					continue;
				emitted.set(target, true);
			}
		}
		var expected = expectedCallees(used, symbol, skipSplit);
		for (name in expected.keys())
			if (!emitted.exists(name))
				throw new InternalError('the "$symbol" helpers should call $name for their layouts but do not');
		for (name in emitted.keys())
			if (!expected.exists(name))
				throw new InternalError('the "$symbol" helpers call $name, which their layouts do not need');
		var declared:Map<String, Bool> = [];
		for (layout in used) {
			var object = objects.get(layout.name);
			if (object != null)
				for (name in dependencies(objects, observableBits, object, [symbol], _ -> true))
					declared.set(name, true);
		}
		for (name in expected.keys())
			if (!declared.exists(name))
				throw new InternalError('the "$symbol" helpers call $name, which IrObjectReflection.dependencies did not tell the walk');
	}

	/** The name prefix of the native a layout-specific HashLink helper falls back to for any other value. */
	public static inline final OPTIONAL_PREFIX = "$" + "optional-reflect-native:";

	/** Every `IrNative.symbol` whose declaration `generate` replaces with generated code. */
	public static function helperSymbols():Array<String>
		return [
			"__reflect_field",
			"__reflect_set_field",
			"__reflect_has_field",
			"__reflect_delete_field",
			"__reflect_field_count",
			"__reflect_field_name",
			"__reflect_copy",
			"__reflect_object_copy",
			"__reflect_object_field",
			"__reflect_object_set_field",
			"__reflect_object_field_count",
			"__reflect_object_field_name",
			"__reflect_object_delete_field"
		];

	/**
	 * The helpers that join (`readSplit`) or part (`writeSplit`) the split fields of the class `object` in a helper that accesses
	 * them as `access` says (`splitAccess`): a read joins, a write parts, and a copy does both.
	 */
	static function splitFieldHelpers(objects:IrObjectTable, object:IrObject, access:Int):Array<String> {
		var split:Map<String, IrType> = [];
		for (owner in fieldOwnersOf(objects, object))
			IrNullableScalarFlow.declaredFields(owner.fields, split);
		var helpers:Map<String, Bool> = [];
		addSplitCallees(helpers, split, access);
		var names = [for (name in helpers.keys()) name];
		std.Comparison.sort(names);
		return names;
	}

	static inline final SPLIT_READ = 1;
	static inline final SPLIT_WRITE = 2;
	static inline final SPLIT_COPY = SPLIT_READ | SPLIT_WRITE;

	static function splitAccess(symbol:String):Int
		return switch symbol {
			case "__reflect_field", "__reflect_object_field": SPLIT_READ;
			case "__reflect_set_field", "__reflect_delete_field", "__reflect_object_set_field",
				"__reflect_object_delete_field": SPLIT_WRITE;
			case "__reflect_copy", "__reflect_object_copy": SPLIT_COPY;
			default: 0;
		};

	static function addSplitCallees(helpers:Map<String, Bool>, split:Map<String, IrType>, access:Int):Void {
		for (scalar in split) {
			if ((access & SPLIT_READ) != 0)
				helpers.set(IrNullableScalarFlow.fieldHelperName(true, scalar), true);
			if ((access & SPLIT_WRITE) != 0)
				helpers.set(IrNullableScalarFlow.fieldHelperName(false, scalar), true);
		}
	}

	/** The payload a value-interface box holds, or null for an object that is not one. */
	static function boxPayload(object:IrObject):Null<String>
		return object.boxedValue;

	/** `object` and the classes it extends, the root first. */
	static function baseChain(objects:IrObjectTable, object:IrObject):Array<IrObject> {
		var chain:Array<IrObject> = [object], base = object.base;
		while (base != null) {
			var owner = objects.get(base);
			if (owner == null)
				break;
			chain.unshift(owner);
			base = owner.base;
		}
		return chain;
	}

	/** The objects whose fields reflection on `object` sees: its class chain, or a box's payload. */
	static function fieldOwnersOf(objects:IrObjectTable, object:IrObject):Array<IrObject> {
		var payload = boxPayload(object);
		if (payload == null)
			return baseChain(objects, object);
		var boxed = objects.get(payload);
		return boxed == null ? [] : [boxed];
	}

	/** Whether the class, or one it extends, has the observable-state field that makes its layout observable. */
	public static function isObservableClass(objects:IrObjectTable, className:String):Bool {
		var current = objects.get(className);
		while (current != null) {
			for (field in current.fields)
				if (field.name == "$haxeonObservableState")
					return true;
			current = current.base == null ? null : objects.get(current.base);
		}
		return false;
	}

	/**
	 * The functions the helpers that replace the natives with `symbols` will call for the class `object`, for a reachability walk that runs
	 * before `generate`: copy records the creation of an observable class, and set and delete check the write status of an observable class that
	 * has field bits. A missing function is an internal error: the helper would not link, and nothing may skip the call silently.
	 */
	public static function dependencies(objects:IrObjectTable,
			observableBits:compiler.core.Symbol.SymbolMap<compiler.core.Symbol.SymbolMap<Int>>,
			object:IrObject, symbols:Array<String>,
			hasFunction:(String) -> Bool):Array<String> {
		var access = 0;
		for (symbol in symbols)
			access |= splitAccess(symbol);
		// The helpers of natives that access no field call nothing more.
		if (access == 0)
			return [];
		var needed = splitFieldHelpers(objects, object, access);
		if (isObservableClass(objects, object.name)) {
			if (symbols.contains("__reflect_copy") || symbols.contains("__reflect_object_copy"))
				needed.push(StdlibNames.RECORD_OBSERVABLE_CREATION);
			var classId = compiler.core.Symbol.SymbolTable.known(object.name);
			if (symbols.any(writesFields) && !classId.isNone() && observableBits.exists(classId))
				needed.push(StdlibNames.OBSERVABLE_WRITE_STATUS);
		}
		for (name in needed)
			if (!hasFunction(name))
				throw new InternalError('internal error: the "${symbols.join(", ")}" helpers of class "${object.name}" need $name, which is not in the program');
		return needed;
	}

	/** Whether the helper that replaces the native with `symbol` writes a field or takes its value away. */
	static function writesFields(symbol:String):Bool
		return splitAccess(symbol) == SPLIT_WRITE;

	/**
	 * Whether the program reflects over object layouts: a reflection native that reached code calls, in every build but a live HashLink one (the
	 * declared natives of every loaded module there, which walks nothing). A program that merely has `runtime.DynamicAccess` loaded, as every
	 * program with a stdlib does, does not.
	 */
	public static function usedByProgram(program:IrProgram):Bool {
		var reached = program.reachedNatives;
		if (reached == null)
			return usesObjectLayouts(program.natives);
		for (native in program.natives)
			if (isObjectLayoutNative(native)) {
				var name = native.name.removePrefix(OPTIONAL_PREFIX);
				if (reached.exists(compiler.core.Symbol.SymbolTable.intern(name)))
					return true;
			}
		return false;
	}

	/** Whether assembly will generate object-layout reflection helpers from this native surface. */
	public static function usesObjectLayouts(natives:Array<IrNative>):Bool {
		for (native in natives)
			if (isObjectLayoutNative(native))
				return true;
		return false;
	}

	/** Whether `generate` will build layout functions for this native surface and optional reached set. */
	public static function usesReachedLayouts(natives:Array<IrNative>,
			?reached:compiler.core.Symbol.SymbolMap<Bool>):Bool {
		for (native in natives)
			if (isObjectLayoutNative(native)) {
				if (reached == null)
					return true;
				var name = native.name.removePrefix(OPTIONAL_PREFIX);
				var id = SymbolTable.known(name);
				if (!id.isNone() && reached.exists(id))
					return true;
			}
		return false;
	}

	/** Whether `native` is replaced with generated object-layout reflection code (excluding literal-only stores). */
	static inline function isObjectLayoutNative(native:IrNative):Bool
		return native.name != IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD
			&& (isHashLinkReflection(native.symbol) || native.symbol.startsWith("__reflect_object_"));

	static function isHashLinkReflection(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_set_field", "__reflect_has_field", "__reflect_delete_field",
				"__reflect_field_count", "__reflect_field_name",
				"__reflect_copy": true;
			default: false;
		};

	/**
	 * Whether HashLink's runtime reflection would show some object other than as Haxe does. With `listsFields` (the natives that
	 * list or test fields), a structure's record with optional fields is one: the runtime lists every field it stores.
	 */
	static function hasSpecialFields(objects:Array<IrObject>, projectValues:Bool, guards:StoreGuards,
			listsFields:Bool):Bool {
		var values:Map<String, Bool> = [for (object in objects) if (object.isValue) object.name => true];
		for (object in objects) {
			if (object.boxedValue != null || (listsFields && object.optionalFields != null))
				return true;
			for (field in object.fields)
				if (field.name == "$haxeonObservableState" || guards.guardsObjectField(field)
					|| needsLogicalReflection(IrTypeTools.valueType(field.type), values, projectValues))
					return true;
		}
		return false;
	}

	static function needsLogicalReflection(type:IrType, values:Map<String, Bool>, projectValues:Bool):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				values.exists(name);
			case EnumTag(_): false;
			case Nullable(inner): needsLogicalReflection(inner, values, projectValues);
			case Function(arguments, result): projectValues
				&& (arguments.any(argument -> needsLogicalReflection(argument, values, true))
				|| needsLogicalReflection(result, values, true));
			default: false;
		};

	static function affectedLayouts(layouts:Array<ReflectedLayout>, objects:Array<IrObject>,
			projectValues:Bool, guards:StoreGuards, listsFields:Bool):Array<ReflectedLayout> {
		var values:Map<String, Bool> = [for (object in objects) if (object.isValue) object.name => true];
		return [for (layout in layouts) {
			var affected = layout.payload != null || layout.observable
				|| (listsFields && layout.optional.iterator().hasNext());
			for (field in layout.fields)
				if (guards.guarded(layout, field)
					|| needsLogicalReflection(IrTypeTools.valueType(field.type), values, projectValues))
					affected = true;
			if (affected) layout;
		}];
	}

	/** Whether HashLink's own store or delete does for `layout` once its fields are guarded (`StoreGuards`). */
	static function needsOnlyGuard(layout:ReflectedLayout, values:Map<String, Bool>,
			projectValues:Bool):Bool {
		// Split nullable scalar fields are handled natively by reflection.c (`reflect_split_field`), so only
		// observable, boxed-value, or value-class field layouts need full per-layout field read/write stubs.
		if (layout.payload != null || layout.observable)
			return false;
		for (field in layout.fields)
			if (needsLogicalReflection(IrTypeTools.valueType(field.type), values, projectValues))
				return false;
		return true;
	}

	/**
	 * Preserve logical fields when HashLink storage uses inline values or scalar closure ABIs. The runtime's own store and delete do
	 * for the other layouts, once a guard has thrown for what their fields do not take (`StoreGuards`): null, or an array of other
	 * elements, which the runtime cannot tell, as a field's type there does not name an array's element type.
	 */
	static function hashLinkReflection(native:IrNative, fallback:String, layouts:Array<ReflectedLayout>,
			objects:Array<IrObject>, byObjectName:IrObjectTable, projectValues:Bool,
			functions:Array<IrFunction>, derived:IrDerivedHelpers, dispatch:Null<LayoutDispatch>,
			guards:StoreGuards, guardOnly:Map<String, Bool>, guardPrints:Map<String, String>,
			classIds:Null<IrClassIdState>):IrFunction {
		var isSet = native.symbol == "__reflect_set_field";
		var values:Map<String, Bool> = [for (object in objects) if (object.isValue) object.name => true];
		// A guard takes the object only when some array's elements are known by its instance alone.
		var allGuardOnly = guards.any && layouts.length > 0, checksArrays = false, takesObject = false;
		if (guards.any)
			for (layout in layouts) {
				var only = needsOnlyGuard(layout, values, projectValues);
				if (only) {
					guardOnly.set(layout.name, true);
					if (layout.fields.any(field -> guards.checksErased(layout, field)))
						{
						checksArrays = true;
						takesObject = true;
					}
					else if (layout.fields.any(guards.checksElements))
						checksArrays = true;
				} else
					allGuardOnly = false;
			}
			else
				allGuardOnly = false;
		// For guard-only layouts, each class checks only the guarded fields it declares and chains to its nearest
		// guard-only base class's helper, turning O(depth) duplicated checks per subclass into O(own fields).
		var guardTarget = new Map<String, String>();
		var guardChain = new Map<String, {ownGuarded:Array<IrObjectField>, parent:Null<String>}>();
		if (guardOnly.iterator().hasNext()) {
			var byLayoutName = [for (layout in layouts) layout.name => layout];
			function resolveGuard(name:String):Null<String> {
				var known = guardTarget.get(name);
				if (known != null)
					return known;
				var obj = byObjectName.get(name);
				if (obj == null || !guardOnly.exists(name))
					return null;
				var parentName:Null<String> = null, parentBase:Null<String> = null, baseName = obj.base;
				while (baseName != null && parentName == null) {
					if (guardOnly.exists(baseName)) {
						parentName = resolveGuard(baseName);
						parentBase = baseName;
					}
					var baseObj = byObjectName.get(baseName);
					baseName = baseObj == null ? null : baseObj.base;
				}
				var layout = byLayoutName.get(name);
				if (layout == null)
					return parentName;
				// Collect fields declared by this class and any skipped intermediate bases (e.g. an uncreated base
				// omitted from demand-driven layouts) up to the base class whose guard helper we chain to.
				var ownNames:Map<String, Bool> = [];
				var cursor:Null<IrObject> = obj;
				while (cursor != null && cursor.name != parentBase) {
					for (field in cursor.fields)
						ownNames.set(field.name, true);
					cursor = cursor.base == null ? null : byObjectName.get(cursor.base);
				}
				var ownGuarded = [
					for (field in layout.fields)
						if (guards.guarded(layout, field) && ownNames.exists(field.name)) field
				];
				if (ownGuarded.length == 0 && parentName != null) {
					guardTarget.set(name, parentName);
					return parentName;
				}
				var targetName = layoutName(native, layout);
				guardTarget.set(name, targetName);
				guardChain.set(name, {ownGuarded: ownGuarded, parent: parentName});
				return targetName;
			}
			for (layout in layouts)
				if (guardOnly.exists(layout.name))
					resolveGuard(layout.name);
			for (name => chain in guardChain) {
				var targetFn = guardTarget.get(name);
				if (targetFn != null)
					guardPrints.set(targetFn,
						[for (field in chain.ownGuarded) field.name].join(",") + ">" + (chain.parent ?? "")
						+ (takesObject ? "\nobject" : ""));
			}
			guardPrints.set(native.name, [
				for (layout in layouts)
					guardOnly.exists(layout.name) ? guardTarget.get(layout.name) ?? "" : ""
			].join("\n") + (checksArrays ? "\narrays" : "") + (takesObject ? "\nobject" : ""));
		}
		var emittedGuards = new Map<String, Bool>(), jobs:Array<IrDerivedHelpers.IrDerivedJob> = [];
		for (layout in layouts) {
			if (guardOnly.exists(layout.name)) {
				var info = guardChain.get(layout.name);
				if (info == null)
					continue;
				var targetFn = guardTarget.get(layout.name);
				if (targetFn == null || emittedGuards.exists(targetFn))
					continue;
				final guardInfo = info;
				final guardFn = targetFn;
				emittedGuards.set(guardFn, true);
				jobs.push({name: guardFn, make: reader -> {
					reader.read(NATIVE, native.name);
					reader.read(LAYOUT, layout.name);
					reader.read(GUARDS, guardFn);
					var inner = new IrBuilder(),
						object = takesObject ? inner.argument("object", Dyn) : null,
						fieldName = inner.argument("field", Bytes),
						value = isSet ? inner.argument("value", Dyn) : null;
					for (field in guardInfo.ownGuarded) {
						var matched = inner.createBlock(), next = inner.createBlock();
						inner.branch(inner.call("__string_equal", [fieldName, inner.constString(field.name)], Bool),
							matched, next);
						inner.select(matched);
						if (value == null)
							throwNonNullDelete(inner, layout.name, field.name);
						else {
							if (field.nonNull == true)
								guardNonNullWrite(inner, layout.name, field.name, value);
							// The cast throws for an array of other elements, and gives an array whose storage is still open the field's.
							if (object != null && guards.checksErased(layout, field))
								checkErased(inner, layout, inner.safeCast(object, Obj(SymbolTable.intern(layout.name))),
									field, value);
							else if (guards.checksElements(field))
								inner.safeCast(value, IrTypeTools.valueType(field.type));
							inner.returnVoid();
						}
						inner.select(next);
					}
					var parentFn = guardInfo.parent;
					if (parentFn != null)
						inner.call(parentFn,
							(object == null ? [] : [object]).concat(value == null ? [fieldName] : [fieldName, value]),
							Void);
					inner.returnVoid();
					inner.finish(guardFn, Void, Ordinary);
				}
				});
				continue;
			}
			var parameters = [for (index in 1...native.arguments.length)
				{
					name: 'argument$index', type: native.arguments[index]
				}];
			var body:(IrBuilder, ReflectedLayout, IrValue, Array<IrValue>) -> Void = switch native.symbol {
				case "__reflect_field": fieldBody;
				case "__reflect_field_count": (inner, entry, _,
					_) -> inner.returnValue(inner.constInt(entry.fields.length));
				case "__reflect_field_name": fieldNameBody;
				case "__reflect_delete_field": deleteFieldBody;
				case "__reflect_copy": (inner, entry, source, _) -> {
						var result = entry.isValue ? inner.valueInit(entry.name) : inner.newObject(entry.name);
						if (entry.observable)
							recordObservableCreation(inner, result);
						if (entry.payload != null)
							inner.fieldSet(result, IrValueInterfaceBoxes.PAYLOAD,
								inner.fieldGet(source, IrValueInterfaceBoxes.PAYLOAD,
								Obj(SymbolTable.intern(entry.payload))));
						else
							for (field in entry.fields)
								writeField(inner, entry, result, field, readField(inner, entry, source, field));
						copyElements(inner, entry, source, result);
						inner.returnValue(inner.toDyn(result));
					};
				case "__reflect_has_field": (inner, entry, target, args) -> {
						forEachField(inner, args[0], entry, field -> {
							var isAbsent = absent(inner, entry, logicalObject(inner, entry, target), field);
							inner.returnValue(isAbsent == null ? inner.constBool(true) : inner.equal(isAbsent,
								inner.constBool(false)));
						});
						inner.returnValue(inner.constBool(false));
					};
				case "__reflect_set_field": (inner, entry, target, args) -> {
						forEachField(inner, args[0], entry, field -> {
							guardObservableWrite(inner, entry, target, field.name);
							if (field.nonNull == true)
								guardNonNullWrite(inner, entry.name, field.name, args[1]);
							var object = logicalObject(inner, entry, target);
							writeField(inner, entry, object, field,
								storedValue(inner, entry, object, field, args[1], guards.checksErased(entry, field)));
							inner.returnValue(inner.constVoid());
						});
						inner.returnValue(inner.call(fallback, [inner.toDyn(target)].concat(args), Void));
					};
				default: throw new InternalError('Unsupported HashLink reflection native "${native.symbol}"');
			};
			jobs.push(layoutJob(native, layout, native.result, parameters, body));
		}
		for (fn in derived.makeAll(jobs))
			functions.push(fn);
		return derived.make(native.name, reader -> {
			reader.read(NATIVE, native.name);
			reader.read(LAYOUTS, native.name);
			reader.read(GUARDS, native.name);
			var builder = new IrBuilder(),
				object = builder.argument("object", Dyn),
				arguments = [
					for (index in 1...native.arguments.length)
						builder.argument('argument$index', native.arguments[index])
				];
			// A store needs its guard only for a value that some guarded field does not take: null, or an array where one checks its
			// elements. Goes on in a block of its own for one, and to `other` for any other value.
			function branchGuarded(other:IrBlockId):Void {
				var guarded = builder.createBlock(),
					notNull = checksArrays ? builder.createBlock() : other;
				builder.branch(builder.equal(arguments[1], builder.constNull(Dyn)), guarded, notNull);
				if (checksArrays) {
					builder.select(notNull);
					builder.branch(builder.call("__std_is_of_type", [arguments[1], builder.typeValue(Array(Dyn))],
						Bool),
						guarded, other);
				}
				builder.select(guarded);
			}
			function callGuard(layout:ReflectedLayout):Void {
				var targetFn = guardTarget.get(layout.name);
				if (targetFn != null)
					builder.call(targetFn, takesObject ? [object].concat(arguments) : arguments, Void);
			}
			if (allGuardOnly && isSet) {
				var fastFallback = builder.createBlock();
				branchGuarded(fastFallback);
				var guarded = builder.currentBlock();
				builder.select(fastFallback);
				builder.returnValue(builder.call(fallback, [object].concat(arguments), native.result));
				builder.select(guarded);
			}
			var splitGuardDispatch = !allGuardOnly && isSet
				&& guardOnly.iterator().hasNext();
			var specialLayouts:Array<ReflectedLayout> = [], guardLayouts:Array<ReflectedLayout> = [];
			if (splitGuardDispatch) {
				for (layout in layouts)
					if (guardOnly.exists(layout.name))
						guardLayouts.push(layout);
					else
						specialLayouts.push(layout);
				splitGuardDispatch = specialLayouts.length > 0 && guardLayouts.length > 0;
			}
			var fallbackBlock:Null<IrBlockId> = null;
			function sharedFallback():IrBlockId {
				var existing = fallbackBlock;
				if (existing != null)
					return existing;
				var created = builder.createBlock();
				fallbackBlock = created;
				return created;
			}
			if (splitGuardDispatch) {
				final resolvedClassIds = classIds;
				var specialDispatch = resolvedClassIds == null ? null : dispatchOf(specialLayouts, resolvedClassIds,
					objects, byObjectName);
				forEachLayout(builder, object, specialLayouts, specialDispatch,
					(layout,
					typed) -> builder.returnValue(builder.call(layoutName(native, layout), [typed].concat(arguments),
					native.result)));
				// Test the value once for all guard-only layouts instead of repeating the branch in every dispatch arm.
				branchGuarded(sharedFallback());
				var guardDispatch = resolvedClassIds == null ? null : dispatchOf(guardLayouts, resolvedClassIds,
					objects, byObjectName);
				forEachLayout(builder, object, guardLayouts, guardDispatch, (layout, _) -> {
					callGuard(layout);
					builder.jump(sharedFallback());
				}, _ -> false);
			} else {
				forEachLayout(builder, object, layouts, dispatch, (layout, typed) -> {
					if (guardOnly.exists(layout.name)) {
						if (!allGuardOnly && isSet)
							branchGuarded(sharedFallback());
						callGuard(layout);
						builder.jump(sharedFallback());
					} else
						builder.returnValue(builder.call(layoutName(native, layout), [typed].concat(arguments),
							native.result));
				}, layout -> !guardOnly.exists(layout.name));
			}
			var tail = fallbackBlock;
			if (tail != null) {
				builder.jump(tail);
				builder.select(tail);
			}
			builder.returnValue(builder.call(fallback, [object].concat(arguments), native.result));
			builder.finish(native.name, native.result, Ordinary);
		});
	}

	/** Reflectable layouts with inherited fields first, ordered so subclasses are tested before their bases. */
	static function layoutsOf(facts:ProgramFacts, objects:Array<IrObject>, reflectable:Array<String>,
			functions:Array<IrFunction>, byLayoutName:Map<String, ReflectedLayout>):Array<ReflectedLayout> {
		var functionsByName = new IrFunctionIndex("object-reflection", functions);
		var byName = IrObjectTable.ofIndex(IrProgramIndex.ofTables(objects)),
			result:Array<{layout:ReflectedLayout, depth:Int}> = [];
		for (name in reflectable) {
			var object = byName.get(name);
			if (object == null)
				continue;
			var payload = boxPayload(object), chain = baseChain(byName, object);
			var fields:Array<IrObjectField> = [];
			// Observable by the one definition the walk uses too (`isObservableClass`): the class or one it extends, or a box's payload.
			var observable = isObservableClass(byName, payload == null ? name : payload);
			var fieldOwners = fieldOwnersOf(byName, object);
			var split:Map<String, IrType> = [],
				optional:Map<String, Bool> = [],
				elements:Map<String, String> = [];
			for (owner in fieldOwners) {
				var optionalNames = owner.optionalFields ?? [];
				for (field in IrNullableScalarFlow.declaredFields(owner.fields, split))
					if (field.name.startsWith(ProgramFacts.ELEMENTS_PREFIX))
						elements.set(field.name.removePrefix(ProgramFacts.ELEMENTS_PREFIX), field.name);
					else if (field.name != "$haxeonObservableState") {
						fields.push(field);
						if (optionalNames.indexOf(field.name) >= 0
							&& (split.exists(field.name) || holdsNull(IrTypeTools.valueType(field.type), byName)))
							optional.set(field.name, true);
					}
			}
			var methods:Map<String, {name:String, functionName:String, type:IrType}> = [];
			for (owner in chain)
				for (method in owner.methods) {
					if (compiler.ir.gen.IrMethodReferences.isDynamicSlot(method.name))
						continue;
					var fn = functionsByName.getSymbol(method.functionName);
					if (fn != null && fn.arguments.length > 0)
						methods.set(method.name,
							{
								name: method.name,
								functionName: method.functionName.name,
								type: Function([for (a in fn.arguments.slice(1)) a.type], fn.result)
							});
				}
			var sortedMethods = [for (method in methods) method];
			sortedMethods.sort((a, b) -> std.Comparison.compare(a.name, b.name));
			result.push({layout: {name: name,
				isValue: object.isValue,
				fields: fields,
				elements: elements,
				split: split,
				optional: optional,
				methods: sortedMethods,
				payload: payload,
				observable: observable,
				observableBits: {var cid = compiler.core.Symbol.SymbolTable.known(name);
			cid.isNone() ? null : facts.observableFieldBitsById.get(cid);
			}},
				depth: chain.length});
		}
		result.sort((left, right) -> right.depth - left.depth);
		for (entry in result)
			byLayoutName.set(entry.layout.name, entry.layout);
		return [for (entry in result) entry.layout];
	}

	static function copy(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers):IrFunction
		return perLayout(native, layouts, functions, derived, Dyn, [], (builder, layout, typed, _) -> {
			var result = layout.isValue ? builder.valueInit(layout.name) : builder.newObject(layout.name);
			if (layout.observable)
				recordObservableCreation(builder, result);
			if (layout.payload != null)
				builder.fieldSet(result, IrValueInterfaceBoxes.PAYLOAD,
					builder.fieldGet(typed, IrValueInterfaceBoxes.PAYLOAD, Obj(SymbolTable.intern(layout.payload))));
			else
				for (field in layout.fields)
					writeField(builder, layout, result, field, readField(builder, layout, typed, field));
			copyElements(builder, layout, typed, result);
			builder.returnValue(builder.toDyn(result));
		}, builder -> builder.constNull(Dyn));

	static function recordObservableCreation(builder:IrBuilder, object:IrValue):Void
		builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION, [builder.toDyn(object)], Void);

	static function field(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers):IrFunction
		return perLayout(native, layouts, functions, derived, Dyn, [{name: "field", type: Bytes}], fieldBody,
			builder -> builder.constNull(Dyn));

	static function fieldBody(builder:IrBuilder, layout:ReflectedLayout, typed:IrValue, arguments:Array<IrValue>):Void {
		forEachField(builder, arguments[0], layout,
			field -> builder.returnValue(boxField(builder, field, readField(builder, layout, logicalObject(builder,
			layout, typed), field))));
		for (method in layout.methods) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call("__string_equal", [arguments[0], builder.constString(method.name)], Bool),
				matched, next);
			builder.select(matched);
			builder.returnValue(builder.toDyn(builder.instanceClosure(method.functionName, typed, method.type)));
			builder.select(next);
		}
		builder.returnValue(builder.constNull(Dyn));
	}

	static function setField(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers):IrFunction
		return perLayout(native, layouts, functions, derived, Bool, [
			{name: "field", type: Bytes},
			{name: "value", type: Dyn}
		],
			setFieldBody,
			builder -> builder.constBool(false));

	static function setFieldBody(builder:IrBuilder, layout:ReflectedLayout, typed:IrValue,
			arguments:Array<IrValue>):Void {
		var value = arguments[1];
		forEachField(builder, arguments[0], layout, field -> {
			guardObservableWrite(builder, layout, typed, field.name);
			if (field.nonNull == true)
				guardNonNullWrite(builder, layout.name, field.name, value);
			var object = logicalObject(builder, layout, typed);
			writeField(builder, layout, object, field,
				storedValue(builder, layout, object, field, value, layout.elements.exists(field.name)));
			builder.returnValue(builder.constBool(true));
		});
		builder.returnValue(builder.constBool(false));
	}

	/** The Dynamic `value` as `field` of `object` takes it, its elements checked against the instance's (`checkErased`) with `erased`. */
	static function storedValue(builder:IrBuilder, layout:ReflectedLayout, object:IrValue, field:IrObjectField,
			value:IrValue, erased:Bool):IrValue {
		var type = IrTypeTools.valueType(field.type);
		if (type.match(Dyn))
			return value;
		if (!erased)
			return builder.safeCast(value, type);
		var inputs:Array<IrPhiInput> = [];
		checkErased(builder, layout, object, field, value, checked -> {
			var stored = builder.safeCast(checked == null ? value : builder.toDyn(checked), type);
			inputs.push({block: builder.currentBlock().id, value: stored});
		});
		return builder.phi(type, inputs);
	}

	/**
	 * Fails unless the Dynamic `value` can be the array field `field` of `object`, whose element type is the one the instance was made
	 * with. An array whose storage is still open gets the element type, as from a cast. `accepted` goes on with the checked array,
	 * or with null for an instance that does not say what its elements are (`ProgramFacts.elementsField`) and takes any array.
	 */
	static function checkErased(builder:IrBuilder, layout:ReflectedLayout, object:IrValue, field:IrObjectField,
			value:IrValue, ?accepted:(Null<IrValue>) -> Void):Void {
		var hidden = layout.elements.get(field.name);
		if (hidden == null)
			throw new InternalError('"${layout.name}.${field.name}" has no element type to check');
		var element = builder.fieldGet(object, hidden, TypeRef),
			known = builder.createBlock(),
			unknown = builder.createBlock(),
			done = builder.createBlock();
		builder.branch(builder.equal(element, builder.constNull(TypeRef)), unknown, known);
		builder.select(known);
		var checked = builder.call("__array_check_cast", [builder.safeCast(value, Array(Dyn)), element], Array(Dyn));
		if (accepted != null)
			accepted(checked);
		builder.jump(done);
		builder.select(unknown);
		if (accepted != null)
			accepted(null);
		builder.jump(done);
		builder.select(done);
	}

	/** Makes `copy` hold arrays of the elements `source`, of the same layout, does. */
	static function copyElements(builder:IrBuilder, layout:ReflectedLayout, source:IrValue, copy:IrValue):Void
		for (field in layout.fields) {
			var hidden = layout.elements.get(field.name);
			if (hidden != null)
				builder.fieldSet(copy, hidden, builder.fieldGet(source, hidden, TypeRef));
		}

	static function fieldCount(native:IrNative, layouts:Array<ReflectedLayout>, derived:IrDerivedHelpers):IrFunction
		return derived.make(native.name, reader -> {
			reader.read(NATIVE, native.name);
			reader.read(LAYOUTS, native.name);
			for (layout in layouts)
				reader.read(LAYOUT, layout.name);
			var builder = new IrBuilder(),
				object = builder.argument("object", Dyn);
			forEachLayout(builder, object, layouts, null,
				(layout, _) -> builder.returnValue(builder.constInt(layout.fields.length)));
			builder.returnValue(builder.constInt(0));
			builder.finish(native.name, I32, Ordinary);
		});

	static function deleteField(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers):IrFunction
		return perLayout(native, layouts, functions, derived, Bool, [{name: "field", type: Bytes}], deleteFieldBody,
			builder -> builder.constBool(false));

	/** A fixed layout cannot lose a field, so deleting one resets it to what a deleted field reads as: null, or zero for numbers. */
	static function deleteFieldBody(builder:IrBuilder, layout:ReflectedLayout, typed:IrValue,
			arguments:Array<IrValue>):Void {
		forEachField(builder, arguments[0], layout, field -> {
			guardObservableWrite(builder, layout, typed, field.name);
			if (field.nonNull == true) {
				throwNonNullDelete(builder, layout.name, field.name);
			} else {
				writeField(builder, layout, logicalObject(builder, layout, typed), field,
					IrInstructions.zero(builder, field.type));
				builder.returnValue(builder.constBool(true));
			}
		});
		builder.returnValue(builder.constBool(false));
	}

	static function throwNonNullDelete(builder:IrBuilder, owner:String, field:String):Void
		builder.throwValue(builder.toDyn(builder.constString('Cannot delete non-nullable field "$owner.$field"')));

	static function guardNonNullWrite(builder:IrBuilder, owner:String, field:String, value:IrValue):Void {
		var allowed = builder.createBlock(), denied = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(Dyn)), denied, allowed);
		builder.select(denied);
		builder.throwValue(builder.toDyn(builder.constString('Cannot set null on non-nullable field "$owner.$field"')));
		builder.select(allowed);
	}

	static function guardObservableWrite(builder:IrBuilder, layout:ReflectedLayout, object:IrValue, field:String):Void {
		if (!layout.observable)
			return;
		var bits = layout.observableBits;
		var fid = bits == null ? compiler.core.Symbol.SymbolId.NONE : compiler.core.Symbol.SymbolTable.known(field);
		var bit = bits == null || fid.isNone() ? null : bits.get(fid);
		if (bit == null)
			return;
		var source = builder.fieldGet(object, "$haxeonObservableState",
			Obj(SymbolTable.intern(StdlibNames.OBSERVABLE_SOURCE)));
		var status = builder.call(StdlibNames.OBSERVABLE_WRITE_STATUS, [
			source,
			builder.constInt(bit),
			builder.toDyn(object)
		], I32);
		var allowed = builder.createBlock(), denied = builder.createBlock();
		builder.branch(builder.equal(status, builder.constInt(0)), allowed, denied);
		builder.select(denied);
		builder.throwValue(builder.toDyn(builder.constString('Cannot write Observable field $field during tracking or from a non-owner thread')));
		builder.select(allowed);
	}

	/** A read of the declared field `field` of `object`, from its flag and payload when it is stored split. */
	static function readField(builder:IrBuilder, layout:ReflectedLayout, object:IrValue, field:IrObjectField):IrValue {
		var scalar = layout.split.get(field.name);
		if (scalar == null)
			return builder.fieldGet(object, field.name, IrTypeTools.valueType(field.type));
		return IrNullableScalarFlow.readSplit(builder, object, field.name, scalar);
	}

	/**
	 * `value`, read from `field`, as a Dynamic: an integer field stored at a width of its own boxes at that width (ADR 0024,
	 * decision 5), as HashLink's runtime boxes one.
	 */
	static function boxField(builder:IrBuilder, field:IrObjectField, value:IrValue):IrValue {
		var storage = IrFieldStorage.scalar(field.type, field.nativeLayout),
			width = (storage == null
				|| !IrTypeTools.valueType(field.type).match(I32 | I64))
				? null : IrTypeTools.integerStorage(storage.size,
				storage.signed);
		return width == null ? builder.toDyn(value) : IrInstructions.toDynSized(builder, value, width);
	}

	/** A store into the declared field `field` of `object`, into its flag and payload when it is stored split. */
	static function writeField(builder:IrBuilder, layout:ReflectedLayout, object:IrValue, field:IrObjectField,
			value:IrValue):Void {
		var scalar = layout.split.get(field.name);
		if (scalar == null)
			builder.fieldSet(object, field.name, value);
		else
			IrNullableScalarFlow.writeSplit(builder, object, field.name, scalar, value);
	}

	static function logicalObject(builder:IrBuilder, layout:ReflectedLayout, typed:IrValue):IrValue
		return layout.payload == null ? typed : builder.fieldGet(typed, IrValueInterfaceBoxes.PAYLOAD,
			Obj(SymbolTable.intern(layout.payload)));

	static function fieldName(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers):IrFunction
		return perLayout(native, layouts, functions, derived, Bytes, [{name: "index", type: I32}], fieldNameBody,
			builder -> builder.constNull(Bytes));

	/** The name of the field at `index`, or null for an optional field that holds null, which `Reflect.fields` then leaves out. */
	static function fieldNameBody(builder:IrBuilder, layout:ReflectedLayout, typed:IrValue,
			arguments:Array<IrValue>):Void {
		for (position in 0...layout.fields.length) {
			var field = layout.fields[position], matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.equal(arguments[0], builder.constInt(position)), matched, next);
			builder.select(matched);
			var isAbsent = absent(builder, layout, logicalObject(builder, layout, typed), field);
			if (isAbsent != null) {
				var hidden = builder.createBlock(), shown = builder.createBlock();
				builder.branch(isAbsent, hidden, shown);
				builder.select(hidden);
				builder.returnValue(builder.constNull(Bytes));
				builder.select(shown);
			}
			builder.returnValue(builder.constString(field.name));
			builder.select(next);
		}
		builder.returnValue(builder.constNull(Bytes));
	}

	/**
	 * Whether `field` of `object` is an optional field of a structure's record that holds null, which reflection and printing
	 * treat as absent, as Haxe treats an optional field never written; null for a field that is never absent. A split field is
	 * absent when its flag is clear.
	 */
	static function absent(builder:IrBuilder, layout:ReflectedLayout, object:IrValue,
			field:IrObjectField):Null<IrValue> {
		if (!layout.optional.exists(field.name))
			return null;
		if (layout.split.exists(field.name))
			return builder.equal(builder.fieldGet(object, IrInlineValueLayout.fieldSlot(field.name, true), Bool),
				builder.constBool(false));
		var type = IrTypeTools.valueType(field.type);
		return builder.equal(builder.fieldGet(object, field.name, type), builder.constNull(type));
	}

	/**
	 * Whether a field stored as `type` can hold null: a reference or a payload-free enum's tag (whose zero is null), not a scalar
	 * or a value stored inline.
	 */
	static function holdsNull(type:IrType, objects:IrObjectTable):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.get(name);
				object == null || !object.isValue;
			case Nullable(_), Dyn, SharedRef, Bytes, Structure(_), Virtual(_), Function(_, _), Array(_), Iterator(_),
				Enum(_), EnumTag(_): true;
			default: false;
		};

	/** One function per layout for a native the backend dispatches itself; returns their names, in layout order. */
	static function tableLayoutFunctions(native:IrNative, layouts:Array<ReflectedLayout>,
			functions:Array<IrFunction>, derived:IrDerivedHelpers):Array<String> {
		var result:IrType,
			parameters:Array<{name:String, type:IrType}>,
			body:(IrBuilder, ReflectedLayout, IrValue, Array<IrValue>) -> Void;
		switch native.symbol {
			case "__reflect_object_field":
				result = Dyn;
				parameters = [{name: "field", type: Bytes}];
				body = fieldBody;
			case "__reflect_object_set_field":
				result = Bool;
				parameters = [{name: "field", type: Bytes}, {name: "value", type: Dyn}];
				body = setFieldBody;
			case "__reflect_object_field_count":
				result = I32;
				parameters = [];
				body = (builder, layout, _, _) -> builder.returnValue(builder.constInt(layout.fields.length));
			case "__reflect_object_field_name":
				result = Bytes;
				parameters = [{name: "index", type: I32}];
				body = fieldNameBody;
			case "__reflect_object_delete_field":
				result = Bool;
				parameters = [{name: "field", type: Bytes}];
				body = deleteFieldBody;
			default:
				throw new InternalError('Unknown object reflection native "${native.symbol}"');
		}
		return [
			for (layout in layouts)
				layoutFunction(native, layout, functions, result, parameters, body, derived, true)
		];
	}

	/**
	 * With `dynamicReceiver` the function takes the object as Dynamic and casts it itself, so every layout's function has one
	 * signature and a backend can call any of them through a single function type.
	 */
	static function layoutFunction(native:IrNative, layout:ReflectedLayout, functions:Array<IrFunction>,
			result:IrType,
			parameters:Array<{
				name:String,
				type:IrType
			}>, @:escaping body:(IrBuilder, ReflectedLayout, IrValue, Array<IrValue>) -> Void, derived:IrDerivedHelpers,
			dynamicReceiver:Bool = false):String {
		var job = layoutJob(native, layout, result, parameters, body, dynamicReceiver);
		functions.push(derived.make(job.name, job.make));
		return job.name;
	}

	/** `layoutFunction`'s function, to be made. */
	static function layoutJob(native:IrNative, layout:ReflectedLayout, result:IrType, parameters:Array<{
		name:String,
		type:IrType
	}>, @:escaping body:(IrBuilder, ReflectedLayout, IrValue, Array<IrValue>) -> Void,
			dynamicReceiver:Bool = false):IrDerivedHelpers.IrDerivedJob {
		var name = layoutName(native, layout);
		return {name: name, make: reader -> {
			reader.read(NATIVE, native.name);
			reader.read(LAYOUT, layout.name);
			var layoutBuilder = new IrBuilder(),
				dynamicObject = layoutBuilder.argument("object",
					dynamicReceiver ? Dyn : Obj(SymbolTable.intern(layout.name))),
				layoutObject = dynamicReceiver ? layoutBuilder.safeCast(dynamicObject,
					Obj(SymbolTable.intern(layout.name))) : dynamicObject;
			body(layoutBuilder, layout, layoutObject, [
				for (parameter in parameters)
					layoutBuilder.argument(parameter.name, parameter.type)
			]);
			layoutBuilder.finish(name, result, Ordinary);
		}
		};
	}

	/** The name of `native`'s function for `layout`. */
	static inline function layoutName(native:IrNative, layout:ReflectedLayout):String
		return '${native.name}.${layout.name}';

	/**
	 * A native that dispatches on the value's layout to one generated function per layout, which `body` fills
	 * with the typed object and the remaining arguments. Each function's size and locals then grow with one
	 * layout's fields rather than every reflectable field in the program.
	 */
	static function perLayout(native:IrNative, layouts:Array<ReflectedLayout>, functions:Array<IrFunction>,
			derived:IrDerivedHelpers, result:IrType,
			parameters:Array<{
				name:String,
				type:IrType
			}>, @:escaping body:(IrBuilder, ReflectedLayout, IrValue, Array<IrValue>) -> Void,
			fallback:(IrBuilder) -> IrValue):IrFunction {
		for (layout in layouts)
			layoutFunction(native, layout, functions, result, parameters, body, derived);
		return derived.make(native.name, reader -> {
			reader.read(NATIVE, native.name);
			reader.read(LAYOUTS, native.name);
			var builder = new IrBuilder(),
				object = builder.argument("object", Dyn),
				arguments = [for (parameter in parameters) builder.argument(parameter.name, parameter.type)];
			forEachLayout(builder, object, layouts, null,
				(layout,
				typed) -> builder.returnValue(builder.call(layoutName(native, layout), [typed].concat(arguments),
				result)));
			builder.returnValue(fallback(builder));
			builder.finish(native.name, result, Ordinary);
		});
	}

	/** Runs `body` on the value cast to the first matching layout; `body` must terminate its block. */
	static function forEachLayout(builder:IrBuilder, object:IrValue, layouts:Array<ReflectedLayout>,
			dispatch:Null<LayoutDispatch>, body:(ReflectedLayout, IrValue) -> Void,
			?needsCast:(ReflectedLayout) -> Bool):Void {
		function take(layout:ReflectedLayout):Void {
			var checkCast = needsCast;
			body(layout, checkCast == null || checkCast(layout)
				? builder.safeCast(object, Obj(SymbolTable.intern(layout.name))) : object);
		}
		function test(condition:IrValue, layout:ReflectedLayout):Void {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(condition, matched, next);
			builder.select(matched);
			take(layout);
			builder.select(next);
		}
		function isOf(layout:ReflectedLayout):IrValue
			return builder.call("__std_is_of_type", [object, builder.typeValue(Obj(SymbolTable.intern(layout.name)))],
				Bool);
		if (dispatch == null) {
			for (layout in layouts)
				test(isOf(layout), layout);
			return;
		}
		var runs = dispatch.runs,
			id = builder.call(IrClassTypeTests.CLASS_ID, [object], I32),
			numbered = builder.createBlock(),
			unnumbered = builder.createBlock(),
			none = builder.createBlock();
		builder.branch(builder.less(id, builder.constInt(0)), unnumbered, numbered);
		builder.select(unnumbered);
		for (entry in dispatch.exact)
			test(builder.exactTypeTest(object, Obj(SymbolTable.intern(entry.name))), layouts[entry.layout]);
		for (index in dispatch.tested)
			test(isOf(layouts[index]), layouts[index]);
		builder.jump(none);
		builder.select(numbered);
		function search(low:Int, high:Int):Void {
			if (high - low == 1) {
				var run = runs[low], inside = builder.createBlock();
				if (run.end == run.first + 1) {
					builder.branch(builder.equal(id, builder.constInt(run.first)), inside, none);
				} else {
					var from = builder.createBlock();
					builder.branch(builder.less(id, builder.constInt(run.first)), none, from);
					builder.select(from);
					builder.branch(builder.less(id, builder.constInt(run.end)), inside, none);
				}
				builder.select(inside);
				take(layouts[run.layout]);
				return;
			}
			var middle = (low + high) >> 1, left = builder.createBlock(), right = builder.createBlock();
			builder.branch(builder.less(id, builder.constInt(runs[middle].first)), left, right);
			builder.select(left);
			search(low, middle);
			builder.select(right);
			search(middle, high);
		}
		if (runs.length == 0)
			builder.jump(none);
		else
			search(0, runs.length);
		builder.select(none);
	}

	/**
	 * The class id dispatch of `layouts` (most derived first, as `layoutsOf` orders them): each layout's class takes the ids of its
	 * subtree, painted bases first so that a subclass's own layout wins over its base's; a class without an id is tested exactly, with
	 * the layout of its nearest class that has one; a layout that is no class keeps the runtime's test.
	 */
	static function dispatchOf(layouts:Array<ReflectedLayout>, classIds:IrClassIdState, objects:Array<IrObject>,
			byObjectName:IrObjectTable):LayoutDispatch {
		var subtrees = classIds.subtrees;
		if (subtrees == null)
			throw new InternalError("A class id dispatch needs the ids of a numbered tree");
		var owners = [for (_ in 0...classIds.next) -1],
			byName:Map<String, Int> = [],
			tested:Array<Int> = [],
			index = layouts.length;
		while (index-- > 0) {
			var layout = layouts[index], range = layout.isValue ? null : subtrees.get(layout.name);
			if (range == null) {
				tested.unshift(index);
				continue;
			}
			byName.set(layout.name, index);
			for (id in range.first...range.end)
				owners[id] = index;
		}
		var runs:Array<{first:Int, end:Int, layout:Int}> = [], id = 0;
		while (id < owners.length) {
			var owner = owners[id], end = id + 1;
			while (end < owners.length && owners[end] == owner)
				end++;
			if (owner >= 0)
				runs.push({first: id, end: end, layout: owner});
			id = end;
		}
		var exact:Array<{name:String, layout:Int}> = [];
		for (object in objects)
			if (!object.isValue && !classIds.ids.exists(object.name)) {
				var current:Null<IrObject> = object, layout:Null<Int> = null;
				while (current != null && layout == null) {
					layout = byName.get(current.name);
					var base = current.base;
					current = base == null ? null : byObjectName.get(base);
				}
				if (layout != null)
					exact.push({name: object.name, layout: layout});
			}
		exact.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return {runs: runs, exact: exact, tested: tested};
	}

	/** The text of a dispatch, which the helpers made from it read (`LAYOUTS`). */
	static function dispatchPrint(dispatch:LayoutDispatch):String
		return [for (run in dispatch.runs) '${run.first}-${run.end}=${run.layout}'].join(",") + ";"
			+ [for (entry in dispatch.exact) entry.name + "=" + entry.layout].join(",") + ";"
			+ dispatch.tested.join(",");

	/** Runs `body` for the field named `fieldName`; `body` must terminate its block. */
	static function forEachField(builder:IrBuilder, fieldName:IrValue, layout:ReflectedLayout,
			body:(IrObjectField) -> Void):Void
		for (field in layout.fields) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call("__string_equal", [fieldName, builder.constString(field.name)], Bool), matched,
				next);
			builder.select(matched);
			body(field);
			builder.select(next);
		}
}
