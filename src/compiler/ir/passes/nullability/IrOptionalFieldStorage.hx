package compiler.ir.passes.nullability;

import compiler.core.JsonText;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrOptionalFieldRole;
import compiler.ir.IrInstructions;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import runtime.EnumOf;

private typedef OptionalFieldPlan = {
	final owner:String;
	final field:String;
	final type:IrType;
	final slots:Array<IrInlineValueSlot>;
}

private typedef OptionalMethodRequest = {
	final owner:String;
	final field:String;
	final method:String;
	final path:Array<String>;
}

/**
 * Plans inline optional fields and builds their storage accessors. Logical value copies are made only at the accessor
 * boundary; the holder itself contains a flag and recursively flattened payload slots, including managed references.
 * Generated IR names none of this: it names places in the fields (`IrOptionalFieldPlaces`), which that stage gives the slots
 * and helpers named here, and copies of one field to another, which this stage makes slot by slot.
 *
 * Per function (`IrFunctionPass`): a rewrite reads, for each class whose fields it reads or writes, the plans along its bases
 * (`RECEIVER`), and asks for the value methods its calls specialize to a field path (`METHOD`). The accessors are derived from
 * their plan (`PLAN`), the specialized methods from the value method they clone and the value declarations (`DECLARATIONS`), so a
 * session reuses them too (`IrFunctionStages.derived`).
 */
class IrOptionalFieldStorage extends IrFunctionPass {
	public static inline final STAGE = "optional-field-storage";

	// Facts.

	/** The plans along a class and its bases, by the class's name. */
	static inline final RECEIVER = 0;

	/** What a plan's accessors are made of (`planText`), by the plan's key. */
	static inline final PLAN = 1;

	/** The plans and the value objects' declarations, methods included: what a specialized method reads. */
	static inline final DECLARATIONS = 2;

	/** The kind of a request for a value method specialized to a field path, by its name. */
	static inline final METHOD = 0;

	// Summaries.
	static inline final ACCESSES = 1;

	final declarations:Array<IrObject>;
	final objects:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final stageMemos:Null<IrStageMemos>;
	var builder:Null<IrBodyBuilder>;

	/** The functions the stage is given, in program order: the value methods are specialized from them. */
	var originals:Array<IrFunction> = [];

	var originalIndex:Null<IrFunctionIndex> = null;

	/** The specialized methods asked for, in the order they were first asked for. */
	final methods:Array<String> = [];

	final asked:Map<String, Bool> = [];

	/** The plans by owner, then field: a lookup builds no key string. `key` is only for names and for the order plans are emitted in. */
	final plans:Map<String, Map<String, OptionalFieldPlan>> = [];

	var planCount = 0;

	/** The plans by `key`. */
	final byKey:Map<String, OptionalFieldPlan> = [];

	/** With `stageMemos`, the session's memo derives the helpers, and `builder` reads the bodies. */
	public function new(declarations:Array<IrObject>, ?stageMemos:IrStageMemos, ?builder:IrBodyBuilder) {
		this.declarations = declarations;
		this.stageMemos = stageMemos;
		this.builder = builder;
		objects = IrObjectTable.ofIndex(IrProgramIndex.ofTables(declarations));
		layouts = new IrInlineValueLayout(objects);
		for (object in declarations)
			for (field in object.fields)
				switch IrTypeTools.valueType(field.type) {
					case Nullable(Obj(nameSym)) if (isValue(nameSym.name())):
						addPlan({
							owner: object.name,
							field: field.name,
							type: IrTypeTools.valueType(field.type),
							slots: layouts.slots(IrTypeTools.valueType(field.type))
						});
					default:
				}
	}

	function addPlan(plan:OptionalFieldPlan):Void {
		var fields = plans.get(plan.owner);
		if (fields == null) {
			fields = [];
			plans.set(plan.owner, fields);
		}
		if (!fields.exists(plan.field))
			planCount++;
		fields.set(plan.field, plan);
		byKey.set(key(plan.owner, plan.field), plan);
	}

	function planFor(owner:String, field:String):Null<OptionalFieldPlan> {
		var fields = plans.get(owner);
		return fields == null ? null : fields.get(field);
	}

	public function hasFields():Bool
		return planCount > 0;

	/** Whether `declarations` have an optional value field to plan: a field of a nullable value object. */
	public static function hasPlans(declarations:Array<IrObject>):Bool {
		var values:Map<String, Bool> = [for (object in declarations) if (object.isValue) object.name => true];
		for (object in declarations)
			for (field in object.fields)
				switch IrTypeTools.valueType(field.type) {
					case Nullable(Obj(nameSym)) if (values.exists(nameSym.name())):
						return true;
					default:
				}
		return false;
	}

	/** The physical field declarations; field order remains deterministic, preserving unchanged `IrObject` instances. */
	public function physicalObjects(declarations:Array<IrObject>):Array<IrObject> {
		var anyChanged = false;
		var result = [for (object in declarations) {
			var changed = false;
			for (field in object.fields)
				if (planFor(object.name, field.name) != null) {
					changed = true;
					break;
				}
			if (!changed)
				object;
			else {
				anyChanged = true;
				var fields:Array<IrObjectField> = [];
				for (field in object.fields) {
					var plan = planFor(object.name, field.name);
					if (plan == null)
						fields.push(field);
					else
						for (slot in plan.slots)
							fields.push({
								name: IrInlineValueLayout.slotName(field.name, slot.path, slot.isPresence),
								type: slot.declared,
								nativeLayout: null
							});
				}
				IrObjectTools.withFields(object, fields);
			}
		}];
		return anyChanged ? result : declarations;
	}

	/**
	 * Replace logical reads and writes, including generated reflection operations, with field-specific accessors, without a memo.
	 * On IR bodies (docs/design/IR_CORE_COLUMNS.md, migration):
	 * a function that changes becomes its edited body, owned by the next stage. The accessors and the value methods specialized
	 * to a field path are built as functions and encoded.
	 */
	public function rewrite(functions:Array<IrFunction>, ?builder:IrBodyBuilder):Array<IrFunction> {
		this.builder = builder;
		return IrFunctionStages.apply(STAGE, this, functions);
	}

	override public function summarize(fn:IrFunction):Int {
		if (!fn.mayContain(IrOpcode.FieldGet) && !fn.mayContain(IrOpcode.FieldSet) && !fn.mayContain(IrOpcode.Call))
			return 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.FieldGet, IrOpcode.FieldSet:
						return ACCESSES;
					case IrOpcode.Call:
						switch body.symbol(row).request {
							case OptionalPlace(Copy(_, _, _, _)) | OptionalFieldMethod(_, _, _, _):
								return ACCESSES;
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void
		originals = functions;

	override public function fact(kind:Int, key:String):Int {
		var known = stageMemos;
		if (known == null)
			return 0;
		return known.stageFacts.intern(switch kind {
			case RECEIVER: receiverText(key);
			case PLAN:
				var plan = byKey.get(key);
				plan == null ? "" : planText(plan);
			case _: declarationsText();
		});
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		return summary == 0 ? fn : rewritten(fn, reader);

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		if (name != null && !asked.exists(name)) {
			asked.set(name, true);
			methods.push(name);
		}

	override public function keepsPlaces():Bool
		return true;

	/**
	 * The rewritten functions, then for each plan in key order its accessors and place getters and setters, then the value methods
	 * specialized to a field path, in the order they were asked for.
	 */
	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var all = functions.copy();
		var ordered = [for (fields in plans)
			for (plan in fields)
			{
				name: key(plan.owner, plan.field), plan: plan
			}];
		ordered.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		for (entry in ordered) {
			var plan = entry.plan, planKey = entry.name;
			// A helper of `plan` named `name`, which `make` builds, rewritten as the program's functions are.
			function helper(name:String, make:() -> IrFunction):Void
				all.push(IrFunctionStages.derived(STAGE, name, this, IrFunctionStages.FROM_NAME, stageMemos, builder,
					reader -> {
						reader.read(PLAN, planKey);
						rewritten(make(), reader);
					}));
			helper(accessorName(plan, false), () -> accessor(plan, false));
			helper(accessorName(plan, true), () -> accessor(plan, true));
			var element = switch plan.type {
				case Nullable(Obj(valueSym)): var value = valueSym.name();
					value;
				default: throw new InternalError("Invalid optional field plan");
			};
			var rootName = placeGetterName(plan.owner, plan.field, []);
			helper(rootName, () -> {
				var rootReader = new IrBuilder(),
					rootOwner = rootReader.argument("owner", Obj(SymbolTable.intern(plan.owner)));
				rootReader.returnValue(readValue(rootReader, plan, rootOwner, Obj(SymbolTable.intern(element)), []));
				rootReader.finish(rootName, Obj(SymbolTable.intern(element)),
					OptionalField(Obj(SymbolTable.intern(plan.owner)), plan.field, [],
					IrOptionalFieldRole.PlaceRead(true)), null, true);
			});
			appendPlaceSetters(helper, plan, Obj(SymbolTable.intern(element)), []);
		}
		var index = 0;
		while (index < methods.length) {
			var name = methods[index++], request = methodRequest(name);
			if (request == null)
				continue;
			var original = inputIndex().get(request.method);
			if (original == null)
				throw new InternalError('Missing value method "${request.method}" for optional field');
			var known = stageMemos,
				input = known == null ? 0 : original.version,
				method:IrFunction = original,
				methodRequestInfo = request;
			all.push(IrFunctionStages.derived(STAGE, name, this, input, stageMemos, builder,
				reader -> {
					reader.read(DECLARATIONS, "");
					rewritten(specializeMethod(name, methodRequestInfo, method), reader);
				}));
		}
		return all;
	}

	/** The functions the stage was given, by name: a value method is specialized from its form before this stage. */
	function inputIndex():IrFunctionIndex {
		var known = originalIndex;
		if (known == null)
			originalIndex = known = new IrFunctionIndex(STAGE, originals);
		return known;
	}

	/**
	 * `fn` with its reads and writes of planned fields and its optional field copies replaced by accessor calls, reading the plans of
	 * the classes it accesses through `reader` and asking for the specialized methods it calls; `fn` itself when it has none.
	 */
	function rewritten(fn:IrFunction, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody(), changes = false, specialized:Null<Map<String, Bool>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						var sym = body.symbol(row);
						switch sym.request {
							case OptionalPlace(Copy(targetOwner, _, sourceOwner, _)):
								reader.read(RECEIVER, targetOwner);
								reader.read(RECEIVER, sourceOwner);
								changes = true;
							case OptionalFieldMethod(_, _, _, _):
								var name = sym.name, known = specialized;
								if (known == null)
									specialized = known = [];
								if (!known.exists(name)) {
									known.set(name, true);
									reader.request(METHOD, Void, name);
								}
							default:
						}
					case IrOpcode.FieldGet, IrOpcode.FieldSet:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(ownerSym): var owner = ownerSym.name();
								reader.read(RECEIVER, owner);
								if (find(Obj(SymbolTable.intern(owner)), body.symbol(row).name) != null)
									changes = true;
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (!changes)
			return fn;
		var edit = IrBodyEdit.open(body, builder);
		rewriteBody(edit.acquire(builder));
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/** The text of the plans along `name` and its bases: what `find` reads of a class. */
	function receiverText(name:String):String {
		var parts:Array<String> = [], current:Null<String> = name;
		while (current != null) {
			var fields = plans.get(current);
			if (fields != null) {
				var names = [for (field in fields.keys()) field];
				std.Comparison.sort(names);
				for (field in names) {
					var plan = fields.get(field);
					if (plan != null)
						parts.push(planText(plan));
				}
			}
			var object = objects.get(current);
			current = object == null ? null : object.base;
			if (current != null)
				parts.push('base $current');
		}
		return parts.join("\n");
	}

	/** The text of what `plan`'s accessors are made of: its slots and the declarations of the values it holds. */
	function planText(plan:OptionalFieldPlan):String {
		var parts = ['plan ${plan.owner} ${plan.field} ${IrTypeIdentity.text(plan.type)}'];
		for (slot in plan.slots)
			parts.push('slot ${slot.path.join(".")} ${IrTypeIdentity.text(slot.type)} ${slot.isPresence} '
				+ '${slot.nativeLayout} ${IrTypeIdentity.text(slot.declared)}');
		var seen:Map<String, Bool> = [];
		function values(type:IrType):Void
			switch type {
				case Obj(nameSym), Nullable(Obj(nameSym)) if (isValue(nameSym.name())
					&& !seen.exists(nameSym.name())): var name = nameSym.name();
					seen.set(name, true);
					var object = objects.get(name);
					if (object != null)
						for (field in object.fields) {
							parts.push('value $name ${field.name} ${IrTypeIdentity.text(IrTypeTools.valueType(field.type))}');
							values(IrTypeTools.valueType(field.type));
						}
				default:
			}
		values(plan.type);
		return parts.join("\n");
	}

	/** The text of every plan and of the value objects' declarations, their methods included. */
	function declarationsText():String {
		var parts = [IrInlineValueLayout.valueDeclarations(declarations)];
		for (object in declarations)
			if (object.isValue)
				for (method in object.methods)
					parts.push('method ${object.name} ${method.name} ${method.functionName.name}');
		var keys = [for (fields in plans) for (plan in fields) plan];
		keys.sort((a, b) -> std.Comparison.compare(key(a.owner, a.field), key(b.owner, b.field)));
		for (plan in keys)
			parts.push(planText(plan));
		return parts.join("\n");
	}

	/**
	 * Clone a value method with its receiver represented by an owner and field path: the method's rows copied into a new body
	 * whose first argument is the owner, each read, write and call through the receiver's place made a read, write or call
	 * through the owner's physical fields, and each other use of the place first read whole by its getter.
	 */
	function specializeMethod(name:String, request:OptionalMethodRequest, fn:IrFunction):IrFunction {
		var found = planFor(request.owner, request.field);
		if (found == null || fn.arguments.length == 0)
			throw new InternalError('Invalid optional method specialization "$name"');
		var plan:OptionalFieldPlan = found,
			source = fn.encodedBody(),
			rows = builder ?? new IrBodyBuilder(),
			next = source.valueLimit();
		rows.startFrom(source);
		rows.clearArguments();
		function define(label:String, type:IrType):IrValueId {
			var id = IrValueId.of(next++);
			rows.defineValue(id, label, IrTypeIds.id(type));
			return id;
		}
		var receiver = source.argument(0), owner = define("$optional-owner", Obj(SymbolTable.intern(request.owner)));
		rows.addArgument(owner);
		for (index in 1...source.argumentCount())
			rows.addArgument(source.argument(index));
		var aliases:Map<Int, Array<String>> = [receiver => request.path];
		// The path of a value a guard found among the aliases.
		function aliasPath(id:IrValueId):Array<String> {
			var path = aliases.get(id);
			if (path == null)
				throw new InternalError('Missing optional field place alias $id');
			return path;
		}
		// A receiver projection remains a place across SSA blocks. A cast only unwraps a nullable projection; the original
		// null check remains in the cloned body.
		var changed = true;
		while (changed) {
			changed = false;
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					var opcode = source.opcode(row);
					if (opcode == IrOpcode.FieldGet || opcode == IrOpcode.SafeCast) {
						var input = source.operand(row, 0), out = source.output(row);
						if (aliases.exists(input) && isComposite(source.valueType(out)) && !aliases.exists(out)) {
							aliases.set(out, opcode == IrOpcode.FieldGet
								? aliasPath(input).concat([source.symbol(row).name]) : aliasPath(input));
							changed = true;
						}
					}
					row = source.nextRow(row);
				}
			}
		}
		// The place `value` names read whole before the row being written, or `value` itself when it names none.
		function materialize(value:IrValueId, where:IrPosition):IrValueId {
			var path = aliases.get(value);
			if (path == null)
				return value;
			var type = source.valueType(value), result = define("$optional-place-value", type);
			rows.operandId(owner);
			rows.row(IrOpcode.Call, result, IrSymbol.of(getterFor(plan, path, type)).id, where);
			return result;
		}
		function call(output:IrValueId, callee:String, operands:Array<IrValueId>, where:IrPosition):Void {
			for (operand in operands)
				rows.operandId(operand);
			rows.row(IrOpcode.Call, output, IrSymbol.of(callee).id, where);
		}
		var substitution:Array<Int> = [];
		for (block in 0...source.blockCount()) {
			rows.beginBlock(source.blockId(block));
			if (block == 0)
				call(receiver, getterFor(plan, request.path, source.valueType(receiver)), [owner],
					IrPosition.generated("optional-method-receiver"));
			var row = source.firstRow(block);
			while (row >= 0) {
				var where = source.position(row), opcode = source.opcode(row), handled = true;
				switch opcode {
					case IrOpcode.FieldGet if (aliases.exists(source.operand(row, 0))):
						var object = source.operand(row, 0),
							out = source.output(row),
							field = source.symbol(row).name,
							nested = nestedPhysicalField(source.valueType(object), field),
							path = aliasPath(object).concat(nested == null ? [field] : nested.path);
						if (nested == null && isComposite(source.valueType(out)))
							call(out, getterFor(plan, path, source.valueType(out)), [owner], where);
						else {
							rows.operandId(owner);
							rows.row(IrOpcode.FieldGet, out,
								IrSymbol.of(physical(plan, path, nested != null && nested.presence)).id,
								where);
						}
					case IrOpcode.FieldSet if (aliases.exists(source.operand(row, 0))):
						var object = source.operand(row, 0),
							stored = source.operand(row, 1),
							field = source.symbol(row).name,
							nested = nestedPhysicalField(source.valueType(object), field),
							path = aliasPath(object).concat(nested == null ? [field] : nested.path),
							actual = materialize(stored, where);
						if (nested == null && isComposite(source.valueType(stored)))
							call(define("$optional-place-write", Void), placeSetterName(plan.owner, plan.field, path), [
								owner,
								actual
							],
								where);
						else {
							rows.operandId(owner);
							rows.operandId(actual);
							rows.row(IrOpcode.FieldSet, -1,
								IrSymbol.of(physical(plan, path, nested != null && nested.presence)).id,
								where);
						}
					case IrOpcode.MethodCall if (aliases.exists(source.operand(row, 0))):
						var object = source.operand(row, 0),
							resolved = methodName(source.valueType(object), source.symbol(row).name),
							args = [owner];
						for (index in 1...source.operandCount(row))
							args.push(materialize(source.operand(row, index), where));
						call(source.output(row), placeMethodName(plan.owner, plan.field, aliasPath(object), resolved),
							args, where);
					case IrOpcode.Call if (compiler.semantic.GeneratedNames.isSpecialization(source.symbol(row).name)
						&& source.operandCount(row) > 0 && aliases.exists(source.operand(row, 0))):
						var args = [owner];
						for (index in 1...source.operandCount(row))
							args.push(materialize(source.operand(row, index), where));
						call(source.output(row),
							placeMethodName(plan.owner, plan.field, aliasPath(source.operand(row, 0)),
							source.symbol(row).name), args,
							where);
					case IrOpcode.Call if (source.operandCount(row) > 0 && aliases.exists(source.operand(row, 0))
						&& source.symbol(row).request.match(OptionalFieldMethod(_, _, _, _))):
						var object = source.operand(row, 0),
							args = [owner];
						for (index in 1...source.operandCount(row))
							args.push(materialize(source.operand(row, index), where));
						switch source.symbol(row).request {
							case OptionalFieldMethod(_, nestedField, nestedMethod, nestedPath):
								call(source.output(row),
									placeMethodName(plan.owner, plan.field,
									aliasPath(object).concat([nestedField]).concat(nestedPath), nestedMethod),
									args, where);
							default:
						}
					default:
						handled = false;
				}
				if (!handled) {
					var substituted = false;
					for (index in 0...source.operandCount(row)) {
						var input = source.operand(row, index), id:Int = input;
						if (aliases.exists(id) && (id >= substitution.length || substitution[id] < 0)) {
							while (substitution.length <= id)
								substitution.push(-1);
							substitution[id] = materialize(input, where);
							substituted = true;
						}
					}
					rows.copyRow(source, row, substituted ? substitution : null);
					if (substituted)
						for (index in 0...substitution.length)
							substitution[index] = -1;
				}
				row = source.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(rows.finishAs(name,
			OptionalField(Obj(SymbolTable.intern(request.owner)), request.field, request.path,
			IrOptionalFieldRole.PlaceMethod(request.method)), source.result,
			fn.inlineHint, Reachable, source.nonNullMask));
	}

	function getterFor(plan:OptionalFieldPlan, path:Array<String>, requested:IrType):String {
		if (path.length == 0)
			return placeGetterName(plan.owner, plan.field, path);
		var declared = pathType(plan, path);
		return switch [declared, requested] {
			case [Nullable(Obj(nameSym)), Obj(otherSym)] if (nameSym == otherSym): placeUnwrappedGetterName(plan.owner,
				plan.field,
				path);
			default: placeGetterName(plan.owner, plan.field, path);
		};
	}

	function pathType(plan:OptionalFieldPlan, path:Array<String>):IrType {
		var type = plan.type;
		for (part in path) {
			var name = switch type {
				case Obj(valueSym), Nullable(Obj(valueSym)): var value = valueSym.name();
					value;
				default: throw new InternalError('Invalid optional field path at "$part"');
			};
			var object = objects.get(name), found:Null<IrType> = null;
			if (object == null)
				throw new InternalError('Missing optional field path object "$name"');
			for (field in object.fields)
				if (field.name == part)
					found = IrTypeTools.valueType(field.type);
			if (found == null)
				throw new InternalError('Missing optional field path "$name.$part"');
			type = found;
		}
		return type;
	}

	function methodName(type:IrType, method:String):String {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError('Invalid value method receiver');
		};
		while (name != null) {
			var object = objects.get(name);
			if (object == null)
				break;
			for (entry in object.methods)
				if (entry.name == method)
					return entry.functionName.name;
			name = object.base;
		}
		throw new InternalError('Unknown value method "$method"');
	}

	/** Translate an already-lowered nested optional slot through a specialized receiver. */
	function nestedPhysicalField(type:IrType, physicalName:String):Null<{path:Array<String>, presence:Bool}> {
		var name = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		}, object = objects.get(name);
		if (object == null)
			return null;
		for (field in object.fields) {
			var plan = planFor(name, field.name);
			if (plan != null)
				for (slot in plan.slots)
					if (IrInlineValueLayout.slotName(field.name, slot.path, slot.isPresence) == physicalName)
						return {path: [field.name].concat(slot.path), presence: slot.isPresence};
		}
		return null;
	}

	/** The place getters and setters of `plan` below `path`, each made through `helper` by its name. */
	function appendPlaceSetters(helper:(String, () -> IrFunction) -> Void, plan:OptionalFieldPlan, type:IrType,
			path:Array<String>):Void {
		switch type {
			case Nullable(Obj(nameSym)) if (isValue(nameSym.name())): var name = nameSym.name();
				appendPlaceSetters(helper, plan, Obj(SymbolTable.intern(name)), path);
			case Obj(nameSym) if (isValue(nameSym.name())): var name = nameSym.name();
				var object = objects.get(name);
				if (object == null)
					throw new InternalError('Missing value object "$name"');
				for (field in object.fields) {
					var childPath = path.concat([field.name]);
					if (isComposite(IrTypeTools.valueType(field.type))) {
						var getter = placeGetterName(plan.owner, plan.field, childPath);
						helper(getter, () -> {
							var reader = new IrBuilder(),
								source = reader.argument("owner", Obj(SymbolTable.intern(plan.owner)));
							reader.returnValue(readValue(reader, plan, source, IrTypeTools.valueType(field.type),
								childPath));
							reader.finish(getter, IrTypeTools.valueType(field.type),
								OptionalField(Obj(SymbolTable.intern(plan.owner)), plan.field, childPath,
								IrOptionalFieldRole.PlaceRead(false)), null, true);
						});
						switch IrTypeTools.valueType(field.type) {
							case Nullable(Obj(childSym)) if (isValue(childSym.name())): var child = childSym.name();
								var unwrappedGetter = placeUnwrappedGetterName(plan.owner, plan.field, childPath);
								helper(unwrappedGetter, () -> {
									var unwrapped = new IrBuilder(),
										sourceOwner = unwrapped.argument("owner", Obj(SymbolTable.intern(plan.owner)));
									unwrapped.returnValue(readValue(unwrapped, plan, sourceOwner,
										Obj(SymbolTable.intern(child)),
										childPath));
									unwrapped.finish(unwrappedGetter, Obj(SymbolTable.intern(child)),
										OptionalField(Obj(SymbolTable.intern(plan.owner)), plan.field, childPath,
										IrOptionalFieldRole.PlaceRead(true)), null, true);
								});
							default:
						}
						var setter = placeSetterName(plan.owner, plan.field, childPath);
						helper(setter, () -> {
							var builder = new IrBuilder(),
								owner = builder.argument("owner", Obj(SymbolTable.intern(plan.owner))),
								value = builder.argument("value", IrTypeTools.valueType(field.type));
							writeValue(builder, plan, owner, IrTypeTools.valueType(field.type), childPath, value);
							builder.returnValue(builder.constVoid());
							builder.finish(setter, Void,
								OptionalField(Obj(SymbolTable.intern(plan.owner)), plan.field, childPath,
								IrOptionalFieldRole.PlaceWrite),
								null, true);
						});
					}
					appendPlaceSetters(helper, plan, IrTypeTools.valueType(field.type), childPath);
				}
			default:
		}
	}

	function isComposite(type:IrType):Bool
		return switch type {
			case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
				isValue(name);
			default: false;
		};

	/** Rewrites `body` in place. */
	function rewriteBody(body:IrBody):Void {
		// A new value of `type` that `operation` makes from `input`, linked before `row`.
		function linkUnary(block:Int, row:Int, operation:IrOpcode, label:String, type:IrType, input:IrValueId,
				aux:Int):IrValueId {
			var made = body.newValue(label, body.typeId(type));
			body.beginRow();
			body.pushOperand(input);
			body.linkBefore(block, row, body.endRow(operation, made, aux, body.position(row)));
			return made;
		}
		// `row` replaced by a call of `name` with `operands` and the output `output`.
		function replaceByCall(block:Int, row:Int, output:IrValueId, name:String, operands:Array<IrValueId>):Void {
			body.beginRow();
			for (operand in operands)
				body.pushOperand(operand);
			body.linkBefore(block, row, body.endRow(IrOpcode.Call, output, IrSymbol.of(name).id, body.position(row)));
			body.removeRow(block, row);
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row);
				switch body.opcode(row) {
					case IrOpcode.Call if (body.symbol(row).request.match(OptionalPlace(Copy(_, _, _, _)))):
						var sym = body.symbol(row), name = sym.name, out = body.output(row);
						var targetOwner = "", targetField = "", sourceOwner = "", sourceField = "";
						switch sym.request {
							case OptionalPlace(Copy(to, tf, so, sf)):
								targetOwner = to;
								targetField = tf;
								sourceOwner = so;
								sourceField = sf;
							default:
						}
						if (body.operandCount(row) != 2 || (switch body.valueType(out) {
							case Void: false;
							default: true;
						}))
							throw new InternalError('Invalid optional field copy "$name"');
						var target = planFor(targetOwner, targetField),
							source = planFor(sourceOwner, sourceField);
						if (target == null || source == null)
							throw new InternalError('Incompatible optional field copy "$name"');
						if (!IrTypeIdentity.same(target.type, source.type)
							|| target.slots.length != source.slots.length)
							throw new InternalError('Incompatible optional field copy "$name"');
						var destination = body.operand(row, 0),
							origin = body.operand(row, 1),
							where = body.position(row);
						if (!EnumOf.enumEq(body.valueType(destination), Obj(SymbolTable.intern(target.owner))))
							destination = linkUnary(block, row, IrOpcode.Upcast, "$optional-copy-target",
								Obj(SymbolTable.intern(target.owner)),
								destination, 0);
						if (!EnumOf.enumEq(body.valueType(origin), Obj(SymbolTable.intern(source.owner))))
							origin = linkUnary(block, row, IrOpcode.Upcast, "$optional-copy-source",
								Obj(SymbolTable.intern(source.owner)),
								origin, 0);
						var snapshot:Array<IrValueId> = [];
						for (slot in source.slots)
							snapshot.push(linkUnary(block, row, IrOpcode.FieldGet, "$optional-copy-slot", slot.type,
								origin,
								IrSymbol.of(IrInlineValueLayout.slotName(source.field, slot.path,
								slot.isPresence)).id));
						for (index in 0...target.slots.length) {
							body.beginRow();
							body.pushOperand(destination);
							body.pushOperand(snapshot[index]);
							body.linkBefore(block, row, body.endRow(IrOpcode.FieldSet, IrValueId.of(-1),
								IrSymbol.of(IrInlineValueLayout.slotName(target.field, target.slots[index].path,
								target.slots[index].isPresence)).id,
								where));
						}
						body.beginRow();
						body.linkBefore(block, row, body.endRow(IrOpcode.ConstVoid, out, 0, where));
						body.removeRow(block, row);
					case IrOpcode.FieldGet:
						var object = body.operand(row, 0), plan = find(body.valueType(object), body.symbol(row).name);
						if (plan != null) {
							var receiver = object;
							if (!EnumOf.enumEq(body.valueType(object), Obj(SymbolTable.intern(plan.owner))))
								receiver = linkUnary(block, row, IrOpcode.Upcast, "$optional-field-base",
									Obj(SymbolTable.intern(plan.owner)),
									object, 0);
							replaceByCall(block, row, body.output(row), accessorName(plan, false), [receiver]);
						}
					case IrOpcode.FieldSet:
						var object = body.operand(row, 0), plan = find(body.valueType(object), body.symbol(row).name);
						if (plan != null) {
							var receiver = object, value = body.operand(row, 1);
							if (!EnumOf.enumEq(body.valueType(object), Obj(SymbolTable.intern(plan.owner))))
								receiver = linkUnary(block, row, IrOpcode.Upcast, "$optional-field-base",
									Obj(SymbolTable.intern(plan.owner)),
									object, 0);
							var unused = body.newValue("$optional-field-write", body.typeId(Void));
							replaceByCall(block, row, unused, accessorName(plan, true), [receiver, value]);
						}
					default:
				}
				row = following;
			}
		}
	}

	function accessor(plan:OptionalFieldPlan, write:Bool):IrFunction {
		var builder = new IrBuilder(),
			owner = builder.argument("owner", Obj(SymbolTable.intern(plan.owner)));
		if (write) {
			var value = builder.argument("value", plan.type);
			writeValue(builder, plan, owner, plan.type, [], value);
			builder.returnValue(builder.constVoid());
		} else
			builder.returnValue(readValue(builder, plan, owner, plan.type, []));
		return builder.finish(accessorName(plan, write), write ? Void : plan.type,
			OptionalField(Obj(SymbolTable.intern(plan.owner)), plan.field, [],
			write ? IrOptionalFieldRole.FieldWrite : IrOptionalFieldRole.FieldRead), null, true);
	}

	function readValue(builder:IrBuilder, plan:OptionalFieldPlan, owner:IrValue, type:IrType,
			path:Array<String>):IrValue {
		return switch type {
			case Nullable(Obj(nameSym)) if (isValue(nameSym.name())): var name = nameSym.name();
				var present = builder.fieldGet(owner, physical(plan, path, true), Bool),
					yes = builder.createBlock(),
					no = builder.createBlock(),
					done = builder.createBlock();
				builder.branch(present, yes, no);
				builder.select(no);
				var absentValue = builder.constNull(type),
					absentBlock = builder.currentBlock();
				builder.jump(done);
				builder.select(yes);
				var value = readValue(builder, plan, owner, Obj(SymbolTable.intern(name)), path),
					wrapped = builder.toDyn(value, type),
					presentBlock = builder.currentBlock();
				builder.jump(done);
				builder.select(done);
				builder.phi(type, [
					{block: absentBlock.id, value: absentValue},
					{block: presentBlock.id, value: wrapped}
				]);
			case Obj(nameSym) if (isValue(nameSym.name())): var name = nameSym.name();
				var value = builder.valueInit(name),
					object = objects.get(name);
				if (object == null)
					throw new InternalError('Missing value object "$name"');
				for (field in object.fields)
					builder.fieldSet(value, field.name,
						readValue(builder, plan, owner, IrTypeTools.valueType(field.type), path.concat([field.name])));
				value;
			default:
				builder.fieldGet(owner, physical(plan, path, false), type);
		};
	}

	function writeValue(builder:IrBuilder, plan:OptionalFieldPlan, owner:IrValue, type:IrType, path:Array<String>,
			value:IrValue):Void {
		switch type {
			case Nullable(Obj(nameSym)) if (isValue(nameSym.name())): var name = nameSym.name();
				var missing = builder.createBlock(),
					present = builder.createBlock(),
					done = builder.createBlock();
				builder.branch(builder.equal(value, builder.constNull(type)), missing, present);
				builder.select(missing);
				zeroSlots(builder, plan, owner, path);
				builder.jump(done);
				builder.select(present);
				builder.fieldSet(owner, physical(plan, path, true), builder.constBool(true));
				writeValue(builder, plan, owner, Obj(SymbolTable.intern(name)), path,
					builder.safeCast(value, Obj(SymbolTable.intern(name))));
				builder.jump(done);
				builder.select(done);
			case Obj(nameSym) if (isValue(nameSym.name())): var name = nameSym.name();
				var object = objects.get(name);
				if (object == null)
					throw new InternalError('Missing value object "$name"');
				for (field in object.fields)
					writeValue(builder, plan, owner, IrTypeTools.valueType(field.type), path.concat([field.name]),
						builder.fieldGet(value, field.name, IrTypeTools.valueType(field.type)));
			default:
				builder.fieldSet(owner, physical(plan, path, false), value);
		}
	}

	function zeroSlots(builder:IrBuilder, plan:OptionalFieldPlan, owner:IrValue, prefix:Array<String>):Void {
		for (slot in plan.slots) {
			if (prefix.length > slot.path.length)
				continue;
			var within = true;
			for (index in 0...prefix.length)
				if (slot.path[index] != prefix[index])
					within = false;
			if (within)
				builder.fieldSet(owner, IrInlineValueLayout.slotName(plan.field, slot.path, slot.isPresence),
					IrInstructions.zero(builder, slot.type));
		}
	}

	function find(type:IrType, field:String):Null<OptionalFieldPlan> {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (name != null) {
			var plan = planFor(name, field);
			if (plan != null)
				return plan;
			var object = objects.get(name);
			name = object == null ? null : object.base;
		}
		return null;
	}

	function isValue(name:String):Bool {
		var object = objects.get(name);
		return object != null && object.isValue;
	}

	static function key(owner:String, field:String):String
		return owner.byteLength() + ":" + owner + ":" + field;

	/** Whether `name` is a slot of a value stored inline (`IrInlineValueLayout.slotName`), as this stage and the scalar flows name them. */
	public static function isSlotName(name:String):Bool
		return name.startsWith("$" + "inline:");

	public static function placeSetterName(owner:String, field:String, path:Array<String>):String {
		var name = "$optional-field:place-set:" + key(owner, field);
		for (part in path)
			name += ":" + part.byteLength() + ":" + part;
		return name;
	}

	public static function placeGetterName(owner:String, field:String, path:Array<String>):String {
		var name = "$optional-field:place-get:" + key(owner, field);
		for (part in path)
			name += ":" + part.byteLength() + ":" + part;
		return name;
	}

	public static function placeUnwrappedGetterName(owner:String, field:String, path:Array<String>):String
		return placeGetterName(owner, field, path) + ":unwrapped";

	/** What a place method's name starts with (`placeMethodName`), which `IrCallRequest.OptionalFieldMethod` decodes. */
	public static inline final METHOD_PREFIX = "$optional-field:method:";

	public static function placeMethodName(owner:String, field:String, path:Array<String>, method:String):String
		return METHOD_PREFIX + JsonText.strings([owner, field, method].concat(path));

	static function methodRequest(name:String):Null<OptionalMethodRequest>
		return switch IrSymbol.of(name).request {
			case OptionalFieldMethod(owner, field, method, path): {
				owner: owner,
				field: field,
				method: method,
				path: path
			};
			default:
				if (name.startsWith(METHOD_PREFIX))
					throw new InternalError('Invalid optional method specialization "$name"');
				null;
		};

	static function accessorName(plan:OptionalFieldPlan, write:Bool):String
		return "$optional-field:" + (write ? "set:" : "get:") + key(plan.owner, plan.field);

	static function physical(plan:OptionalFieldPlan, path:Array<String>, presence:Bool):String
		return IrInlineValueLayout.slotName(plan.field, path, presence);
}
