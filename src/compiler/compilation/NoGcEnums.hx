package compiler.compilation;

import compiler.Compiler;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.enums.IrInlineEnumEligibility;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.pipeline.IrProgramDeclarations;
import compiler.ir.pipeline.IrProgramInitializers;
import compiler.ir.pipeline.ProgramFacts;
import compiler.semantic.SemanticSignature;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;

/** What keeps an enum from being proven unboxed: the program may box it, or may not. */
private class NoGcUnproven extends haxe.Exception {}

/**
 * Proves from the typed program that its build keeps an enum with payloads unboxed, without lowering the program.
 *
 * A build decides it by what each function lets escape (`IrInlineEnumEligibility`). A function can only let an enum escape by a type
 * that leads to it: the enum, what holds it, and the classes, interfaces and closures such a value can be reached from. So the IR of
 * the functions that name such a type is made, and the build's own decision is asked of a program of them. Typed code names every
 * type its IR has values of, and holds more functions than the build reaches, so this program lets escape at least what the
 * build's does.
 *
 * Between the generated IR and its decision a build's passes add conversions of their own: for a generic class, an override with another
 * signature, a struct behind an interface, a structure read by name or printed, a test against the enum's type, and for every enum
 * where the program reads or makes enum values by reflection. Where a value that leads to the enum could meet one, nothing is
 * proven. The answer is "unboxed" or "not known", never "boxed".
 */
@:access(compiler.Compiler)
class NoGcEnums {
	/** Above this many functions to make IR of, lowering the program costs no more. */
	static inline final MOST = 3000;

	/**
	 * What the symbols of the runtime's reflection on types start with. The helpers of a program that uses it take and make values of
	 * every enum and call every constructor as `Dynamic`, but for the two that only name a class (`NAMING`).
	 */
	static inline final TYPE_NATIVES = "__type_";

	static final NAMING = [IrTypeDescriptors.CLASS_OF, IrTypeDescriptors.RESOLVE_CLASS];

	/**
	 * The library's own functions over those natives start with one of these. They are typed where anything else of their module is
	 * used, and a build lowers those the program reaches, which it does by a call typed code has: no pass makes one.
	 */
	static final REFLECTION = ["Type.", "runtime.EnumOf.", "runtime.ClassOf.", "runtime.TypeTest."];

	final host:Compiler;
	final typed:TypedProgram;
	final facts:ProgramFacts;
	final entry:Null<String>;
	final exports:Array<String>;
	final token:Null<CancellationToken>;
	final moduleNames:Array<String>;
	final functions:Map<String, TypedFunction> = [];
	final answers:Map<String, Bool> = [];

	/** Why the last enum was not proven. */
	public var reason(default, null):Null<String> = null;

	// The declarations of the program, lowered when the first enum is asked for.
	var ready = false;
	var bare:IrGenerator;
	var generator:IrGenerator;
	var objects:Array<IrObject> = [];
	var enums:Array<IrEnum> = [];
	var contracts:Array<IrInterface> = [];
	var statics:Array<IrStaticField> = [];
	var natives:Array<IrNative> = [];
	var cNatives:Array<IrCNative> = [];
	var planner:Null<IrInlineEnumLayout> = null;
	var reflects = false;

	/** Why no enum of the program can be proven, or null. */
	var hopeless:Null<String> = null;
	final objectsByName:Map<String, IrObject> = [];
	final classes:Map<String, TypedClass> = [];
	final interfaces:Map<String, TypedInterface> = [];

	// What leads to what: a node is a declaration by its name, or a function type by its id. A node's parents lead to it.
	final nodes:Map<String, Int> = [];
	final parents:Array<Array<Int>> = [];
	final names:Array<String> = [];

	/** The enums and structs that hold an enum or a struct in themselves, by the held one. */
	final holders:Map<String, Array<String>> = [];

	/** The functions and fields that name an enum other than by the type of a value, as a type test does: each with the enum's name. */
	final namesEnum:Map<String, Bool> = [];

	/** The types of a function's signature and body, by its name, each once. */
	final namedTypes:Map<String, Array<Int>> = [];

	/** `entry` is the entry point's function, `exports` are the functions a host calls. */
	public function new(host:Compiler, typed:TypedProgram, facts:ProgramFacts, moduleNames:Array<String>,
			entry:Null<String>, exports:Array<String>, token:Null<CancellationToken>) {
		this.host = host;
		this.typed = typed;
		this.facts = facts;
		this.moduleNames = moduleNames;
		this.entry = entry;
		this.exports = exports;
		this.token = token;
		bare = new IrGenerator(facts);
		generator = bare;
	}

	/** Whether the build of the program is known to keep the enum `name` unboxed. */
	public function unboxes(name:String):Bool {
		var known = answers.get(name);
		if (known != null)
			return known;
		var proven = try {
			prepare();
			prove(name);
		} catch (unproven:NoGcUnproven) {
			reason = unproven.message;
			false;
		} catch (error:InternalError) {
			// The typed program alone makes no IR of something in it: the build's does.
			reason = error.message;
			false;
		};
		answers.set(name, proven);
		return proven;
	}

	static function unproven(why:String):Dynamic
		throw new NoGcUnproven(why);

	/** Lowers the declarations and tells what leads to what. */
	function prepare():Void {
		if (ready) {
			var why = hopeless;
			if (why != null)
				unproven(why);
			return;
		}
		ready = true;
		for (module in moduleNames) {
			var state = host.modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn != null)
						functions.set(name, fn);
				}
		}
		for (fn in typed.functions)
			if (!functions.exists(fn.name))
				functions.set(fn.name, fn);
		for (fn in functions)
			if (fn.body == null && fn.releasedReaches != null)
				fail('"${fn.name}" has no typed body');
		for (declaration in typed.classes)
			classes.set(declaration.name, declaration);
		for (declaration in typed.interfaces)
			interfaces.set(declaration.name, declaration);
		objects = IrProgramDeclarations.objectsFrom(bare, typed);
		enums = IrProgramDeclarations.enumsFrom(bare, typed);
		contracts = IrProgramDeclarations.interfacesFrom(bare, typed);
		statics = IrProgramDeclarations.staticFieldsFrom(bare, typed, []);
		cNatives = IrProgramDeclarations.cNativesFrom(bare, typed);
		var layouts:Map<String, Bool> = [], types:Map<String, Bool> = [];
		for (native in host.natives.irNatives().concat(IrProgramDeclarations.nativesFrom(bare, typed)))
			if (IrObjectReflection.usesObjectLayouts([native]))
				layouts.set(native.name, true);
			else {
				natives.push(native);
				if (StringTools.startsWith(native.symbol, TYPE_NATIVES) && !NAMING.contains(native.symbol))
					types.set(native.name, true);
			}
		var declared:Map<String, Bool> = [for (declaration in typed.enums) declaration.name => true],
			library:Map<String, Bool> = [for (name => fn in functions) if (isReflection(fn)) name => true],
			callers:Map<String, Array<String>> = [];
		eachNaming(sought -> layouts.exists(sought) || types.exists(sought) || library.exists(sought)
			|| declared.exists(sought),
			(text, by, body) -> {
				if (declared.exists(text))
					namesEnum.set(by + "\n" + text, true);
				else if (!calls(body, text))
					return;
				else if (layouts.exists(text))
					reflects = true;
				else {
					var known = callers.get(text);
					if (known == null)
						callers.set(text, known = []);
					known.push(by);
				}
			});
		reflectsOnEnums([for (native in types.keys()) native], library, callers);
		if (reflects)
			natives.push({
				name: "__reflect_field",
				library: "haxeon_runtime",
				symbol: "__reflect_field",
				arguments: [Dyn, Bytes],
				result: Dyn
			});
		generator = bare.withObjects(objects);
		var canonical = [for (object in IrProgramDeclarations.objectsFrom(bare, typed,
			IrInlineEnumLayout.CANONICAL_ABI, true)) object.name => object];
		planner = new IrInlineEnumLayout(enums, objects, 64, IrValueLaneTarget.HashLink,
			[for (object in objects) canonical.get(object.name) ?? object]);
		link();
	}

	/** Whether `fn` is one of the library's functions over the natives that only a call reaches (`REFLECTION`). */
	function isReflection(fn:TypedFunction):Bool
		return (fn.isStatic || fn.owner == null) && fn.isKept != true && fn.isExposed != true
			&& !exports.contains(fn.name) && fn.name != entry
			&& Lambda.exists(REFLECTION, start -> StringTools.startsWith(fn.name, start));

	/** Fails when code outside the `library` over `natives` calls one of them, itself or through the library. */
	function reflectsOnEnums(natives:Array<String>, library:Map<String, Bool>,
			callers:Map<String, Array<String>>):Void {
		var work = natives.copy(), seen:Map<String, Bool> = [];
		while (true) {
			var called = work.pop();
			if (called == null)
				break;
			for (by in callers.get(called) ?? []) {
				if (!library.exists(by))
					fail('"$by" reflects on enums through "$called"');
				if (!seen.exists(by)) {
					seen.set(by, true);
					work.push(by);
				}
			}
		}
	}

	/** Fails for this enum and every other. */
	function fail(why:String):Void {
		hopeless = why;
		unproven(why);
	}

	/** Tells each name that `sought` asks for, with the function or the class whose field's initializer names it. */
	function eachNaming(sought:(String) -> Bool, tell:(String, String, TypedBody) -> Void):Void {
		function read(by:String, body:Null<TypedBody>):Void {
			if (body != null)
				for (text in body.strings)
					if (sought(text))
						tell(text, by, body);
		}
		for (unit => fn in functions)
			read(unit, fn.body);
		for (declaration in typed.classes)
			for (field in declaration.fields)
				read(declaration.name + "." + field.name, field.initializer);
	}

	/** Whether `body` calls the function `name`, or takes it as a value, and does not only hold its name as text. */
	static function calls(body:TypedBody, name:String):Bool {
		var found = false;
		body.reaches(called -> {
			if (called == name)
				found = true;
		}, _ -> {});
		return found;
	}

	function node(name:String):Int {
		var known = nodes.get(name);
		if (known != null)
			return known;
		var made = parents.length;
		nodes.set(name, made);
		parents.push([]);
		names.push(name);
		return made;
	}

	static inline function functionNode(id:Int):String
		return "function " + id;

	/** Records that `holder` leads to what `type` names. */
	function leads(holder:Int, type:IrType):Void
		switch type {
			case Enum(symbol), EnumTag(symbol), Obj(symbol), Virtual(symbol), Structure(symbol):
				parents[node(symbol.name())].push(holder);
			case Nullable(inner), Array(inner), Iterator(inner):
				leads(holder, inner);
			case Function(arguments, result):
				var name = functionNode(IrTypeIds.id(type)), fresh = !nodes.exists(name), called = node(name);
				parents[called].push(holder);
				if (fresh) {
					for (argument in arguments)
						leads(called, argument);
					leads(called, result);
				}
			default:
		}

	/** Records that a value of `holder` holds one of `type` in itself, or in its arrays or functions. */
	function holds(holder:String, type:IrType):Void
		switch type {
			case Enum(symbol), Obj(symbol):
				var held = holders.get(symbol.name());
				if (held == null)
					holders.set(symbol.name(), held = []);
				held.push(holder);
			case Nullable(inner), Array(inner), Iterator(inner):
				holds(holder, inner);
			case Function(arguments, result):
				for (argument in arguments)
					holds(holder, argument);
				holds(holder, result);
			default:
		}

	/** The edges the escape reach of a build follows (`IrEnumEscapeReach`), from what the typed program declares. */
	function link():Void {
		for (object in objects) {
			objectsByName.set(object.name, object);
			var from = node(object.name), base = object.base;
			for (field in object.fields) {
				var type = IrTypeTools.valueType(field.type);
				leads(from, type);
				if (object.isValue)
					holds(object.name, type);
			}
			for (method in object.methods) {
				var fn = functions.get(method.functionName.name);
				if (fn != null) {
					for (argument in fn.arguments)
						leads(from, bare.lowerType(argument.type));
					leads(from, bare.lowerResult(fn.result));
				}
			}
			if (base != null) {
				parents[node(base)].push(from);
				parents[from].push(node(base));
			}
			for (contract in object.interfaces)
				parents[from].push(node(contract));
		}
		for (contract in contracts)
			for (base in contract.bases)
				parents[node(contract.name)].push(node(base));
		for (declaration in typed.classes)
			for (field in declaration.fields)
				if (field.isStatic && !field.isInline)
					leads(node(declaration.name), bare.lowerType(field.type));
		for (declaration in enums)
			for (constructor in declaration.cases)
				for (parameter in constructor.params) {
					leads(node(declaration.name), parameter);
					holds(declaration.name, parameter);
				}
	}

	/** Proves that the build keeps the enum `name` unboxed, or fails. */
	function prove(name:String):Bool {
		var layout = planner;
		if (layout == null || layout.shape(name) == null)
			unproven('"$name" has no inline layout');
		var reach = new NoGcEnumReach(name, nodes, parents, holders),
			made:Array<IrFunction> = [],
			taken:Map<String, Bool> = [],
			grown = true;
		while (grown) {
			grown = false;
			for (unit => fn in functions) {
				if (taken.exists(unit) || !(namesEnum.exists(unit + "\n" + name) || leadsThere(reach, fn)))
					continue;
				taken.set(unit, true);
				// An empty body is none; a function that returns a value without one is only declared.
				if (fn.body == null && !bare.lowerType(fn.result).match(Void))
					continue;
				if (made.length == MOST)
					unproven('"$name" is reached from most of the program');
				var active = token;
				if (active != null)
					active.check();
				var lowered = generator.generateFunction(fn);
				made.push(lowered);
				if (read(reach, lowered))
					grown = true;
			}
		}
		for (declaration in typed.classes)
			for (field in declaration.fields) {
				if (!field.isStatic || field.isInline || !TypedAstTools.hasInitializer(field))
					continue;
				var body = field.initializer;
				if (body == null)
					unproven('"${declaration.name}.${field.name}" has no typed initializer');
				else if (reach.leads(bare.lowerType(field.type)) || namesType(reach, body)
					|| namesEnum.exists(declaration.name + "." + field.name + "\n" + name)) {
					var probe = IrProgramInitializers.staticInitializerProbe(generator, declaration, field);
					made.push(probe);
					if (read(reach, probe))
						unproven('"${declaration.name}.${field.name}" holds a closure');
				}
			}
		for (index in 0...names.length)
			if (reach.reaches(index))
				declared(reach, names[index]);
		return decide(name, made);
	}

	function leadsThere(reach:NoGcEnumReach, fn:TypedFunction):Bool {
		var owner = fn.physicalOwner ?? fn.owner;
		if (owner != null) {
			var at = nodes.get(owner);
			if (at != null && reach.reaches(at))
				return true;
		}
		var types = namedTypes.get(fn.name);
		if (types == null) {
			var found:Array<Int> = [], seen:Map<Int, Bool> = [];
			function add(type:compiler.types.Type.CompilerType):Void {
				var id = IrTypeIds.id(bare.lowerType(type));
				if (!seen.exists(id)) {
					seen.set(id, true);
					found.push(id);
				}
			}
			for (argument in fn.arguments)
				add(argument.type);
			add(fn.result);
			var body = fn.body;
			if (body != null)
				for (type in body.types)
					add(type);
			namedTypes.set(fn.name, types = found);
		}
		for (id in types)
			if (reach.leadsById(id))
				return true;
		return false;
	}

	function namesType(reach:NoGcEnumReach, body:TypedBody):Bool {
		for (type in body.types)
			if (reach.leads(bare.lowerType(type)))
				return true;
		return false;
	}

	/**
	 * Fails where `fn` does with a value that leads to the enum what a pass before the decision rewrites. Returns whether a closure it
	 * makes adds to what leads there.
	 */
	function read(reach:NoGcEnumReach, fn:IrFunction):Bool {
		var body = fn.encodedBody(), grown = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), output = body.output(row), held = false, led = false;
				if (output.exists()) {
					var type = body.valueType(output);
					held = reach.isHeld(type);
					led = reach.leads(type);
					switch type {
						case Obj(symbol) if (!objectsByName.exists(symbol.name())):
							unproven('"${fn.name}" makes a "${symbol.name()}" the typed program does not declare');
						default:
					}
				}
				for (index in 0...body.operandCount(row)) {
					var type = body.valueType(body.operand(row, index));
					held = held || reach.isHeld(type);
					led = led || reach.leads(type);
				}
				switch opcode {
					case IrOpcode.StructureGet, IrOpcode.StructureSet, IrOpcode.TypeDescriptor if (led):
						unproven('"${fn.name}" reads a structure that leads to it');
					case IrOpcode.TypeValue if (reach.isHeld(IrTypeIds.type(body.aux(row)))):
						unproven('"${fn.name}" uses its type as a value');
					case IrOpcode.InstanceClosure:
						if (reach.closes(body.valueTypeId(output), body.valueType(body.operand(row, 0))))
							grown = true;
					case IrOpcode.Call if (led && StringTools.startsWith(body.symbol(row).name, "$generic-erased:")):
						unproven('"${fn.name}" calls a generic function that is erased');
					default:
				}
				if (held && !keeps(opcode, opcode == IrOpcode.Call ? body.symbol(row) : null))
					unproven('"${fn.name}" uses a value of it in another way');
				row = body.nextRow(row);
			}
		}
		return grown;
	}

	/** Whether an instruction only moves the enums in its values, or takes them apart, so that no pass turns it to anything else. */
	function keeps(opcode:IrOpcode, callee:Null<compiler.ir.IrSymbol>):Bool
		return switch opcode {
			case IrOpcode.Phi, IrOpcode.ConstNull, IrOpcode.Return, IrOpcode.MakeEnum, IrOpcode.EnumIndex,
				IrOpcode.EnumField, IrOpcode.FieldGet, IrOpcode.FieldSet, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.GlobalGet, IrOpcode.GlobalSet, IrOpcode.MethodCall, IrOpcode.Equal: true;
			case IrOpcode.Call: callee != null && callee.intrinsic() == IrIntrinsic.NotIntrinsic
				&& functions.exists(callee.name);
			default: false;
		};

	/** Fails where the declaration `name`, which leads to the enum, is one a pass gives other forms. */
	function declared(reach:NoGcEnumReach, name:String):Void {
		var object = objectsByName.get(name), declaration = classes.get(name);
		if (object == null)
			return;
		if (facts.observableClassFieldCount(name) != null)
			unproven('"$name" is observable');
		if (SemanticSignature.isAnonymousName(name))
			unproven('structure "$name" leads to it');
		if (declaration == null)
			return;
		var parameters = declaration.genericParameters;
		if (declaration.specializationOrigin != null || (parameters != null && parameters.length > 0))
			unproven('"$name" is generic');
		if (object.isValue && object.interfaces.length > 0)
			unproven('"$name" is a struct with an interface');
		for (method in object.methods) {
			var fn = functions.get(method.functionName.name);
			if (fn == null)
				continue;
			var fnName = fn.name, signature = signatureOf(fn), led = reach.leadsById(signature);
			overridden(declaration, method.name, other -> {
				if (other != signature && (led || reach.leadsById(other)))
					unproven('"$fnName" overrides another signature');
			});
		}
	}

	function signatureOf(fn:TypedFunction):Int
		return IrTypeIds.id(Function([for (argument in fn.arguments) bare.lowerType(argument.type)],
			bare.lowerResult(fn.result)));

	/** Tells the signatures `method` has in the bases and interfaces of `declaration`. */
	function overridden(declaration:TypedClass, method:String, tell:(Int) -> Void):Void {
		var work:Array<String> = declaration.interfaces.copy(), base = declaration.base;
		while (base != null) {
			var above = classes.get(base), object = objectsByName.get(base);
			if (above == null || object == null)
				break;
			for (inherited in object.methods)
				if (inherited.name == method) {
					var fn = functions.get(inherited.functionName.name);
					if (fn != null)
						tell(signatureOf(fn));
				}
			for (contracted in above.interfaces)
				work.push(contracted);
			base = above.base;
		}
		while (true) {
			var contracted = work.pop();
			if (contracted == null)
				break;
			var contract = interfaces.get(contracted);
			if (contract == null)
				continue;
			for (promised in contract.methods)
				if (promised.name == method)
					tell(IrTypeIds.id(Function([for (argument in promised.arguments) bare.lowerType(argument)],
						bare.lowerResult(promised.result))));
			for (above in contract.bases)
				work.push(above);
		}
	}

	/** Asks the build's decision of the program of `made`. */
	function decide(name:String, made:Array<IrFunction>):Bool {
		var layout = planner;
		if (layout == null)
			return false;
		var program = new IrProgram(entry ?? "");
		program.functions = made;
		program.objects = objects;
		program.interfaces = contracts;
		program.enums = enums;
		program.staticFields = statics;
		program.cNatives = cNatives;
		program.natives = natives.copy();
		// What a host is given or gives escapes as a native's arguments do.
		for (exported in exports) {
			var fn = functions.get(exported);
			if (fn != null)
				program.natives.push({
					name: "haxeon_no_gc:exported:" + exported,
					library: "",
					symbol: "",
					arguments: [for (argument in fn.arguments) bare.lowerType(argument.type)],
					result: bare.lowerResult(fn.result)
				});
		}
		var decided = new IrInlineEnumEligibility(program, layout,
			IrProgramAssembler.reflectableObjectsFrom(typed));
		if (!decided.allowed.exists(name))
			unproven(decided.reasons.get(name) ?? "it escapes");
		return true;
	}
}

/** What leads to one enum: by its value (`isHeld`), or by a reference to something from which it can be reached (`leads`). */
private class NoGcEnumReach {
	final nodes:Map<String, Int>;
	final parents:Array<Array<Int>>;
	final reached:Map<Int, Bool> = [];
	final held:Map<String, Bool> = [];
	final ledTypes:Map<Int, Bool> = [];
	final heldTypes:Map<Int, Bool> = [];

	public function new(name:String, nodes:Map<String, Int>, parents:Array<Array<Int>>,
			holders:Map<String, Array<String>>) {
		this.nodes = nodes;
		this.parents = parents;
		var at = nodes.get(name);
		if (at != null)
			mark(at);
		var work = [name];
		held.set(name, true);
		while (true) {
			var next = work.pop();
			if (next == null)
				break;
			for (holder in holders.get(next) ?? [])
				if (!held.exists(holder)) {
					held.set(holder, true);
					work.push(holder);
				}
		}
	}

	function mark(from:Int):Void {
		var work = [from];
		reached.set(from, true);
		while (true) {
			var next = work.pop();
			if (next == null)
				break;
			for (parent in parents[next])
				if (!reached.exists(parent)) {
					reached.set(parent, true);
					work.push(parent);
				}
		}
	}

	public function reaches(node:Int):Bool
		return reached.exists(node);

	public function leads(type:IrType):Bool
		return leadsById(IrTypeIds.id(type));

	/** Whether a value of the type `id` leads to the enum. */
	public function leadsById(id:Int):Bool {
		var known = ledTypes.get(id);
		if (known != null)
			return known;
		var led = leadsNow(IrTypeIds.type(id));
		ledTypes.set(id, led);
		return led;
	}

	function leadsNow(type:IrType):Bool
		return switch type {
			case Enum(symbol), EnumTag(symbol), Obj(symbol), Virtual(symbol),
				Structure(symbol): isMarked(symbol.name());
			case Nullable(inner), Array(inner), Iterator(inner): leads(inner);
			case Function(arguments, result): isMarked(@:privateAccess NoGcEnums.functionNode(IrTypeIds.id(type)))
				|| leads(result) || Lambda.exists(arguments, leads);
			default: false;
		};

	function isMarked(name:String):Bool {
		var at = nodes.get(name);
		return at != null && reached.exists(at);
	}

	/** Whether a value of `type` holds the enum in itself, or in its arrays or functions. */
	public function isHeld(type:IrType):Bool {
		var id = IrTypeIds.id(type), known = heldTypes.get(id);
		if (known != null)
			return known;
		var holds = switch type {
			case Enum(symbol), Obj(symbol): held.exists(symbol.name());
			case Nullable(inner), Array(inner), Iterator(inner): isHeld(inner);
			case Function(arguments, result): isHeld(result) || Lambda.exists(arguments, isHeld);
			default: false;
		};
		heldTypes.set(id, holds);
		return holds;
	}

	/** Takes in a closure of the type `closure` over `receiver`: a call of the one reaches the other. Returns whether more leads to the enum now. */
	public function closes(closure:Int, receiver:IrType):Bool {
		if (!leads(receiver) || leadsById(closure))
			return false;
		var name = @:privateAccess NoGcEnums.functionNode(closure), at = nodes.get(name);
		if (at == null) {
			at = parents.length;
			nodes.set(name, at);
			parents.push([]);
		}
		mark(at);
		ledTypes.clear();
		return true;
	}
}
