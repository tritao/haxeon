package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrReachability;

/**
 * Closed-world narrowing of erased slots to the one class that reaches them.
 *
 * A generic class that is not specialized holds its type parameter, and every generic class applied to it, as `Dynamic`
 * (`Node<T>.next` is `Dyn` in the shared body of `List<T>`), so each read of such a field is cast back. Where the whole program
 * is known, a flow-insensitive analysis finds the fields, parameters, results and values typed `Dyn` or `SharedRef` whose every
 * writer gives an instance of one class (or of its subclasses) or null, and types them as that class. The casts of their reads
 * then go, and so does the need for a class id on a class that is only ever held as itself (`WasmGcHeaderElision`).
 *
 * Wasm alone runs it (`WasmModulePipeline.narrowErasedSlots`): it takes reflective writes and dynamic calls to be instructions,
 * and HashLink's runtime does both by name itself, unseen here.
 *
 * A slot is narrowed only when every writer of it is an instruction this pass reads. Anything else leaves it `Dyn`: what a
 * native, a closure or an array gives, and the parameters and results of a function that something other than a direct or virtual
 * call may reach (a closure, a dispatch through an interface, a helper the module builder calls by name, the host, reflection).
 * Fields are written only by instructions, the reflection setters included, so a reflective write of anything makes the field
 * `Dyn`. Only the instructions of reachable functions count: an erased accessor that was inlined everywhere writes nothing. Each use of a narrowed value that wants something else converts it back with `ToDyn`, which keeps what the program does.
 *
 * Only a build of a whole program that no patch will follow may run it: the layouts it chooses are those of this program alone.
 */
class IrErasedSlotRefinement {
	/** Lattice: `NONE` is null alone, `TOP` anything, otherwise the index of a class. */
	static inline final NONE = -1;

	static inline final TOP = -2;
	static inline final CHECK_NULLABLE = "$checked-dynamic-cast:check-nullable";

	/** The members the module builder, the value equality or the printers call by name, with whatever they hold. */
	static final CALLED_BY_NAME = ["toString", "equals", "hash", "hashCode", "compare", "iterator", "hasNext", "next"];

	final program:IrProgram;
	final objects:IrObjectTable;

	/** The classes a slot may be narrowed to, and each one's index in this list by name. */
	final classes:Array<IrObject> = [];

	final classIndex:Map<String, Int> = [];

	/** By node: what reaches it, and the nodes it flows into. */
	final state:Array<Int> = [];

	final flows:Array<Null<Array<Int>>> = [];
	final pending:Array<Int> = [];

	/** By `declaring class` + field name: the node of an erased field. */
	final fieldNodes:Map<String, Int> = [];

	/** By function index: the node of each value, or -1 for a value that is no erased slot. */
	final valueNodes:Array<Array<Int>> = [];

	final functionIndex:Map<String, Int> = [];

	/** By function index: whether anything reaches it, as the module builder decides what to emit. */
	final live:Array<Bool> = [];

	/** By function index: the key of its family, the functions one virtual call may reach, which share parameters and results. */
	final family:Array<Int> = [];

	/** By family key: whether its parameters and result stay as declared, and their nodes. */
	final fixed:Array<Bool> = [];

	final called:Array<Bool> = [];
	final parameterNodes:Array<Array<Int>> = [];
	final resultNodes:Array<Int> = [];

	/** The value nodes of the function being rewritten. */
	var currentNodes:Array<Int> = [];

	/** By value of the function being rewritten, the type a `TypeValue` row gave it. */
	var typeValues:Map<Int, IrType> = [];

	function new(program:IrProgram) {
		this.program = program;
		objects = IrObjectTable.of([for (object in program.objects) object.name => object]);
		for (object in program.objects)
			if (narrowsTo(object)) {
				classIndex.set(object.name, classes.length);
				classes.push(object);
			}
	}

	/** The program with its erased slots narrowed; `program` itself when none can be. `roots` are the functions the host calls. */
	public static function run(program:IrProgram, roots:Array<String>):IrProgram {
		var pass = new IrErasedSlotRefinement(program);
		pass.collect(roots);
		pass.solve();
		return pass.rewrite();
	}

	static function narrowsTo(object:IrObject):Bool
		return !object.isValue && object.nativeLayout == null && object.boxedValue == null && object.inlineEnum == null
			&& object.optionalComponents == null && object.nullableResult == null;

	static inline function erased(type:IrType):Bool
		return type.match(Dyn | SharedRef);

	// The graph.

	function node(initial = NONE):Int {
		state.push(initial);
		flows.push(null);
		var id = state.length - 1;
		if (initial != NONE)
			pending.push(id);
		return id;
	}

	function flow(from:Int, into:Int):Void {
		var targets = flows[from];
		if (targets == null)
			flows[from] = targets = [];
		targets.push(into);
		if (state[from] != NONE)
			pending.push(from);
	}

	function reach(target:Int, value:Int):Void {
		var joined = join(state[target], value);
		if (joined != state[target]) {
			state[target] = joined;
			pending.push(target);
		}
	}

	function join(left:Int, right:Int):Int {
		if (left == NONE || left == right)
			return right;
		if (right == NONE)
			return left;
		if (left == TOP || right == TOP)
			return TOP;
		if (derives(classes[left].name, classes[right].name))
			return right;
		return derives(classes[right].name, classes[left].name) ? left : TOP;
	}

	function derives(name:String, base:String):Bool {
		var current = objects.get(name);
		while (current != null) {
			if (current.name == base)
				return true;
			current = current.base == null ? null : objects.get(current.base);
		}
		return false;
	}

	function solve():Void {
		var next = pending.pop();
		while (next != null) {
			var targets = flows[next];
			if (targets != null)
				for (target in targets)
					reach(target, state[next]);
			next = pending.pop();
		}
	}

	/** What a value of static type `type` can be. */
	function classOf(type:IrType):Int
		return switch type {
			case Obj(symbol): classIndex.get(symbol.name()) ?? TOP;
			default: TOP;
		};

	/** `into` takes value `value` of function `index`. */
	function write(index:Int, body:IrBody, value:IrValueId, into:Int):Void {
		var from = valueNodes[index][value];
		if (from >= 0)
			flow(from, into);
		else
			reach(into, classOf(body.valueType(value)));
	}

	// Collection.

	/** The declaring class and field of `name` on `type`, or null. */
	function fieldOf(type:IrType, name:String):Null<{owner:IrObject, field:IrObjectField}> {
		var current = switch type {
			case Obj(symbol): objects.get(symbol.name());
			default: null;
		};
		while (current != null) {
			for (field in current.fields)
				if (field.name == name)
					return {owner: current, field: field};
			current = current.base == null ? null : objects.get(current.base);
		}
		return null;
	}

	static inline function fieldKey(owner:String, name:String):String
		return owner + "\n" + name;

	/** The node of the erased field `name` of `type`, or -1 when the field is no erased slot. */
	function fieldNode(type:IrType, name:String):Int {
		var found = fieldOf(type, name);
		if (found == null || !erased(found.field.type) || !narrowsTo(found.owner) || found.field.nativeLayout != null)
			return -1;
		var key = fieldKey(found.owner.name, name), known = fieldNodes.get(key);
		if (known != null)
			return known;
		var made = node();
		fieldNodes.set(key, made);
		return made;
	}

	/** The function a virtual call of `method` on `type` names: that of the topmost class of its chain declaring it. */
	function methodTarget(type:IrType, method:String):Null<Int> {
		var current = switch type {
			case Obj(symbol): objects.get(symbol.name());
			default: null;
		}, found:Null<Int> = null;
		while (current != null) {
			for (entry in current.methods)
				if (entry.name == method) {
					var index = functionIndex.get(entry.functionName.name);
					if (index != null)
						found = family[index];
				}
			current = current.base == null ? null : objects.get(current.base);
		}
		return found;
	}

	function root(index:Int):Int {
		while (family[index] != index) {
			family[index] = family[family[index]];
			index = family[index];
		}
		return index;
	}

	function makeFamilies():Void {
		var functions = program.functions;
		for (index in 0...functions.length) {
			functionIndex.set(functions[index].name, index);
			family.push(index);
		}
		for (object in program.objects)
			for (method in object.methods) {
				var own = functionIndex.get(method.functionName.name);
				if (own == null)
					continue;
				var current = object.base == null ? null : objects.get(object.base);
				while (current != null) {
					for (entry in current.methods)
						if (entry.name == method.name) {
							var other = functionIndex.get(entry.functionName.name);
							if (other != null)
								family[root(own)] = root(other);
						}
					current = current.base == null ? null : objects.get(current.base);
				}
			}
		for (index in 0...functions.length)
			family[index] = root(index);
	}

	static function plainKind(kind:IrFunctionKind):Bool
		return switch kind {
			case Ordinary | GenericSpecialization(_) | DefaultArgumentsEntry | FreshArguments(_)
				| NullableScalarArguments(_): true;
			case ScalarArguments(_, declaration) | OptionalScalar(_, declaration): plainKind(declaration);
			default: false;
		};

	/** The method names of the interfaces `object` and its bases implement. */
	function interfaceMethods(object:IrObject, interfaces:Map<String, IrInterface>):Map<String, Bool> {
		var names:Map<String, Bool> = [],
			seen:Map<String, Bool> = [],
			pendingNames:Array<String> = [],
			current:Null<IrObject> = object;
		while (current != null) {
			for (name in current.interfaces)
				pendingNames.push(name);
			current = current.base == null ? null : objects.get(current.base);
		}
		var next = pendingNames.pop();
		while (next != null) {
			var found = seen.exists(next) ? null : interfaces.get(next);
			seen.set(next, true);
			if (found != null) {
				for (method in found.methods)
					names.set(method.name, true);
				for (base in found.bases)
					pendingNames.push(base);
			}
			next = pendingNames.pop();
		}
		return names;
	}

	/** What follows the last `.` of `name`. */
	static function memberName(name:String):String {
		var parts = name.split(".");
		return parts[parts.length - 1];
	}

	/** The families whose parameters and results something outside the direct and virtual calls may give or take. */
	function fixFamilies(roots:Array<String>):Void {
		var functions = program.functions;
		for (_ in 0...functions.length) {
			fixed.push(false);
			called.push(false);
		}
		function fix(name:String):Void {
			var index = functionIndex.get(name);
			if (index != null)
				fixed[family[index]] = true;
		}
		var createsByReflection = program.natives.any(native -> native.symbol.startsWith("__type_class_create"));
		for (index in 0...functions.length) {
			var fn = functions[index], member = memberName(fn.name);
			if (!plainKind(fn.kind) || fn.retention == Expose || CALLED_BY_NAME.indexOf(member) >= 0
				|| (createsByReflection && member == "new"))
				fixed[family[index]] = true;
		}
		for (name in roots)
			fix(name);
		fix(program.entryPoint);
		fix("__init");
		fix("__entry");
		var main = program.mainFunction;
		if (main != null)
			fix(main);
		for (native in program.natives) {
			var dependencies = native.generatedFunctionDependencies;
			if (dependencies != null)
				for (name in dependencies)
					fix(name);
		}
		var interfaces = [for (entry in program.interfaces) entry.name => entry];
		for (object in program.objects) {
			var inherited = interfaceMethods(object, interfaces), current:Null<IrObject> = object;
			while (current != null) {
				for (method in current.methods)
					if (inherited.exists(method.name))
						fix(method.functionName.name);
				current = current.base == null ? null : objects.get(current.base);
			}
		}
		for (index in 0...functions.length) {
			if (!live[index])
				continue;
			var body = functions[index].encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						fix(body.symbol(row).name);
					case IrOpcode.Call:
						var callee = functionIndex.get(body.symbol(row).name);
						if (callee != null)
							called[family[callee]] = true;
					default:
				}
		}
		for (index in 0...functions.length) {
			if (!live[index])
				continue;
			var body = functions[index].encodedBody();
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.MethodCall) {
					var target = methodTarget(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (target != null)
						called[target] = true;
				}
		}
		// The members of one family must agree on their signature, or none of them changes.
		for (index in 0...functions.length) {
			var key = family[index];
			if (key == index)
				continue;
			var own = functions[index], other = functions[key];
			if (own.arguments.length != other.arguments.length || !sameType(own.result, other.result))
				fixed[key] = true;
			else
				for (argument in 1...own.arguments.length)
					if (!sameType(own.arguments[argument].type, other.arguments[argument].type))
						fixed[key] = true;
		}
	}

	static function sameType(left:IrType, right:IrType):Bool
		return compiler.ir.IrTypeIdentity.same(left, right);

	function collect(roots:Array<String>):Void {
		var functions = program.functions,
			reachable = IrReachability.withGeneratedRuntimeRoots(program, program.entryPoint,
				[for (name in roots.concat(["__init", program.mainFunction ?? program.entryPoint]))
				if (program.functions.any(fn -> fn.name == name)) name]);
		for (fn in functions)
			live.push(reachable.exists(fn.symbol.symbolId()));
		makeFamilies();
		fixFamilies(roots);
		for (_ in 0...functions.length) {
			parameterNodes.push([]);
			resultNodes.push(-1);
		}
		// A family that no call is seen to reach may be reached by name: its parameters are then anything.
		for (index in 0...functions.length) {
			var fn = functions[index],
				key = family[index],
				open = !fixed[key] && called[key],
				parameters = parameterNodes[key];
			for (argument in 0...fn.arguments.length)
				if (argument >= parameters.length)
					parameters.push(erased(fn.arguments[argument].type) ? node(open ? NONE : TOP) : -1);
			if (resultNodes[key] < 0 && erased(fn.result))
				resultNodes[key] = node(fixed[key] ? TOP : NONE);
		}
		for (index in 0...functions.length) {
			var body = functions[index].encodedBody(), nodes = [for (_ in 0...body.valueLimit()) -1];
			valueNodes.push(nodes);
			for (value in 0...body.valueLimit()) {
				var id = IrValueId.of(value);
				if (body.hasValue(id) && erased(body.valueType(id)))
					nodes[value] = node();
			}
		}
		for (index in 0...functions.length)
			collectFunction(index);
	}

	function collectFunction(index:Int):Void {
		var body = functions(index).encodedBody(),
			nodes = valueNodes[index],
			key = family[index],
			defined = [for (_ in 0...body.valueLimit()) false];
		for (argument in 0...body.argumentCount()) {
			var value = body.argument(argument);
			defined[value] = true;
			if (nodes[value] >= 0)
				flow(parameterNodes[key][argument], nodes[value]);
		}
		// What is never run writes no field, parameter or result, but reads them as anything else does.
		var writes = live[index];
		for (row in body.rows()) {
			var out = body.output(row), target = -1;
			if ((out:Int) >= 0 && body.hasValue(out)) {
				defined[out] = true;
				target = nodes[out];
			}
			switch body.opcode(row) {
				case IrOpcode.ConstNull:
				case IrOpcode.ToDyn, IrOpcode.SafeCast:
					if (target >= 0)
						write(index, body, body.operand(row, 0), target);
				case IrOpcode.Phi:
					if (target >= 0)
						for (input in 0...body.operandCount(row))
							write(index, body, body.operand(row, input), target);
				case IrOpcode.FieldGet:
					if (target >= 0) {
						var field = fieldNode(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						if (field >= 0)
							flow(field, target);
						else
							reach(target, TOP);
					}
				case IrOpcode.FieldSet:
					var field = fieldNode(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (field >= 0 && writes)
						write(index, body, body.operand(row, 1), field);
				case IrOpcode.StructureSet:
					if (writes)
						spoilFields(body.symbol(row).name);
					if (target >= 0)
						reach(target, TOP);
				case IrOpcode.Return:
					var result = resultNodes[key];
					if (result >= 0 && writes && body.operandCount(row) > 0)
						write(index, body, body.operand(row, 0), result);
				case IrOpcode.Call:
					var callee = functionIndex.get(body.symbol(row).name);
					if (callee == null) {
						if (target >= 0)
							reach(target, TOP);
					} else
						collectCall(index, body, row, family[callee], 0, target);
				case IrOpcode.MethodCall:
					var callee = methodTarget(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (callee == null) {
						if (target >= 0)
							reach(target, TOP);
					} else
						collectCall(index, body, row, callee, 0, target);
				default:
					if (target >= 0)
						reach(target, TOP);
			}
		}
		// A value no row defines (a trap's, a split's) can hold anything.
		for (value in 0...nodes.length)
			if (nodes[value] >= 0 && !defined[value])
				reach(nodes[value], TOP);
	}

	inline function functions(index:Int):IrFunction
		return program.functions[index];

	function collectCall(index:Int, body:IrBody, row:Int, key:Int, from:Int, target:Int):Void {
		var parameters = parameterNodes[key];
		for (argument in from...body.operandCount(row))
			if (live[index] && argument < parameters.length && parameters[argument] >= 0)
				write(index, body, body.operand(row, argument), parameters[argument]);
		if (target >= 0) {
			var result = resultNodes[key];
			if (result >= 0)
				flow(result, target);
			else
				reach(target, TOP);
		}
	}

	function spoilFields(name:String):Void {
		for (object in program.objects)
			for (field in object.fields)
				if (field.name == name && erased(field.type) && narrowsTo(object)) {
					var key = fieldKey(object.name, name), known = fieldNodes.get(key);
					if (known == null)
						fieldNodes.set(key, node(TOP));
					else
						reach(known, TOP);
				}
	}

	// Rewriting.

	/** The type a node is narrowed to, or null when it stays as it is. */
	function narrowed(id:Int):Null<IrType> {
		if (id < 0 || state[id] < 0)
			return null;
		return Obj(SymbolTable.intern(classes[state[id]].name));
	}

	function rewrite():IrProgram {
		var anything = false;
		for (value in state)
			if (value >= 0) {
				anything = true;
				break;
			}
		if (!anything)
			return program;
		var result = new IrProgram(program.entryPoint).keepFacts(program);
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.objects = [for (object in program.objects)
			IrObjectTools.withFields(object, [for (field in object.fields) {
				var known = fieldNodes.get(fieldKey(object.name, field.name)),
					type = known == null ? null : narrowed(known);
				type == null ? field : {name: field.name, type: type, nativeLayout: field.nativeLayout};
			}])];
		var builder = new IrBodyBuilder();
		result.functions = [for (index in 0...program.functions.length) rewriteFunction(index, builder)];
		return result;
	}

	/** Whether function `index` names a slot that changes. */
	function touches(index:Int):Bool {
		for (id in valueNodes[index])
			if (narrowed(id) != null)
				return true;
		var key = family[index];
		for (id in parameterNodes[key])
			if (narrowed(id) != null)
				return true;
		if (narrowed(resultNodes[key]) != null)
			return true;
		var body = program.functions[index].encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.FieldSet:
					var found = fieldOf(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (found != null && narrowedField(found.owner.name, found.field.name) != null)
						return true;
				case IrOpcode.Call:
					var callee = functionIndex.get(body.symbol(row).name);
					if (callee != null && narrowsParameter(family[callee]))
						return true;
				case IrOpcode.MethodCall:
					var callee = methodTarget(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (callee != null && narrowsParameter(callee))
						return true;
				default:
			}
		return false;
	}

	function narrowsParameter(key:Int):Bool {
		for (id in parameterNodes[key])
			if (narrowed(id) != null)
				return true;
		return false;
	}

	function narrowedField(owner:String, name:String):Null<IrType> {
		var known = fieldNodes.get(fieldKey(owner, name));
		return known == null ? null : narrowed(known);
	}

	function rewriteFunction(index:Int, builder:IrBodyBuilder):IrFunction {
		var fn = program.functions[index];
		if (!touches(index))
			return fn;
		var edit = IrBodyEdit.openCopy(fn.encodedBody(), builder),
			body = edit.acquire(builder),
			nodes = valueNodes[index],
			key = family[index];
		currentNodes = nodes;
		// By value that was erased and is not now, the type it had: every use of one is looked at below.
		var changed:Map<Int, IrType> = [];
		for (value in 0...nodes.length) {
			var type = narrowed(nodes[value]);
			if (type != null) {
				changed.set(value, body.valueType(IrValueId.of(value)));
				body.setValueType(IrValueId.of(value), body.typeId(type));
			}
		}
		var resultType = narrowed(resultNodes[key]);
		if (resultType != null)
			body.setResult(body.typeId(resultType));
		typeValues = [];
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.TypeValue)
				typeValues.set(body.output(row), body.typeOperand(row));
		var cursor = new IrBodyCursor(body);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				rewriteRow(body, cursor, block, row, key, changed);
				row = next;
			}
		}
		body.sweepAliases();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/**
	 * Operand `operand` of `row` as `expected`, converted before row `before` of block `block` where it is something else: a
	 * narrowed value back to `Dynamic`, a `Dynamic` that can only be null to the null of the class.
	 */
	function convert(body:IrBody, cursor:IrBodyCursor, block:Int, before:Int, row:Int, operand:Int, expected:IrType,
			changed:Map<Int, IrType>):Void {
		var value = body.operand(row, operand), type = body.valueType(value);
		if (sameType(type, expected))
			return;
		var opcode = IrOpcode.ToDyn, operands = [value];
		switch expected {
			case Obj(symbol):
				switch type {
					case Obj(actual) if (derives(actual.name(), symbol.name())):
						opcode = IrOpcode.Upcast;
					case Dyn, SharedRef if (nullOnly(body, value)):
						opcode = IrOpcode.ConstNull;
						operands = [];
					default:
						opcode = IrOpcode.SafeCast;
				}
			case Dyn, SharedRef:
				if (!changed.exists(value))
					return;
			default:
				return;
		}
		var made = cursor.value("narrowed", expected);
		cursor.at(block, before);
		cursor.emit(opcode, made, 0, operands);
		body.setOperand(row, operand, made);
	}

	/** Whether the value is one the analysis found nothing but null to reach. */
	function nullOnly(body:IrBody, value:IrValueId):Bool {
		var nodes = currentNodes;
		return (value:Int) < nodes.length && nodes[value] >= 0 && state[nodes[value]] == NONE;
	}

	function rewriteRow(body:IrBody, cursor:IrBodyCursor, block:Int, row:Int, key:Int, changed:Map<Int, IrType>):Void {
		var opcode = body.opcode(row), out = body.output(row);
		inline function operandChanged(operand:Int):Bool
			return changed.exists(body.operand(row, operand));
		/** Operand `operand` back to what it was, when it was narrowed. */
		function restoreOne(operand:Int):Void {
			var original = changed.get(body.operand(row, operand));
			if (original != null)
				convert(body, cursor, block, row, row, operand, original, changed);
		}
		/** Every narrowed operand from `from` back to what it was. */
		function restore(from:Int):Void
			for (operand in from...body.operandCount(row))
				restoreOne(operand);
		switch opcode {
			case IrOpcode.ToDyn, IrOpcode.SafeCast:
				var operand = body.operand(row, 0),
					from = body.valueType(operand),
					into = body.valueType(out);
				switch into {
					case Obj(target):
						switch from {
							case Obj(actual) if (changed.exists(out) || changed.exists(operand)):
								if (sameType(from, into)) {
									body.alias(out, operand);
									body.removeRow(block, row);
								} else if (derives(actual.name(), target.name()))
									cursor.replace(block, row, IrOpcode.Upcast, 0, [operand]);
								else
									restore(0);
							case Dyn, SharedRef if (changed.exists(out)):
								if (nullOnly(body, operand))
									cursor.replace(block, row, IrOpcode.ConstNull, 0, []);
								else
									cursor.replace(block, row, IrOpcode.SafeCast, 0, [operand]);
							default:
						}
					default:
						// A conversion to an erased type takes the object as it is; anything else wants the Dynamic it was.
						if (!erased(into))
							restore(0);
						else if (opcode == IrOpcode.SafeCast && operandChanged(0))
							cursor.replace(block, row, IrOpcode.ToDyn, 0, [operand]);
				}
			case IrOpcode.Phi:
				var type = body.valueType(out);
				for (input in 0...body.operandCount(row)) {
					var value = body.operand(row, input);
					if (sameType(body.valueType(value), type) || (!changed.exists(out) && !changed.exists(value)))
						continue;
					var predecessor = body.blockIndex(body.auxInt(row, input));
					if (predecessor < 0)
						throw new InternalError('IR phi of ${body.name} names a missing block');
					var end = body.terminatorRow(predecessor);
					// A trap entry stays the last row before its block's end.
					var before = body.firstRow(predecessor);
					while (before >= 0 && body.nextRow(before) != end)
						before = body.nextRow(before);
					if (before >= 0 && body.opcode(before) == IrOpcode.BeginTry)
						end = before;
					convert(body, cursor, predecessor, end, row, input, type, changed);
				}
			case IrOpcode.FieldGet:
				restore(body.operandCount(row));
			case IrOpcode.FieldSet:
				var found = fieldOf(body.valueType(body.operand(row, 0)), body.symbol(row).name),
					type = found == null ? null : narrowedField(found.owner.name, found.field.name);
				if (type != null)
					convert(body, cursor, block, row, row, 1, type, changed);
				else
					restoreOne(1);
			case IrOpcode.Return:
				if (body.operandCount(row) > 0) {
					var type = narrowed(resultNodes[key]);
					if (type != null)
						convert(body, cursor, block, row, row, 0, type, changed);
					else
						restore(0);
				}
			case IrOpcode.Call if (body.symbol(row).name == CHECK_NULLABLE):
				var value = body.operand(row, 0);
				if (changed.exists(value) && checksBaseOf(body, row, body.valueType(value)))
					body.removeRow(block, row);
				else
					restore(0);
			case IrOpcode.RefEqual if (sameClassOperands(body, row, changed)):
				// Two references of one class are compared as they are.
				cursor.replace(block, row, IrOpcode.Equal, 0, [body.operand(row, 0), body.operand(row, 1)]);
			case IrOpcode.Call:
				var callee = functionIndex.get(body.symbol(row).name);
				if (callee == null)
					restore(0);
				else
					rewriteCall(body, cursor, block, row, family[callee], 0, changed);
			case IrOpcode.MethodCall:
				var callee = methodTarget(body.valueType(body.operand(row, 0)), body.symbol(row).name);
				if (callee == null)
					restore(1);
				else
					rewriteCall(body, cursor, block, row, callee, 1, changed);
			case IrOpcode.Equal:
				// Two references against null need no conversion; any other comparison is made of what it was made of.
				for (side in 0...2) {
					var value = body.operand(row, side),
						other = body.operand(row, 1 - side);
					if (changed.exists(value) && erased(body.valueType(other)) && nullOnly(body, other))
						convert(body, cursor, block, row, row, 1 - side, body.valueType(value), changed);
				}
				if (!sameType(body.valueType(body.operand(row, 0)),
					body.valueType(body.operand(row, 1))))
					restore(0);
			default:
				restore(0);
		}
	}

	function rewriteCall(body:IrBody, cursor:IrBodyCursor, block:Int, row:Int, key:Int, from:Int,
			changed:Map<Int, IrType>):Void {
		var parameters = parameterNodes[key];
		for (argument in from...body.operandCount(row)) {
			var type = argument < parameters.length ? narrowed(parameters[argument]) : null;
			if (type != null)
				convert(body, cursor, block, row, row, argument, type, changed);
			else {
				var original = changed.get(body.operand(row, argument));
				if (original != null)
					convert(body, cursor, block, row, row, argument, original, changed);
			}
		}
	}

	/** Whether both operands of `row` are narrowed to one class. */
	function sameClassOperands(body:IrBody, row:Int, changed:Map<Int, IrType>):Bool {
		var left = body.operand(row, 0), right = body.operand(row, 1);
		return changed.exists(left) && changed.exists(right) && sameType(body.valueType(left), body.valueType(right));
	}

	/** Whether the checked cast of `row` is to a class that every instance of `type` is. */
	function checksBaseOf(body:IrBody, row:Int, type:IrType):Bool {
		var target = typeValues.get(body.operand(row, 1));
		return target != null && switch [type, target] {
			case [Obj(actual), Obj(base)]: derives(actual.name(), base.name());
			default: false;
		};
	}
}
