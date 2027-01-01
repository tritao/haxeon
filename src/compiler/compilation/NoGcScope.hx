package compiler.compilation;

import compiler.CompilerBase;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.IrPipeline;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.pipeline.IrProgramDeclarations;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.TargetProfile;
import compiler.semantic.GeneratedNames;
import compiler.semantic.SemanticProgram;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.analysis.NoReturnDeclarations;

/** What the islands say on their own (`NoGcScope.judge`). */
enum NoGcScopeVerdict {
	/** None allocates, in a build of any program they are in as they are in this one. */
	Clean;

	/**
	 * One allocates, which is an error if the program reaches it; when not `sure`, only as long as the program keeps in an object
	 * the enums it did.
	 */
	Fails(errors:Array<Diagnostic>, sure:Bool);

	/** What decides it is outside the islands: the program has to be lowered. */
	Depends(what:String);
}

/** What keeps the islands from being judged alone. */
private class NoGcOutside extends Exception {}

/**
 * The `@:noGc` functions of an analysed program as a program of their own: they, what they call and the types those name, lowered
 * from the bodies the analysis typed and optimized as a build optimizes them. An island calls islands and generated code alone
 * (`NoGcIslands`), so this is a few functions however large the program is.
 *
 * The optimizer decides from its callees how a function takes and returns structs and what is inlined in it, so an island comes out
 * the same here as in its program, but where other code has a say:
 *
 * - An enum with payloads is unboxed only if nothing in the program lets it escape, which is asked of the program (`NoGcEnums`).
 * - A call that classes override, or through an interface, may be of each class's method. Those are islands too, so the classes are
 *   taken in and the call stays one.
 * - A function that takes or returns a struct or a nullable number has another form where it is used as a value or called through its
 *   class's table. Whether the build reaches such a use is not known, so the islands are judged with it and without it.
 *
 * Where it does not tell even so (an enum nothing is known of, a generic class or a struct behind such a call, two answers that differ)
 * the program is lowered whole (`NoGcCheck.wholeProgram`).
 *
 * Nothing of it is kept.
 */
@:access(compiler.Compiler)
class NoGcScope {
	/** What starts the names of the functions made here. */
	static inline final PREFIX = "haxeon_no_gc:";

	static inline final MAIN = PREFIX + "main";

	final host:CompilerBase;
	final typed:TypedProgram;
	final semantic:SemanticProgram;
	final facts:ProgramFacts;
	final exports:Array<String>;
	/** Whether the program unboxes an enum with payloads, or null when it is not known (`NoGcCheck`). */
	final unboxes:(String) -> Null<Bool>;

	final token:Null<CancellationToken>;

	/** Whether the uses of the islands as values and through their classes' tables are taken in. */
	final withUses:Bool;

	/** Whether there is such a use of a function that has another form for it. */
	var hasUses = false;

	/** Whether an island calls a method that a class may override: the build may make fewer classes than this. */
	var dispatches = false;

	/** Whether an island names an enum the program is known to unbox. */
	var usesUnboxed = false;

	/** The other enums with payloads the islands name, which the program is known to keep in objects. */
	final boxed:Map<String, Bool> = [];

	/** The generator that knows no object, which makes them (`IrGenerator.withObjects`). */
	final bare:IrGenerator;

	/** The program's typed functions and declarations, by name, and the classes and interfaces directly below each. */
	final functions:Map<String, TypedFunction> = [];

	final classes:Map<String, TypedClass>;
	final enums:Map<String, TypedEnum>;
	final interfaces:Map<String, TypedInterface>;
	final below:Map<String, Array<String>> = [];

	// What the islands' program has so far, by name.
	final generated:Map<String, IrFunction> = [];
	final objects:Map<String, {object:IrObject, canonical:IrObject}> = [];
	final usedEnums:Map<String, IrEnum> = [];
	final usedInterfaces:Map<String, TypedInterface> = [];
	final calledNatives:Map<String, Bool> = [];
	final staticOwners:Map<String, Bool> = [];

	/** The methods called through a table, by the class or interface and the name, and those of them that only other code calls. */
	final tables:Map<String, {owner:IrType, method:String, signature:IrType}> = [];

	final outsideTables:Map<String, Bool> = [];

	/** The functions with another form that are used as a value. */
	final values:Map<String, Bool> = [];

	/** The classes to make an object of, so that calls through a table may be of their methods. */
	final instantiated:Map<String, Bool> = [];

	/** The islands the build does not have (`uncalled`). */
	final without:Map<String, Bool>;

	/** The functions to generate. */
	final work:Array<TypedFunction> = [];

	/** The generator that knows `objects`, or null since one was added. */
	var generator:Null<IrGenerator> = null;

	function new(host:CompilerBase, typed:TypedProgram, semantic:SemanticProgram, facts:ProgramFacts,
			exports:Array<String>, @:escaping unboxes:(String) -> Null<Bool>, withUses:Bool,
			without:Map<String, Bool>, token:Null<CancellationToken>) {
		this.host = host;
		this.without = without;
		this.typed = typed;
		this.semantic = semantic;
		this.facts = facts;
		this.exports = exports;
		this.unboxes = unboxes;
		this.withUses = withUses;
		this.token = token;
		bare = new IrGenerator(facts);
		classes = IrProgramAssembler.classesByName(typed);
		enums = [for (declaration in typed.enums) declaration.name => declaration];
		interfaces = [for (declaration in typed.interfaces) declaration.name => declaration];
		for (declaration in typed.classes) {
			var base = declaration.base;
			if (base != null)
				addBelow(base, declaration.name);
			for (contract in declaration.interfaces)
				addBelow(contract, declaration.name);
		}
		for (declaration in typed.interfaces)
			for (base in declaration.bases)
				addBelow(base, declaration.name);
	}

	function addBelow(above:String, name:String):Void {
		var known = below.get(above);
		if (known == null)
			below.set(above, known = []);
		known.push(name);
	}

	/**
	 * Judges the islands of `moduleNames`, which `host` analysed without errors, in a program that exports `exports` and unboxes the
	 * enums `unboxes` tells; `entry` is its entry point's function. Where not all of them pass, those nothing calls are left out.
	 */
	public static function judge(host:CompilerBase, moduleNames:Array<String>, entry:Null<String>,
			exports:Array<String>,
			@:escaping unboxes:(String) -> Null<Bool>, token:Null<CancellationToken>):NoGcScopeVerdict {
		var typed = host.state.lastTypedProgram,
			facts = host.state.lastProgramFacts,
			semantic = host.state.semanticProgram,
			instrumented = host.defines.get("haxeon-instrument");
		if (typed == null || facts == null || semantic == null)
			return Depends("the session keeps no typed program");
		// Structs leave their objects in a Wasm backend's own layer, which lays out a program.
		if (host.isWasmTarget())
			return Depends("the target's backend audits");
		if (instrumented != null && instrumented != "0")
			return Depends("the build is instrumented");
		var program = typed, meaning = semantic, known = facts;
		function judged(without:Map<String, Bool>):NoGcScopeVerdict {
			var used = new NoGcScope(host, program, meaning, known, exports, unboxes, true, without, token),
				first = used.verdict(moduleNames);
			if (!used.hasUses || first.match(Depends(_)))
				return first;
			var unused = new NoGcScope(host, program, meaning, known, exports, unboxes, false, without, token);
			return agreed(first, unused.verdict(moduleNames));
		}
		var all = judged([]);
		if (all.match(Clean))
			return all;
		var unneeded = uncalled(host, typed, moduleNames, entry, exports);
		return Maps.isEmpty(unneeded) ? all : judged(unneeded);
	}

	/**
	 * The project's islands that no build of the program has: neither is one kept, exported or a method of an object, nor does other
	 * typed code name it, but for such an island. A build lowers what its entry reaches, which it does by names typed code has.
	 */
	static function uncalled(host:CompilerBase, typed:TypedProgram, moduleNames:Array<String>, entry:Null<String>,
			exports:Array<String>):Map<String, Bool> {
		var candidates:Map<String, Bool> = [],
			called:Array<String> = [],
			calls:Map<String, Array<String>> = [],
			bodies:Map<String, TypedFunction> = [for (fn in typed.functions) fn.name => fn];
		for (module in moduleNames) {
			var state = host.modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null)
						continue;
					bodies.set(name, fn);
					if (fn.isNoGc == true && !state.source.isStandardLibrarySource && (fn.isStatic || fn.owner == null)
						&& !fn.isConstructor && fn.origin == null && fn.role == UserFunction && fn.dispatchEntry == null
						&& fn.isKept != true && fn.isExposed != true && name != entry && !exports.contains(name))
						candidates.set(name, true);
				}
		}
		if (Maps.isEmpty(candidates))
			return candidates;
		function read(by:Null<String>, body:Null<TypedBody>):Void {
			if (body != null)
				for (text in body.strings)
					if (candidates.exists(text)) {
						if (by == null || !candidates.exists(by))
							called.push(text);
						else {
							var known = calls.get(by);
							if (known == null)
								calls.set(by, known = []);
							known.push(text);
						}
					}
		}
		for (name => fn in bodies) {
			// What a body that was let go of called is not known here.
			if (fn.body == null && fn.releasedReaches != null)
				return [];
			read(name, fn.body);
		}
		for (declaration in typed.classes)
			for (field in declaration.fields)
				read(null, field.initializer);
		while (true) {
			var name = called.pop();
			if (name == null)
				return candidates;
			if (candidates.remove(name))
				for (next in calls.get(name) ?? [])
					called.push(next);
		}
	}

	/** What the islands say, by what they say `used` as values and through tables, and `unused` so. */
	static function agreed(used:NoGcScopeVerdict, unused:NoGcScopeVerdict):NoGcScopeVerdict
		return switch [used, unused] {
			case [Clean, Clean]: Clean;
			case [Fails(errors, sure), Fails(others, also)] if ([for (error in errors) error.format()].join("\n") == [
				for (error in others)
					error.format()
			].join("\n")): Fails(errors, sure && also);
			default: Depends("a function is used as a value or through another type");
		};

	function verdict(moduleNames:Array<String>):NoGcScopeVerdict {
		try {
			run(moduleNames);
			return Clean;
		} catch (outside:NoGcOutside) {
			return Depends(outside.message);
		} catch (error:InternalError) {
			// The islands alone made no program a pass takes: theirs is.
			if (host.options.checkReuse)
				throw error;
			return Depends(error.message);
		} catch (error:CompileError) {
			var found = [for (diagnostic in error.diagnostics) if (diagnostic.code == DiagnosticCode.NO_GC_ALLOCATION)
				diagnostic];
			return found.length == 0 ? Depends(error.message) : Fails(found, !dispatches && Maps.isEmpty(boxed));
		}
	}

	static function outside(what:String):Dynamic
		throw new NoGcOutside(what);

	function checkCancelled():Void {
		var active = token;
		if (active != null)
			active.check();
	}

	function run(moduleNames:Array<String>):Void {
		var islands:Array<TypedFunction> = [];
		for (module in moduleNames) {
			var state = host.modules.get(module);
			if (state == null)
				continue;
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				functions.set(name, fn);
				if (fn.isNoGc == true && !without.exists(name))
					islands.push(fn);
			}
		}
		islands.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		for (island in islands)
			work.push(island);
		drain();
		var known = -1;
		// A use through a table takes in the classes below it, whose methods may have uses of their own.
		while (known != Maps.size(generated)) {
			known = Maps.size(generated);
			usedOtherwise();
			drain();
		}
		optimize(islands);
	}

	function drain():Void {
		while (true) {
			var fn = work.pop();
			if (fn == null)
				break;
			if (!generated.exists(fn.name)) {
				checkCancelled();
				generate(fn);
			}
		}
	}

	/** The IR of `fn`, with the types it names known and what it calls to be generated. */
	function generate(fn:TypedFunction):Void {
		var body = fn.body;
		// An empty body is none, and one a build let go of is not here.
		if (body == null && fn.releasedReaches != null)
			outside('"${fn.name}" has no typed body');
		// A generator reads the objects of the types a function names. What only its IR names is known after, and it is made again.
		var owner = fn.physicalOwner ?? fn.owner;
		if (owner != null)
			object(owner, false);
		for (argument in fn.arguments)
			name(bare.lowerType(argument.type));
		name(bare.lowerType(fn.result));
		if (body != null)
			for (type in body.types)
				name(bare.lowerType(type));
		while (true) {
			var made = current().generateFunction(fn);
			read(made);
			if (generator != null) {
				generated.set(fn.name, made);
				return;
			}
		}
	}

	function current():IrGenerator {
		var known = generator;
		if (known == null)
			generator = known = bare.withObjects([for (entry in objects) entry.object]);
		return known;
	}

	/** Takes what the IR `fn` names into the program, or fails where what it does depends on other code. */
	function read(fn:IrFunction):Void {
		var body = fn.encodedBody();
		for (argument in fn.arguments)
			value(argument.type);
		value(fn.result);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					value(body.valueType(output));
				switch body.opcode(row) {
					case IrOpcode.Call if (body.symbol(row).intrinsic() == IrIntrinsic.NotIntrinsic):
						call(body.symbol(row).name);
					case IrOpcode.CNativeCall:
						call(body.symbol(row).name);
					case IrOpcode.MethodCall:
						method(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						value(body.valueType(output));
					case IrOpcode.GlobalGet, IrOpcode.GlobalSet:
						var owner = compiler.core.QualifiedName.parent(body.symbol(row).name);
						if (owner == null || !classes.exists(owner))
							outside('"${body.symbol(row).name}" is no static field of a class');
						staticOwners.set(owner ?? "", true);
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.CallClosure, IrOpcode.StructureGet,
						IrOpcode.StructureSet, IrOpcode.TypeDescriptor, IrOpcode.IteratorNew:
						outside('"${fn.name}" uses what the whole program lays out');
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** A call of `name`: of a function to generate too, or of a native. */
	function call(name:String):Void {
		if (generated.exists(name))
			return;
		var fn = functions.get(name);
		if (fn == null) {
			calledNatives.set(name, true);
			return;
		}
		if (fn.isNoGc != true) {
			var declaration = semantic.signatures.get(GeneratedNames.specializationOrigin(name));
			// How an island fails: what it allocates is not the island's, which has ended.
			if (declaration != null && NoReturnDeclarations.has(declaration)) {
				for (argument in fn.arguments)
					this.name(bare.lowerType(argument.type));
				var stub = current().generateDeclarationStub(fn);
				generated.set(name, stub);
				return;
			}
		}
		work.push(fn);
	}

	/** A call an island makes of `method` through the class or interface of `receiver`. */
	function method(receiver:IrType, method:String):Void {
		switch receiver {
			case Obj(symbol) if (!below.exists(symbol.name())):
				var called = methodOf(symbol.name(), method);
				if (called == null)
					outside('"$method" is no method of a class');
				else
					call(called);
			case Obj(_), Virtual(_):
				dispatches = true;
				table(receiver, method, true);
			default:
				outside('"$method" is called through no class');
		}
	}

	/** The function that a call of `method` on an object of class `owner` runs, or null for none. */
	function methodOf(owner:Null<String>, method:String):Null<String> {
		while (owner != null) {
			var declaration = classes.get(owner);
			if (declaration == null)
				return null;
			for (entry in object(owner, true).methods)
				if (entry.name == method)
					return entry.functionName.name;
			owner = declaration.base;
		}
		return null;
	}

	/**
	 * Takes in the classes whose objects a call of `method` through the table of `receiver` may be of, with the methods it runs. Called
	 * by an island (`byIsland`) they are islands; only other code may call one that is not, whose body is then not this program's.
	 */
	function table(receiver:IrType, method:String, byIsland:Bool):Void {
		var root = switch receiver {
			case Obj(symbol), Virtual(symbol): symbol.name();
			default: null;
		};
		if (root == null)
			return;
		var key = root + "." + method;
		if (tables.exists(key) && !(byIsland && outsideTables.exists(key)))
			return;
		if (byIsland)
			outsideTables.remove(key);
		else
			outsideTables.set(key, true);
		var signature:Null<IrType> = null, seen:Map<String, Bool> = [], work = [root];
		function agree(other:IrType, of:String):Void {
			var one = signature;
			if (one == null)
				signature = other;
			else if (IrTypeIds.id(one) != IrTypeIds.id(other))
				outside('"$of" has another signature than what it overrides');
		}
		var contracted = receiver.match(Virtual(_)) ? promised(root, method) : null;
		if (contracted != null)
			agree(contracted, key);
		while (true) {
			var name = work.pop();
			if (name == null)
				break;
			if (seen.exists(name))
				continue;
			seen.set(name, true);
			for (next in below.get(name) ?? [])
				work.push(next);
			var declaration = classes.get(name);
			if (declaration == null) {
				if (!interfaces.exists(name))
					outside('"$name" is no class of the program');
				contract(name);
				continue;
			}
			var parameters = declaration.genericParameters;
			if (declaration.isValue || declaration.isNativeValue || declaration.specializationOrigin != null
				|| (parameters != null && parameters.length > 0))
				outside('"$name" is a struct or generic, and is called through another type');
			object(name, true);
			var called = methodOf(name, method), fn = called == null ? null : functions.get(called);
			// A class that only declares it has no object: those below it have.
			if (called == null || fn == null || (fn.body == null && !bare.lowerType(fn.result).match(Void))) {
				if (fn != null && fn.releasedReaches != null)
					outside('"$called" has no typed body');
				continue;
			}
			agree(signatureOf(fn), called);
			instantiated.set(name, true);
			if (fn.isNoGc == true)
				toGenerate(fn);
			else if (byIsland)
				outside('"$called" is no island');
			else if (!generated.exists(called)) {
				for (argument in fn.arguments)
					this.name(bare.lowerType(argument.type));
				this.name(bare.lowerType(fn.result));
				generated.set(called, current().generateDeclarationStub(fn));
			}
		}
		var one = signature;
		if (one == null)
			outside('"$key" has no method to call');
		else
			tables.set(key, {owner: receiver, method: method, signature: one});
	}

	function toGenerate(fn:TypedFunction):Void
		if (!generated.exists(fn.name))
			work.push(fn);

	/** What `fn` takes, besides its object, and returns. */
	function signatureOf(fn:TypedFunction):IrType
		return Function([for (argument in fn.arguments) bare.lowerType(argument.type)], bare.lowerResult(fn.result));

	/** The signature of `method` in the interface `name` or one it extends. */
	function promised(name:String, method:String):Null<IrType> {
		var contracted = interfaces.get(name);
		if (contracted == null)
			return null;
		for (declared in contracted.methods)
			if (declared.name == method)
				return Function([for (argument in declared.arguments) bare.lowerType(argument)],
					bare.lowerResult(declared.result));
		for (base in contracted.bases) {
			var inherited = promised(base, method);
			if (inherited != null)
				return inherited;
		}
		return null;
	}

	/** Takes the types a value of `type` has the parts of; an enum with payloads is laid out by the whole program. */
	function value(type:IrType):Void
		switch type {
			case Enum(symbol):
				var declaration = enums.get(symbol.name());
				if (declaration == null)
					outside('"${symbol.name()}" is no enum of the program');
				// One that holds itself is an object in every program.
				else if (declaration.isRecursive != true && !IrEnumTagStorage.eligible(enumOf(declaration))) {
					switch unboxes(declaration.name) {
						case null: outside('"${declaration.name}" is an enum with payloads');
						case true: usesUnboxed = true;
						case false: boxed.set(declaration.name, true);
					}
				} else
					enumOf(declaration);
			case Obj(symbol):
				var known = object(symbol.name(), true);
				if (known.isValue)
					for (field in known.fields)
						value(field.type);
			case Nullable(element), Array(element), Iterator(element):
				value(element);
			default:
				name(type);
		}

	/** Takes the declarations `type` names. */
	function name(type:IrType):Void
		switch type {
			case Enum(symbol), EnumTag(symbol):
				var declaration = enums.get(symbol.name());
				if (declaration != null)
					enumOf(declaration);
			case Obj(symbol):
				object(symbol.name(), false);
			case Virtual(symbol):
				contract(symbol.name());
			case Structure(symbol):
				outside('"${symbol.name()}" is a structure');
			case Nullable(element), Array(element), Iterator(element):
				name(element);
			case Function(arguments, result):
				for (argument in arguments)
					name(argument);
				name(result);
			default:
		}

	function contract(name:String):Void {
		var declaration = interfaces.get(name);
		if (declaration == null || usedInterfaces.exists(name))
			return;
		usedInterfaces.set(name, declaration);
		for (base in declaration.bases)
			contract(base);
	}

	function enumOf(declaration:TypedEnum):IrEnum {
		var known = usedEnums.get(declaration.name);
		if (known == null) {
			known = IrProgramDeclarations.lowerEnum(bare, declaration);
			usedEnums.set(declaration.name, known);
			var origin = declaration.specializationOrigin, generic = origin == null ? null : enums.get(origin);
			if (generic != null)
				enumOf(generic);
			for (constructor in known.cases)
				for (parameter in constructor.params)
					name(parameter);
		}
		return known;
	}

	/** The object of class `name`, with those of its bases and of the structs in it. */
	function object(name:String, required:Bool):IrObject {
		var known = objects.get(name);
		if (known != null)
			return known.object;
		var declaration = classes.get(name);
		if (declaration == null || declaration.isNativeValue) {
			if (required)
				outside('"$name" is laid out by the target');
			return {
				name: name, isValue: false, base: null, interfaces: [], fields: [], methods: []
			};
		}
		if (facts.observableClassFieldCount(name) != null)
			outside('"$name" is observable');
		var target = typed.nativeAbiTarget,
			made = IrProgramAssembler.classObject(bare, declaration, classes.get, target),
			canonical = made,
			layout = made.nativeLayout;
		if (made.isValue && layout != null && target != IrInlineEnumLayout.CANONICAL_ABI)
			canonical = IrProgramAssembler.classObject(bare, declaration, classes.get,
				IrInlineEnumLayout.CANONICAL_ABI);
		objects.set(name, {object: made, canonical: canonical});
		generator = null;
		var base = declaration.base;
		if (base != null)
			object(base, true);
		for (contracted in declaration.interfaces)
			contract(contracted);
		for (field in made.fields)
			this.name(field.type);
		return made;
	}

	/**
	 * Finds where an island whose signature has another form for direct calls, one with a struct or a nullable number, is also called
	 * through its class's table or used as a value, and takes those uses in (`withUses`). Which forms a program keeps is then the program's.
	 */
	function usedOtherwise():Void {
		var formed:Map<String, Bool> = [];
		for (name => fn in generated) {
			var source = functions.get(name);
			if (source == null || source.isNoGc != true || !hasForms(fn))
				continue;
			formed.set(name, true);
		}
		if (Maps.isEmpty(formed))
			return;
		for (name in formed.keys()) {
			var source = functions.get(name), fn = generated.get(name);
			if (source == null || fn == null || source.isConstructor)
				continue;
			var owner = receiver(source, fn);
			if (owner != null)
				sharedMethod(owner, compiler.core.QualifiedName.last(name));
		}
		for (fn in functions) {
			var body = fn.body;
			if (body != null)
				usesAsValue(body, formed);
			else if (fn.releasedReaches != null)
				outside('"${fn.name}" has no typed body');
		}
		for (declaration in typed.classes)
			for (field in declaration.fields) {
				var body = field.initializer;
				if (body != null)
					usesAsValue(body, formed);
			}
	}

	/** The class whose instance `source`, lowered as `fn`, takes first, or null for a function that takes none. */
	static function receiver(source:TypedFunction, fn:IrFunction):Null<String>
		return source.owner == null || source.isStatic || fn.arguments.length == 0
			? null : switch fn.arguments[0].type {
				case Obj(symbol): symbol.name();
				default: null;
			};

	/** Takes in each way to call `method` of `owner` through a table: its own where a class extends it, a base's and an interface's. */
	function sharedMethod(owner:String, method:String):Void {
		if (below.exists(owner))
			usedTable(Obj(SymbolTable.intern(owner)), method);
		var current = classes.get(owner), work:Array<String> = [];
		while (current != null) {
			if (current.name != owner)
				for (inherited in current.methods)
					if (compiler.core.QualifiedName.last(inherited.name) == method) {
						usedTable(Obj(SymbolTable.intern(current.name)), method);
						break;
					}
			for (contracted in current.interfaces)
				work.push(contracted);
			var base = current.base;
			current = base == null ? null : classes.get(base);
		}
		while (true) {
			var name = work.pop();
			if (name == null)
				return;
			var contracted = interfaces.get(name);
			if (contracted == null)
				outside('"$name" is no interface of the program');
			else {
				for (promised in contracted.methods)
					if (promised.name == method)
						usedTable(Virtual(SymbolTable.intern(name)), method);
				for (base in contracted.bases)
					work.push(base);
			}
		}
	}

	function usedTable(receiver:IrType, method:String):Void {
		var key = switch receiver {
			case Obj(symbol), Virtual(symbol): symbol.name() + "." + method;
			default: "";
		};
		// A call the islands make is there with and without the others.
		if (tables.exists(key) && !outsideTables.exists(key))
			return;
		hasUses = true;
		if (withUses)
			table(receiver, method, false);
	}

	function usesAsValue(body:TypedBody, formed:Map<String, Bool>):Void {
		var named = false;
		for (text in body.strings)
			if (formed.exists(text)) {
				named = true;
				break;
			}
		if (!named)
			return;
		for (id in 0...body.exprCount) {
			var used = switch body.exprKindAt(id) {
				case TypedExprKind.KFunctionRef: body.strings[body.exprArg0At(id)];
				case TypedExprKind.KMethodRef: body.strings[body.exprArg1At(id)];
				default: null;
			};
			if (used != null && formed.exists(used)) {
				hasUses = true;
				if (withUses)
					values.set(used, true);
			}
		}
	}

	function hasForms(fn:IrFunction):Bool {
		for (argument in fn.arguments)
			if (hasForm(argument.type))
				return true;
		return hasForm(fn.result);
	}

	function hasForm(type:IrType):Bool
		return switch type {
			case Nullable(_): true;
			case Obj(symbol): object(symbol.name(), false).isValue;
			default: false;
		};

	/** Assembles the program and runs the build's passes on it, the last of which is the audit. */
	function optimize(islands:Array<TypedFunction>):Void {
		var made = [for (fn in generated) fn], roots:Array<String> = [];
		var entry = new IrBuilder(), slots:Array<IrStaticField> = [];
		// Called as other code calls it, with whatever its arguments are: a host's, but a host's enums are not unboxed.
		function calls(name:String, arguments:Array<IrType>, result:IrType,
				make:(IrBuilder, Array<IrValue>) -> IrValue):Void {
			var caller = new IrBuilder(), called = PREFIX + name;
			if (usesUnboxed) {
				function slot(type:IrType):String {
					var slot = PREFIX + "slot." + slots.length;
					slots.push({name: slot, type: type});
					return slot;
				}
				var value = make(caller, [for (argument in arguments) caller.globalGet(slot(argument), argument)]);
				if (result.match(Function(_, _)))
					caller.globalSet(slot(result), value);
				caller.returnVoid();
				made.push(caller.finish(called, Void, Ordinary));
				entry.call(called, [], Void);
			} else {
				caller.returnValue(make(caller,
					[for (index in 0...arguments.length) caller.argument("a" + index, arguments[index])]));
				made.push(caller.finish(called, IrTypeTools.valueType(result), Ordinary));
				roots.push(called);
			}
		}
		for (island in islands) {
			var fn = generated.get(island.name);
			if (fn == null)
				continue;
			var name = fn.name, result = fn.result;
			calls("call:" + name, [for (argument in fn.arguments) argument.type], result,
				(caller, given) -> caller.call(name, given, result));
			var owner = receiver(island, fn);
			if (owner != null && !object(owner, true).isValue)
				instantiated.set(owner, true);
		}
		for (key in outsideTables.keys()) {
			var use = tables.get(key);
			if (use == null)
				continue;
			var method = use.method;
			switch use.signature {
				case Function(arguments, result):
					calls("table:" + key, [use.owner].concat(arguments), result,
						(caller, given) -> caller.methodCall(given[0], method, given.slice(1), result));
				default:
			}
		}
		for (name in values.keys()) {
			var fn = generated.get(name), source = functions.get(name);
			if (fn == null || source == null)
				continue;
			var arguments = [for (argument in fn.arguments) argument.type];
			if (receiver(source, fn) == null) {
				var type = Function(arguments, fn.result);
				calls("value:" + name, [], type, (caller, _) -> caller.staticClosure(name, type));
			} else {
				var type = Function(arguments.slice(1), fn.result);
				calls("value:" + name, [arguments[0]], type,
					(caller, given) -> caller.instanceClosure(name, given[0], type));
			}
		}
		for (owner in instantiated.keys()) {
			// Something makes the object, whose table then holds the method.
			var maker = new IrBuilder(), making = PREFIX + "new:" + owner;
			maker.returnValue(maker.newObject(owner));
			made.push(maker.finish(making, Obj(SymbolTable.intern(owner)), Ordinary));
			roots.push(making);
		}
		for (name in boxed.keys()) {
			// A host may be given one, so it stays an object here too.
			var keeper = new IrBuilder(), keeping = PREFIX + "keeps:" + name;
			keeper.argument("value", Enum(SymbolTable.intern(name)));
			keeper.returnVoid();
			made.push(keeper.finish(keeping, Void, Ordinary));
			roots.push(keeping);
		}
		entry.returnVoid();
		made.push(entry.finish(MAIN, Void, Ordinary));
		for (name in exports)
			if (generated.exists(name))
				roots.push(name);
		made.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		for (owner in staticOwners.keys())
			object(owner, false);
		var names = [for (name in objects.keys()) name];
		std.Comparison.sort(names);
		var program = mini(names),
			known = current(),
			laneTarget = IrValueLaneTarget.HashLink,
			objectList = [for (name in names) callable(objects.get(name)?.object)],
			canonicalList = [for (name in names) callable(objects.get(name)?.canonical)],
			assembled = IrProgramAssembler.assemble(known, TargetProfile.hashLink, made, natives(known, program),
				objectList, IrProgramAssembler.interfacesFrom(known, program), enumList(),
				IrProgramAssembler.staticFieldsFrom(known, program, []).concat(slots), [], MAIN,
				IrProgramAssembler.cNativesFrom(known, program), [], laneTarget, roots, Plain, canonicalList,
				host.options),
			passes = new IrPipelineContext(TargetProfile.hashLink, laneTarget);
		checkCancelled();
		passes.pruneFromEntry = true;
		passes.exportedFunctions = roots;
		// A function is an island in a development build and in a release or in neither (`IrPipeline.target`).
		passes.developmentMetadata = true;
		passes.sources = new compiler.core.SourceAnchor.SourceAnchors([for (module in host.modules)
			module.source.path => module.source]);
		passes.reflectable = [];
		passes.options = host.options;
		IrPipeline.target.run(assembled, passes);
	}

	function enumList():Array<IrEnum> {
		var list = [for (declaration in usedEnums) declaration];
		list.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return list;
	}

	/** `object` with the methods the islands' program has. */
	function callable(object:Null<IrObject>):IrObject {
		if (object == null)
			throw new InternalError("an object the islands name was not made");
		return IrObjectTools.withMethods(object,
			[for (method in object.methods) if (generated.exists(method.functionName.name)) method]);
	}

	/** The declarations of the typed program that the islands name. */
	function mini(objectNames:Array<String>):TypedProgram
		return {nativeAbiTarget: typed.nativeAbiTarget,
			genericOwnerAliases: typed.genericOwnerAliases,
			nativeTypeDescriptors: [],
			enums: [],
			interfaces: [for (declaration in usedInterfaces) declaration],
			classes: [for (name in staticOwners.keys()) {
				var declaration = classes.get(name);
				if (declaration != null) declaration;
			}],
				functions: [],
				closurePlan: {storage: [], environments: []},
				anonymousTypes: [],
				openStructures: null,
				natives: [for (native in typed.natives) if (calledNatives.exists(native.name)) native],
				unboundLocals: [],
				nonExceptionThrows: [],
				lambdaTrailingValues: [],
				typedefMutations: [],
				discardedResults: [],
				unclosedDisposables: [],
				mutexDeferReleases: []};

	/** The natives the islands call that a program declares; the runtime's others are the assembly's to add. */
	function natives(known:IrGenerator, program:TypedProgram):Array<IrNative>
		return [for (native in host.natives.irNatives()) if (calledNatives.exists(native.name)) native]
			.concat(IrProgramAssembler.nativesFrom(known, program));
}
