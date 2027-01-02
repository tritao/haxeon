package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.objects.IrTypeHashDispatch;
import compiler.ir.pipeline.IrDerivedHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;

/**
 * Reifies a value only at conversion to a runtime interface. Per function (`IrFunctionPass`): the rewrite reads what the program
 * declares of each object and interface its conversions name (`OBJECT`, `INTERFACE`) and asks for the boxes, unboxes, type tests,
 * casts and the type-id helper it calls; the box objects the helpers need are returned (`made`), not added to the objects given.
 * The helpers are derived (`IrDerivedHelpers`): a box's methods read what the box is made of (`BOX_PLAN`), an interface cast the
 * values it tests (`CAST_PLAN`), the type-id helper the boxes it classifies (`TYPE_IDS`), an unbox or a type test whether its
 * value has a box (`BOXED`). A struct the entry's walk never creates (`createdClasses`) gets no box: it has no instances, and
 * its methods may be pruned or never typed.
 */
class IrValueInterfaceBoxes extends IrFunctionPass {
	public static inline final BOX_PREFIX = "$value-interface-box:";
	public static inline final UNBOX_PREFIX = "$value-interface-unbox:";

	/**
	 * The box's one field, the struct it holds: a name no source declares, so a struct method of any name (`value()`) is
	 * the box's method, not shadowed by its field.
	 */
	public static inline final PAYLOAD = "$value";
	static inline final TYPE_ID = "$value-interface-object-type-id";

	/** The fact of an object name: 0 when it is no value object, 1 a value object, 2 one that implements interfaces. */
	static inline final OBJECT = 0;

	/** The fact of an interface name: 1 when the program declares it. */
	static inline final INTERFACE = 1;

	// What the derived helpers read (`IrDerivedHelpers`), numbered apart from the rewrite's facts, which share the stage's name.

	/** The text of a box's methods (`boxPlan`), by value name. */
	static inline final BOX_PLAN = 10;

	/** The values an interface cast tests, by interface name. */
	static inline final CAST_PLAN = 11;

	/** The values whose boxes the type-id helper classifies. */
	static inline final TYPE_IDS = 12;

	/** Whether a value has a box, by value name: what its unbox and type tests check for. */
	static inline final BOXED = 13;

	// Helper kinds (`request`).
	static inline final BOX = 0;
	static inline final UNBOX = 1;
	static inline final TEST_INSTANCE = 2;
	static inline final TEST_EXACT = 3;
	static inline final CAST = 4;
	static inline final OBJECT_TYPE_ID = 5;

	final objects:Array<IrObject>;
	final interfacesList:Array<IrInterface>;
	final existingFunctions:Null<Array<IrFunction>>;
	/** The declarations' maps (`IrProgramIndex`), which nothing here writes. */
	final objectMap:IrObjectTable;
	final interfaceMap:Map<String, IrInterface>;
	var functionMap:Null<IrFunctionIndex> = null;
	final boxes:Map<String, String> = [];
	final unboxes:Map<String, String> = [];
	final typeTests:Map<String, String> = [];
	final wraps:Map<String, BoxWrap> = [];
	final interfaceCasts:Map<String, String> = [];
	final generated:Array<IrFunction> = [];
	var needsTypeId = false;
	final derived:IrDerivedHelpers;

	/** By value name, what its box's methods are made of (`boxPlan`); by interface name, the values its cast tests. */
	final boxPlans:Map<String, Array<BoxMethod>> = [];

	final castPlans:Map<String, Array<String>> = [];

	/** Whether each value an unbox or type test was made for has a box (`BOXED`). */
	final boxedValues:Map<String, Bool> = [];

	/** The box objects this run made, in the order it made them, for the caller to add to the program's objects. */
	public final made:Array<IrObject> = [];

	/** In a session `helpers` derives the helpers (`IrDerivedHelpers`); without, they are made. */
	/**
	 * The structs the entry's walk found created (`IrTypeAwareWalk`), or null when the build is not pruned from the entry.
	 * A struct it did not create has no value to box or cast (its methods were pruned), so the casts and the type identities
	 * leave it out; both read their struct lists as facts, so a warm build that creates one more makes them again.
	 */
	final createdClasses:Null<Map<String, Bool>>;

	public function new(declarations:IrProgramIndex, ?existingFunctions:Array<IrFunction>, ?helpers:IrDerivedHelpers,
			?createdClasses:Map<String, Bool>) {
		this.createdClasses = createdClasses;
		objects = declarations.objects();
		interfacesList = declarations.interfaces();
		this.existingFunctions = existingFunctions;
		objectMap = IrObjectTable.ofIndex(declarations);
		interfaceMap = declarations.interfacesByName();
		derived = helpers ?? new IrDerivedHelpers(STAGE);
		derived.print = print;
	}

	/** The text of what a helper reads (`IrDerivedHelpers`). */
	function print(kind:Int, key:String):String
		return switch kind {
			case BOX_PLAN: boxPlanText(boxPlans.get(key) ?? []);
			case CAST_PLAN: (castPlans.get(key) ?? []).join("\n");
			case BOXED: boxedValues.get(key) == true ? "boxed" : "unboxed";
			case _:
				var boxed = [for (value in boxes.keys()) value];
				std.Comparison.sort(boxed);
				boxed.join("\n");
		};

	public static inline final STAGE = "value-interface-boxes";

	/** Rewrites `functions` and adds the box objects it makes to `objects`. */
	public static function rewrite(functions:Array<IrFunction>, objects:Array<IrObject>, interfaces:Array<IrInterface>,
			createdClasses:Null<Map<String, Bool>>, ?existingFunctions:Array<IrFunction>):Array<IrFunction> {
		var pass = new IrValueInterfaceBoxes(IrProgramIndex.ofTables(objects, interfaces), existingFunctions, null,
			createdClasses),
			result = IrFunctionStages.apply(STAGE, pass, functions);
		for (box in pass.made)
			objects.push(box);
		return result;
	}

	/**
	 * `rewrite` of functions a stage generated besides `existing`, in the stage `stage`, adding the boxes to the declarations' objects: with `stageMemos` each function's rewrite is
	 * derived from its version and what it read (`IrFunctionStages.derived`), and so are the helpers, made with `builder`
	 * past the encode point.
	 */
	public static function rewriteDerived(stage:String, functions:Array<IrFunction>, declarations:IrProgramIndex,
			existing:Array<IrFunction>, stageMemos:Null<compiler.ir.reuse.IrStageMemos>,
			builder:compiler.ir.IrBodyBuilder, createdClasses:Null<Map<String, Bool>>,
			?onBoxObjects:(Array<IrObject>) -> Void):Array<IrFunction> {
		var objects = declarations.objects();
		var pass = new IrValueInterfaceBoxes(declarations, existing,
			new IrDerivedHelpers(stage, stageMemos, builder), createdClasses);
		pass.functionMap = IrFunctionIndex.over(stage, existing, functions);
		if (stageMemos != null)
			stageMemos.stageFacts.run(stageMemos.database, stage, pass);
		var rewritten = [
			for (fn in functions)
				IrFunctionStages.derived(stage, fn.name, pass, stageMemos == null ? 0 : fn.version, stageMemos,
				builder, reader -> pass.transform(fn, 0, reader))
		];
		var result = pass.finish(rewritten);
		if (pass.made.length > 0) {
			if (onBoxObjects != null)
				onBoxObjects(pass.made);
			else
				for (box in pass.made)
					objects.push(box);
		}
		return result;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var existing = existingFunctions;
		functionMap = existing == null ? names : IrFunctionIndex.over(STAGE, existing, functions);
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == INTERFACE)
			return interfaceMap.exists(key) ? 1 : 0;
		var object = objectMap.get(key);
		return object == null || !object.isValue ? 0 : object.interfaces.length == 0 ? 1 : 2;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		var name = switch type {
			case Obj(nameSym), Virtual(nameSym): var name = nameSym.name();
				name;
			default: "";
		};
		switch kind {
			case BOX:
				boxFor(name);
			case UNBOX:
				unboxFor(name);
			case TEST_INSTANCE:
				typeTestFor(name, false);
			case TEST_EXACT:
				typeTestFor(name, true);
			case CAST:
				interfaceCastFor(name);
			case OBJECT_TYPE_ID:
				needsTypeId = true;
			default:
				throw new InternalError('Unknown value interface helper kind $kind');
		}
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function hasSummary():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameO = stage.sameObjects(objects);
		var sameI = stage.sameInterfaces(interfacesList);
		return sameO && sameI;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody();
		if (!changesAny(source, reader))
			return fn;
		var builder = compiler.ir.IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, builder),
			body = edit.acquire(builder);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				rewriteRow(body, block, row, reader);
				row = next;
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	// What a row becomes (`change`).
	static inline final KEEP = 0;
	static inline final TYPE_ID_CALL = 1;
	static inline final TYPE_TEST = 2;
	static inline final BOXED_CONVERSION = 3;
	static inline final INTERFACE_CAST = 4;
	static inline final UNBOXED_CAST = 5;

	function changesAny(body:IrBody, reader:IrFactReader):Bool {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (change(body, row, reader) != KEEP)
					found = true;
				row = body.nextRow(row);
			}
		}
		return found;
	}

	/** What `row` becomes, reading what decides it: one of the kinds above. */
	function change(body:IrBody, row:Int, reader:IrFactReader):Int
		return switch body.opcode(row) {
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (name == "__dynamic_object_type_id" && body.name != TYPE_ID) TYPE_ID_CALL;
				else if ((name == "__std_is_of_type" || name == "__std_is_exact_type") && body.operandCount(row) == 2) {
					var type = testedType(body, row);
					type != null && objectKind(type, reader) == 2 ? TYPE_TEST : KEEP;
				} else KEEP;
			case IrOpcode.ToVirtual:
				objectKind(body.valueType(body.operand(row, 0)), reader) != 0 ? BOXED_CONVERSION : KEEP;
			case IrOpcode.SafeCast:
				switch [body.valueType(body.output(row)), body.valueType(body.operand(row, 0))] {
					case [Virtual(nameSym), Dyn] if (reader.read(INTERFACE, nameSym.name()) == 1): INTERFACE_CAST;
					// An optional struct is null or the struct itself, which is boxed as one held as a Dynamic is.
					case [Virtual(nameSym), Nullable(element)] if (objectKind(element, reader) != 0
						&& reader.read(INTERFACE, nameSym.name()) == 1): INTERFACE_CAST;
					case [out = Obj(_), Virtual(_) | Dyn] if (objectKind(out, reader) == 2): UNBOXED_CAST;
					default: KEEP;
				}
			default: KEEP;
		};

	/** The type a type test's second operand names, when a type value defines it. */
	static function testedType(body:IrBody, row:Int):Null<IrType> {
		var defining = body.definingRow(body.operand(row, 1));
		return defining >= 0 && body.opcode(defining) == IrOpcode.TypeValue ? body.typeOperand(defining) : null;
	}

	function objectKind(type:IrType, reader:IrFactReader):Int
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				reader.read(OBJECT, name);
			default: 0;
		};

	static function valueName(type:IrType):String
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError("A value interface conversion names no object");
		};

	/** Rewrites `row` of `block` as `change` says, asking for the helpers it calls. */
	function rewriteRow(body:IrBody, block:Int, row:Int, reader:IrFactReader):Void
		switch change(body, row, reader) {
			case TYPE_ID_CALL:
				reader.request(OBJECT_TYPE_ID, Void);
				body.setOperation(row, IrOpcode.Call, IrSymbol.of(TYPE_ID).id);
			case TYPE_TEST:
				var type = testedType(body, row);
				if (type == null)
					throw new InternalError("A value type test lost its type");
				var exact = body.symbol(row).name == "__std_is_exact_type";
				reader.request(exact ? TEST_EXACT : TEST_INSTANCE, type);
				body.beginRow();
				body.pushOperand(body.operand(row, 0));
				body.linkBefore(block, row,
					body.endRow(IrOpcode.Call, body.output(row), IrSymbol.of(typeTestName(valueName(type), exact)).id,
					body.position(row)));
				body.removeRow(block, row);
			case BOXED_CONVERSION:
				var input = body.operand(row, 0), type = body.valueType(input), where = body.position(row);
				reader.request(BOX, type);
				var name = BOX_PREFIX + valueName(type),
					box = body.newValue("$interface-box", body.typeId(Obj(SymbolTable.intern(name))));
				body.beginRow();
				body.linkBefore(block, row, body.endRow(IrOpcode.NewObject, box, IrSymbol.of(name).id, where));
				body.beginRow();
				body.pushOperand(box);
				body.pushOperand(input);
				body.linkBefore(block, row,
					body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(PAYLOAD).id, where));
				body.setOperand(row, 0, box);
			case INTERFACE_CAST:
				var out = body.valueType(body.output(row));
				eraseOperand(body, block, row);
				reader.request(CAST, out);
				switch out {
					case Virtual(nameSym): var name = nameSym.name();
						body.setOperation(row, IrOpcode.Call, IrSymbol.of(CAST_PREFIX + name).id);
					default:
				}
			case UNBOXED_CAST:
				var out = body.valueType(body.output(row));
				eraseOperand(body, block, row);
				reader.request(UNBOX, out);
				body.setOperation(row, IrOpcode.Call, IrSymbol.of(UNBOX_PREFIX + valueName(out)).id);
			default:
		}

	/** Makes the operand of the cast `row` a Dynamic, as the helper it becomes a call of takes it. */
	static function eraseOperand(body:IrBody, block:Int, row:Int):Void {
		var input = body.operand(row, 0);
		if (body.valueType(input).match(Dyn))
			return;
		var erased = body.newValue("$interface-erased", body.typeId(Dyn));
		body.beginRow();
		body.pushOperand(input);
		body.linkBefore(block, row, body.endRow(IrOpcode.ToDyn, erased, 0, body.position(row)));
		body.setOperand(row, 0, erased);
	}

	static inline final CAST_PREFIX = "$value-interface-cast:";

	static inline final WRAP_PREFIX = "$value-interface-wrap:";

	/**
	 * Whether `name` is the helper that boxes one struct (`wrapFor`). An interface's cast calls one for each struct that implements
	 * it, and one inlined there is a copy of every field of the struct, so it stays a call: the box is allocated either way.
	 */
	public static function isWrap(name:String):Bool
		return name.startsWith(WRAP_PREFIX);

	static function typeTestName(valueName:String, exact:Bool):String
		return "$value-interface-type-test:" + (exact ? "exact:" : "instance:") + valueName;

	override public function finishAppends():Bool
		return true;

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var functionMap = index();
		if (needsTypeId && !functionMap.exists(TYPE_ID)) {
			// The physical class of an interface box is an implementation detail.
			// Equality classifies it as the enclosed struct, just as casts and type
			// tests above do, without unboxing or allocating a temporary value.
			var values = [for (object in objects) if (object.isValue && object.interfaces.length > 0
				&& created(object)) object.name];
			for (value in values) boxFor(value);
			var boxed = [for (value in boxes.keys()) value];
			std.Comparison.sort(boxed);
			generated.push(derived.make(TYPE_ID, reader -> {
				reader.read(TYPE_IDS, "");
				var byId:Map<Int, Array<String>> = [];
				for (value in boxed) {
					var hash = IrTypeIdentity.id(Obj(SymbolTable.intern(BOX_PREFIX + value))), group = byId.get(hash);
					if (group == null) byId.set(hash, group = []);
					group.push(value);
				}
				var builder = new IrBuilder(),
					input = builder.argument("value", Dyn),
					physical = builder.call("__dynamic_object_type_id", [input], I32),
					missing = builder.createBlock();
				IrTypeHashDispatch.emit(builder, physical, [for (id in byId.keys()) id], id -> {
					for (value in byId.get(id) ?? []) {
						var matched = builder.createBlock(), next = builder.createBlock();
						builder.branch(builder.call("__std_is_exact_type",
							[input, builder.typeValue(Obj(SymbolTable.intern(BOX_PREFIX + value)))], Bool), matched,
							next);
						builder.select(matched);
						builder.returnValue(builder.constInt(IrTypeIdentity.id(Obj(SymbolTable.intern(value)))));
						builder.select(next);
					}
					builder.jump(missing);
				}, missing);
				builder.select(missing);
				builder.returnValue(physical);
				builder.finish(TYPE_ID, I32, GeneratedHelper);
			}));
		}
		return generated;
	}

	/** The functions the helpers must not be made again for (`prepare`). */
	function index():IrFunctionIndex {
		var known = functionMap;
		if (known == null)
			throw new InternalError("Value interface boxes made a helper before they were prepared");
		return known;
	}

	function boxFor(valueName:String):String {
		var existing = boxes.get(valueName);
		if (existing != null) return existing;
		var value = objectMap.get(valueName);
		if (value == null || !value.isValue) throw new InternalError('Missing value layout "$valueName"');
		var boxName = BOX_PREFIX + valueName;
		boxes.set(valueName, boxName);
		if (objectMap.get(boxName) != null) return boxName;
		var plan = boxPlan(valueName, value), methods:Array<IrObjectMethod> = [];
		boxPlans.set(valueName, plan);
		for (method in plan) {
			var wrapper = boxName + "." + method.name;
			methods.push({name: method.name, functionName: compiler.ir.IrSymbol.of(wrapper)});
			generated.push(derived.make(wrapper, reader -> {
				reader.read(BOX_PLAN, valueName);
				boxMethod(valueName, wrapper, method);
			}));
		}
		var box:IrObject = {
			name: boxName,
			isValue: false,
			base: null,
			interfaces: value.interfaces.copy(),
			fields: [{name: PAYLOAD, type: Obj(SymbolTable.intern(valueName))}],
			methods: methods,
			boxedValue: valueName
		};
		// `boxes` keeps the run from making it again; the program's objects gain it from `made`.
		made.push(box);
		return boxName;
	}

	/** The methods of the box of `value`, in name order: each interface contract and the value method it calls. */
	function created(object:IrObject):Bool
		return isCreated(object.name);

	function isCreated(valueName:String):Bool
		return createdClasses == null || createdClasses.exists(valueName);

	/** The box of `valueName` an unbox or type test checks for, made if need be; null for a struct nothing creates. */
	function checkedBox(valueName:String):Null<String> {
		var boxName = isCreated(valueName) ? boxFor(valueName) : null;
		boxedValues.set(valueName, boxName != null);
		return boxName;
	}

	function boxPlan(valueName:String, value:IrObject):Array<BoxMethod> {
		var contracts:Map<String, IrInterfaceMethod> = [], visited:Map<String, Bool> = [];
		function collect(name:String):Void {
			if (visited.exists(name)) return;
			visited.set(name, true);
			var entry = interfaceMap.get(name);
			if (entry == null) throw new InternalError('Missing interface "$name"');
			for (base in entry.bases) collect(base);
			for (method in entry.methods) contracts.set(method.name, method);
		}
		for (name in value.interfaces) collect(name);
		// Reflection of an interface box exposes the value's other methods too.
		for (method in value.methods) if (!contracts.exists(method.name)) {
			var fn = index().getSymbol(method.functionName);
			if (fn != null && fn.arguments.length > 0)
				contracts.set(method.name, {
					name: method.name,
					arguments: [for (argument in fn.arguments.slice(1)) argument.type],
					result: fn.result
				});
		}
		// The entry prune drops a method nothing dispatches from the value's table (`IrEntryPrune`), as from a class's: the box
		// leaves its contract out too, as the class's own interface table does.
		var declared:Map<String, Bool> = [for (method in value.methods) method.name => true];
		var methodNames = [for (methodName in contracts.keys()) if (declared.exists(methodName)) methodName];
		std.Comparison.sort(methodNames);
		return [for (methodName in methodNames) {
			var found = contracts.get(methodName);
			if (found == null) throw new InternalError('Missing interface contract "$methodName"');
			var contract:IrInterfaceMethod = found;
			var implementation:Null<IrFunction> = null;
			for (method in value.methods) if (method.name == methodName) implementation =
				index().getSymbol(method.functionName);
			if (implementation == null)
				throw new InternalError('Missing implementation of "$valueName.$methodName"');
			if (implementation.arguments.length != contract.arguments.length + 1)
				throw new InternalError('Invalid interface implementation "$valueName.$methodName"');
			{
				name: methodName,
				contract: contract,
				implementation: implementation.name,
				arguments: [for (argument in implementation.arguments) argument.type],
				result: implementation.result
			};
		}];
	}

	/** The text of what a box's methods are made of: their contracts and the signatures and conversions of what they call. */
	function boxPlanText(plan:Array<BoxMethod>):String {
		var parts:Array<String> = [];
		for (method in plan) {
			parts.push('method ${method.name} ${method.implementation} ${IrTypeIdentity.text(method.result)}');
			for (argument in method.contract.arguments)
				parts.push('contract ${IrTypeIdentity.text(argument)}');
			parts.push('returns ${IrGenericOwnerErasure.conversionText(method.contract.result, objectMap)}');
			for (argument in method.arguments)
				parts.push('takes ${IrGenericOwnerErasure.conversionText(argument, objectMap)}');
		}
		return parts.join("\n");
	}

	/** The box method `wrapper` of the value `valueName`, which calls the value's method through the contract. */
	function boxMethod(valueName:String, wrapper:String, method:BoxMethod):IrFunction {
		var contract = method.contract,
			boxName = BOX_PREFIX + valueName,
			builder = new IrBuilder(),
			receiver = builder.argument("this", Obj(SymbolTable.intern(boxName))),
			arguments = [for (index in 0...contract.arguments.length) builder.argument('argument$index',
				contract.arguments[index])],
			payload = builder.fieldGet(receiver, PAYLOAD, Obj(SymbolTable.intern(valueName)));
		var adapted = [for (index in 0...arguments.length)
			IrGenericOwnerErasure.convert(builder, arguments[index], method.arguments[index + 1], objectMap)];
		// A sized result is declared at its width and held in its compute type (`IrTypeTools.valueType`).
		var result = builder.call(method.implementation, [payload].concat(adapted),
			IrTypeTools.valueType(method.result));
		builder.returnValue((switch (contract.result) {
			case Void: true;
			default: false;
		}) ? result : IrGenericOwnerErasure.convert(builder, result, IrTypeTools.valueType(contract.result),
			objectMap));
		return builder.finish(wrapper, contract.result, Provider(Obj(SymbolTable.intern(valueName)),
			ProviderOperations.detailed(ProviderOperation.InterfaceBox, method.name)));
	}

	function unboxFor(valueName:String):String {
		var existing = unboxes.get(valueName);
		if (existing != null) return existing;
		var boxName = checkedBox(valueName), name = UNBOX_PREFIX + valueName;
		unboxes.set(valueName, name);
		if (index().exists(name)) return name;
		generated.push(derived.make(name, reader -> {
			reader.read(BOXED, valueName);
			var builder = new IrBuilder(), input = builder.argument("value", Dyn), resolvedBox = boxName;
			if (resolvedBox != null) {
				var boxed = builder.createBlock(), direct = builder.createBlock();
				builder.branch(builder.call("__std_is_of_type", [
					input,
					builder.typeValue(Obj(SymbolTable.intern(resolvedBox)))
				], Bool),
					boxed, direct);
				builder.select(boxed);
				builder.returnValue(builder.fieldGet(builder.safeCast(input, Obj(SymbolTable.intern(resolvedBox))),
					PAYLOAD,
					Obj(SymbolTable.intern(valueName))));
				builder.select(direct);
			}
			builder.returnValue(builder.safeCast(input, Obj(SymbolTable.intern(valueName))));
			builder.finish(name, Obj(SymbolTable.intern(valueName)),
				Provider(Obj(SymbolTable.intern(valueName)), ProviderOperation.InterfaceUnbox));
		}));
		return name;
	}

	function typeTestFor(valueName:String, exact:Bool):String {
		var key = (exact ? "exact:" : "instance:") + valueName, existing = typeTests.get(key);
		if (existing != null) return existing;
		// No instance of an uncreated struct exists, boxed or not, so its test checks the value's own type alone.
		var name = "$value-interface-type-test:" + key, boxName = checkedBox(valueName);
		typeTests.set(key, name);
		if (index().exists(name)) return name;
		generated.push(derived.make(name, reader -> {
			reader.read(BOXED, valueName);
			var intrinsic = exact ? "__std_is_exact_type" : "__std_is_of_type",
				builder = new IrBuilder(),
				input = builder.argument("value", Dyn),
				resolvedBox = boxName;
			if (resolvedBox == null) {
				builder.returnValue(builder.call(intrinsic, [
					input,
					builder.typeValue(Obj(SymbolTable.intern(valueName)))
				], Bool));
			} else {
				var matched = builder.createBlock(), boxed = builder.createBlock();
				builder.branch(builder.call(intrinsic, [input, builder.typeValue(Obj(SymbolTable.intern(valueName)))],
					Bool), matched,
					boxed);
				builder.select(matched);
				builder.returnValue(builder.constBool(true));
				builder.select(boxed);
				builder.returnValue(builder.call(intrinsic, [
					input,
					builder.typeValue(Obj(SymbolTable.intern(resolvedBox)))
				], Bool));
			}
			builder.finish(name, Bool, Provider(Obj(SymbolTable.intern(valueName)),
				ProviderOperations.detailed(ProviderOperation.InterfaceTypeTest, exact ? "exact" : "instance")));
		}));
		return name;
	}

	/** The function that puts a value held as a Dynamic into its box, which every interface cast to one of its interfaces calls. */
	function wrapFor(valueName:String):BoxWrap {
		var existing = wraps.get(valueName);
		if (existing != null) return existing;
		var boxName = boxFor(valueName),
			wrap:BoxWrap = {
				name: WRAP_PREFIX + valueName,
				box: Obj(SymbolTable.intern(boxName))
			};
		wraps.set(valueName, wrap);
		if (index().exists(wrap.name)) return wrap;
		generated.push(derived.make(wrap.name, _ -> {
			var builder = new IrBuilder(),
				payload = builder.safeCast(builder.argument("value", Dyn), Obj(SymbolTable.intern(valueName))),
				box = builder.newObject(boxName);
			builder.fieldSet(box, PAYLOAD, payload);
			builder.returnValue(box);
			builder.finish(wrap.name, wrap.box, GeneratedHelper);
		}));
		return wrap;
	}

	function interfaceCastFor(interfaceName:String):String {
		var existing = interfaceCasts.get(interfaceName);
		if (existing != null) return existing;
		function extendsInterface(name:String, visited:Map<String, Bool>):Bool {
			if (name == interfaceName) return true;
			if (visited.exists(name)) return false;
			visited.set(name, true);
			var entry = interfaceMap.get(name);
			if (entry != null) for (base in entry.bases) if (extendsInterface(base, visited)) return true;
			return false;
		}
		var candidates:Array<String> = [];
		for (object in objects) if (object.isValue) {
			var matches = false;
			for (name in object.interfaces) if (extendsInterface(name, [])) matches = true;
			if (matches && created(object)) candidates.push(object.name);
		}
		std.Comparison.sort(candidates);
		var name = CAST_PREFIX + interfaceName;
		interfaceCasts.set(interfaceName, name);
		if (index().exists(name)) return name;
		castPlans.set(interfaceName, candidates);
		// The boxes join the program whether or not the cast is made again.
		var boxNames = [for (valueName in candidates) boxFor(valueName)],
			wraps = [for (valueName in candidates) wrapFor(valueName)];
		generated.push(derived.make(name, reader -> {
			reader.read(CAST_PLAN, interfaceName);
			// A box is itself the interface; a value is boxed first. The type id chooses among them, and an exact test
			// settles types whose ids collide.
			var builder = new IrBuilder(),
				input = builder.argument("value", Dyn),
				view:IrType = Virtual(SymbolTable.intern(interfaceName)),
				byId:Map<Int, Array<{type:IrType, wrap:Null<BoxWrap>}>> = [];
			function arm(typeName:String, wrap:Null<BoxWrap>):Void {
				var type:IrType = Obj(SymbolTable.intern(typeName)), id = IrTypeIdentity.id(type), group = byId.get(id);
				if (group == null) byId.set(id, group = []);
				group.push({type: type, wrap: wrap});
			}
			for (index in 0...candidates.length) {
				arm(boxNames[index], null);
				arm(candidates[index], wraps[index]);
			}
			if (candidates.length > 0) {
				var other = builder.createBlock();
				IrTypeHashDispatch.emit(builder, builder.call("__dynamic_object_type_id", [input], I32),
					[for (id in byId.keys()) id], id -> {
						for (entry in byId.get(id) ?? []) {
							var matched = builder.createBlock(), next = builder.createBlock(), wrap = entry.wrap;
							builder.branch(builder.call("__std_is_exact_type", [input, builder.typeValue(entry.type)],
								Bool),
								matched, next);
							builder.select(matched);
							// The box's own type, now known: a cast to the interface would test every type that implements it.
							var box = wrap == null ? builder.safeCast(input, entry.type) : builder.call(wrap.name,
								[input], wrap.box);
							builder.returnValue(builder.toVirtual(box, view));
							builder.select(next);
						}
						builder.jump(other);
					}, other);
				builder.select(other);
			}
			builder.returnValue(builder.safeCast(input, view));
			builder.finish(name, Virtual(SymbolTable.intern(interfaceName)),
				Provider(Virtual(SymbolTable.intern(interfaceName)), ProviderOperation.InterfaceCast));
		}));
		return name;
	}
}

/** The function that boxes a value (`IrValueInterfaceBoxes.wrapFor`), and the box it returns. */
private typedef BoxWrap = {
	final name:String;
	final box:IrType;
}

/** A method of a value's interface box (`IrValueInterfaceBoxes.boxPlan`): the contract it fills and the value method it calls. */
private typedef BoxMethod = {
	final name:String;
	final contract:IrInterfaceMethod;
	final implementation:String;
	final arguments:Array<IrType>;
	final result:IrType;
}
