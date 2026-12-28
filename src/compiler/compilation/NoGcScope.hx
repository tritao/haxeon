package compiler.compilation;

import compiler.Compiler;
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
private class NoGcOutside extends haxe.Exception {}

/**
 * The `@:noGc` functions of an analysed program as a program of their own: they, what they call and the types those name, lowered
 * from the bodies the analysis typed and optimized as a build optimizes them. An island calls islands and generated code alone
 * (`NoGcIslands`), so this is a few functions however large the program is.
 *
 * The optimizer decides from its callees how a function takes and returns structs and what is inlined in it, so an island comes out
 * the same here as in its program, but where other code has a say. Each such case is found here, and the program is lowered whole for
 * it (`NoGcCheck.wholeProgram`): an enum with payloads, which is unboxed only if nothing in the program lets it escape; a call
 * another class may override; and a function that takes or returns a struct or a nullable number and is used as a value or through a
 * class table, which keeps the form such uses call.
 *
 * Nothing of it is kept.
 */
@:access(compiler.Compiler)
class NoGcScope {
	/** What starts the names of the functions made here. */
	static inline final PREFIX = "haxeon_no_gc:";

	static inline final MAIN = PREFIX + "main";

	final host:Compiler;
	final typed:TypedProgram;
	final semantic:SemanticProgram;
	final facts:ProgramFacts;
	final exports:Array<String>;
	/** The enums with payloads that the program is known to unbox (`NoGcCheck`), or null when nothing is known of it. */
	final unboxed:Null<Map<String, Bool>>;

	final token:Null<CancellationToken>;

	/** Whether an island names one of `unboxed`. */
	var usesUnboxed = false;

	/** The other enums with payloads the islands name, which the program is known to keep in objects. */
	final boxed:Map<String, Bool> = [];

	/** The generator that knows no object, which makes them (`IrGenerator.withObjects`). */
	final bare:IrGenerator;

	/** The program's typed functions, declarations and what has a subclass, by name. */
	final functions:Map<String, TypedFunction> = [];

	final classes:Map<String, TypedClass>;
	final enums:Map<String, TypedEnum>;
	final interfaces:Map<String, TypedInterface>;
	final extended:Map<String, Bool> = [];

	// What the islands' program has so far, by name.
	final generated:Map<String, IrFunction> = [];
	final objects:Map<String, {object:IrObject, canonical:IrObject}> = [];
	final usedEnums:Map<String, IrEnum> = [];
	final usedInterfaces:Map<String, TypedInterface> = [];
	final calledNatives:Map<String, Bool> = [];
	final staticOwners:Map<String, Bool> = [];

	/** The functions to generate. */
	final work:Array<TypedFunction> = [];

	/** The generator that knows `objects`, or null since one was added. */
	var generator:Null<IrGenerator> = null;

	function new(host:Compiler, typed:TypedProgram, semantic:SemanticProgram, facts:ProgramFacts,
			exports:Array<String>, unboxed:Null<Map<String, Bool>>, token:Null<CancellationToken>) {
		this.host = host;
		this.typed = typed;
		this.semantic = semantic;
		this.facts = facts;
		this.exports = exports;
		this.unboxed = unboxed;
		this.token = token;
		bare = new IrGenerator(facts);
		classes = IrProgramAssembler.classesByName(typed);
		enums = [for (declaration in typed.enums) declaration.name => declaration];
		interfaces = [for (declaration in typed.interfaces) declaration.name => declaration];
		for (declaration in typed.classes) {
			var base = declaration.base;
			if (base != null)
				extended.set(base, true);
		}
	}

	/**
	 * Judges the islands of `moduleNames`, which `host` analysed without errors, in a program that exports `exports` and is known to
	 * unbox the enums `unboxed`.
	 */
	public static function judge(host:Compiler, moduleNames:Array<String>, exports:Array<String>,
			unboxed:Null<Map<String, Bool>>, token:Null<CancellationToken>):NoGcScopeVerdict {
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
		var scope = new NoGcScope(host, typed, semantic, facts, exports, unboxed, token);
		try {
			scope.run(moduleNames);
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
			return found.length == 0 ? Depends(error.message) : Fails(found, Maps.isEmpty(scope.boxed));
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
				if (fn.isNoGc == true)
					islands.push(fn);
			}
		}
		islands.sort((left, right) -> Reflect.compare(left.name, right.name));
		for (island in islands)
			work.push(island);
		drain();
		usedOtherwise();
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
		if (body == null)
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
						var field = body.symbol(row).name, dot = field.lastIndexOf(".");
						if (dot < 0 || !classes.exists(field.substr(0, dot)))
							outside('"$field" is no static field of a class');
						staticOwners.set(field.substr(0, dot), true);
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

	/** A call of `method` through the class of `receiver`, which is this method only while nothing overrides it. */
	function method(receiver:IrType, method:String):Void {
		var owner:Null<String> = switch receiver {
			case Obj(symbol): symbol.name();
			default: null;
		};
		if (owner == null || extended.exists(owner))
			outside('"$method" is called through a type others may implement');
		while (owner != null) {
			var declaration = classes.get(owner);
			if (declaration == null)
				break;
			object(owner, true);
			for (entry in object(owner, true).methods)
				if (entry.name == method) {
					call(entry.functionName.name);
					return;
				}
			owner = declaration.base;
		}
		outside('"$method" is no method of a class');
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
					if (unboxed == null)
						outside('"${declaration.name}" is an enum with payloads');
					else if (unboxed.exists(declaration.name))
						usesUnboxed = true;
					else
						boxed.set(declaration.name, true);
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
			made = IrProgramAssembler.classObject(bare, declaration, classes, target),
			canonical = made,
			layout = made.nativeLayout;
		if (made.isValue && layout != null && target != IrInlineEnumLayout.CANONICAL_ABI)
			canonical = IrProgramAssembler.classObject(bare, declaration, classes, IrInlineEnumLayout.CANONICAL_ABI);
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
	 * Fails where a function of the program whose signature has another form for direct calls, one with a struct or a nullable
	 * number, is also called through its class's table or used as a value: which forms a program keeps is then the program's.
	 */
	function usedOtherwise():Void {
		var formed:Map<String, Bool> = [], any = false;
		for (name => fn in generated) {
			var source = functions.get(name);
			if (source == null || source.isNoGc != true || !hasForms(fn))
				continue;
			var owner = receiver(source, fn);
			if (owner != null && !source.isConstructor && sharesMethod(owner, name.substr(name.lastIndexOf(".") + 1)))
				outside('"$name" may be called through another type');
			formed.set(name, true);
			any = true;
		}
		if (!any)
			return;
		for (fn in functions) {
			var body = fn.body;
			if (body != null)
				usesNoneAsValue(body, formed);
			else if (fn.releasedReaches != null)
				outside('"${fn.name}" has no typed body');
		}
		for (declaration in typed.classes)
			for (field in declaration.fields) {
				var body = field.initializer;
				if (body != null)
					usesNoneAsValue(body, formed);
			}
	}

	/** The class whose instance `source`, lowered as `fn`, takes first, or null for a function that takes none. */
	static function receiver(source:TypedFunction, fn:IrFunction):Null<String>
		return source.owner == null || source.isStatic || fn.arguments.length == 0
			? null : switch fn.arguments[0].type {
				case Obj(symbol): symbol.name();
				default: null;
			};

	/** Whether a call of `method` through another type than `owner` may be of its method: through a base's, an interface's or a subclass's. */
	function sharesMethod(owner:String, method:String):Bool {
		if (extended.exists(owner))
			return true;
		var current = classes.get(owner), work:Array<String> = [];
		while (current != null) {
			if (current.name != owner)
				for (inherited in current.methods)
					if (inherited.name.substr(inherited.name.lastIndexOf(".") + 1) == method)
						return true;
			for (contracted in current.interfaces)
				work.push(contracted);
			var base = current.base;
			current = base == null ? null : classes.get(base);
		}
		while (true) {
			var name = work.pop();
			if (name == null)
				return false;
			var contracted = interfaces.get(name);
			if (contracted == null)
				return true;
			for (promised in contracted.methods)
				if (promised.name == method)
					return true;
			for (base in contracted.bases)
				work.push(base);
		}
	}

	static function usesNoneAsValue(body:TypedBody, formed:Map<String, Bool>):Void {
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
			if (used != null && formed.exists(used))
				outside('"$used" is used as a value');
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
		for (island in islands) {
			var fn = generated.get(island.name);
			if (fn == null)
				continue;
			// Called as other code calls it, with whatever its arguments are: a host's, but a host's enums are not unboxed.
			var caller = new IrBuilder(), name = PREFIX + "call:" + fn.name;
			if (usesUnboxed) {
				caller.call(fn.name, [for (argument in fn.arguments) {
					var slot = PREFIX + "argument." + slots.length;
					slots.push({name: slot, type: argument.type});
					caller.globalGet(slot, argument.type);
				}], fn.result);
				caller.returnVoid();
				made.push(caller.finish(name, Void, Ordinary));
				entry.call(name, [], Void);
			} else {
				caller.returnValue(caller.call(fn.name,
					[for (index in 0...fn.arguments.length) caller.argument("a" + index, fn.arguments[index].type)],
					fn.result));
				made.push(caller.finish(name, IrTypeTools.valueType(fn.result), Ordinary));
				roots.push(name);
			}
			var owner = receiver(island, fn);
			if (owner != null && !object(owner, true).isValue && !generated.exists(PREFIX + "new:" + owner)) {
				// Something makes the object, whose table then holds the method.
				var maker = new IrBuilder(), making = PREFIX + "new:" + owner;
				maker.returnValue(maker.newObject(owner));
				var fn = maker.finish(making, Obj(SymbolTable.intern(owner)), Ordinary);
				generated.set(making, fn);
				made.push(fn);
				roots.push(making);
			}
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
		made.sort((left, right) -> Reflect.compare(left.name, right.name));
		for (owner in staticOwners.keys())
			object(owner, false);
		var names = [for (name in objects.keys()) name];
		names.sort(Reflect.compare);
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
		list.sort((left, right) -> Reflect.compare(left.name, right.name));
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
