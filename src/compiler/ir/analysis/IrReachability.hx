package compiler.ir.analysis;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.pipeline.IrFunctionIndex;

import compiler.core.InternalError;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectTools;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.semantic.SemanticSignature;

/**
 * Which functions of an IR program are reachable, and the natives they call.
 *
 * The one walker: the Wasm builders use it to emit only what is reachable, and HashLink prunes with it too. Roots are the entry,
 * the functions declared `@:keep` or `@:expose` (`IrFunction.retention`), the toString implementations a dynamic stringification
 * calls, and the functions native declarations generate calls to; edges are calls, closures and dispatch. Dispatch (a method call
 * through a class or interface type, or reflection by field name) reaches a class's methods only once a reached function constructs
 * that class (rapid type analysis): a class nothing constructs has no instance to receive the call.
 */
class IrReachability {
	/** The functions reachable from `entry` and `additionalRoots` by calls, closures and method calls. */
	public static function functions(program:IrProgram, entry:String,
			?additionalRoots:Array<String>):compiler.core.Symbol.SymbolMap<Bool> {
		var walk = new IrReachabilityWalk(program);
		walk.visit(entry);
		if (additionalRoots != null)
			for (root in additionalRoots)
				walk.visit(root);
		return walk.reachable;
	}

	/**
	 * Computes reachability including calls introduced while lowering runtime natives. Those calls are not present in the source
	 * IR, so they cannot be discovered by `functions` alone. Native declarations carry these generated-function dependencies from
	 * the core runtime ABI; keep the expansion centralized so the linear and GC backends cannot drift apart. The walk continues
	 * from what it has reached whenever a new root appears, so it visits every function once.
	 */
	public static function withGeneratedRuntimeRoots(program:IrProgram, entry:String, ?additionalRoots:Array<String>,
			keepLiveClasses = false):compiler.core.Symbol.SymbolMap<Bool>
		return walkWithGeneratedRuntimeRoots(program, entry, additionalRoots, keepLiveClasses).reachable;

	/**
	 * `withGeneratedRuntimeRoots`, with the finished walk: what it reached, the natives it calls and the classes it mentions. `edges`
	 * gives a reached function's edges in place of its body, and `signature` is told of each reached function whose argument and
	 * result types the walk reads (`IrWalkMemo.summary`, `IrWalkMemo.signature`).
	 */
	public static function walkWithGeneratedRuntimeRoots(program:IrProgram, entry:String,
			?additionalRoots:Array<String>,
			keepLiveClasses = false, ?edges:IrFunction->IrBodyEdges, ?signature:IrFunction->Void):IrReachabilityWalk {
		var walk = new IrReachabilityWalk(program, keepLiveClasses, edges, signature);
		walk.visit(entry);
		if (additionalRoots != null)
			for (root in additionalRoots)
				walk.visit(root);
		// `@:keep` and `@:expose` functions stay even when nothing calls them.
		for (fn in program.functions)
			if (fn.retention != Reachable)
				walk.visit(fn.name);
		var stringRoots = false, dependenciesDone:Map<String, Bool> = [];
		while (true) {
			var before = walk.count;
			for (native in program.natives) {
				if (!walk.uses(native.name))
					continue;
				// A runtime field lookup can return a bound method without any method-call edge.
				if (!keepLiveClasses && native.symbol == "__reflect_field")
					walk.keepReflectedMethods(program);
				// Dynamic stringification calls each class's toString, as HashLink's `__string` proto does.
				if (native.symbol == "__std_string" && !stringRoots) {
					stringRoots = true;
					for (object in program.objects) {
						var method = stringMethod(program, object.name);
						if (method != null)
							walk.visit(method);
					}
				}
				if (native.generatedFunctionDependencies != null)
					for (dependency in native.generatedFunctionDependencies)
						if (!dependenciesDone.exists(dependency)
							&& walk.layoutMayHaveInstances(native.name, dependency)) {
							dependenciesDone.set(dependency, true);
							walk.visit(dependency);
						}
			}
			if (walk.count == before)
				return walk;
		}
	}

	/**
	 * Removes the functions that are not in `reachable` from `program`, and their methods from its classes' tables (a class with no
	 * unreachable method is the same object). The classes themselves stay: their layouts are still the program's.
	 */
	public static function prune(program:IrProgram, reachable:compiler.core.Symbol.SymbolMap<Bool>,
			?alsoKept:compiler.core.Symbol.SymbolMap<Bool>):Void {
		inline function kept(sym:IrSymbol):Bool
			return reachable.exists(sym.symbolId()) || (alsoKept != null && alsoKept.exists(sym.symbolId()));
		var functions:Array<IrFunction> = [];
		functions.reserve(program.functions.length);
		for (fn in program.functions)
			if (kept(fn.symbol))
				functions.push(fn);
		program.functions = functions;
		program.objects = [for (object in program.objects) {
			var methods = [for (method in object.methods) if (kept(method.functionName)) method];
			methods.length == object.methods.length ? object : IrObjectTools.withMethods(object, methods);
		}];
	}

	/** `prune` keyed by `SymbolId` for `IrWalkResult.reached`. */
	public static inline function pruneBySymbol(program:IrProgram, reachable:compiler.core.Symbol.SymbolMap<Bool>,
			?alsoKept:compiler.core.Symbol.SymbolMap<Bool>):Void
		prune(program, reachable, alsoKept);

	/**
	 * Removes from `program` the natives no reached function calls, the classes no reached function, kept declaration or kept class mentions,
	 * and the globals no reached function reads or writes, so a module is written from the reached program alone (an unused module that
	 * declares natives, classes and globals leaves no trace in it). `walk` is a walk made with `keepLiveClasses`. The enums and interfaces
	 * stay, and so does every class their types mention.
	 */
	public static function trimTables(program:IrProgram, walk:IrReachabilityWalk,
			?edges:IrFunction->IrBodyEdges):Void {
		var fatal = false, globals:Map<String, Bool> = [];
		var objects = compiler.ir.IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var kept:Map<String, Bool> = [], classes:Array<String> = [];
		function keep(name:String):Void
			if (!kept.exists(name)) {
				kept.set(name, true);
				classes.push(name);
			}
		function mention(type:IrType):Void
			namedClasses(type, keep);
		for (fn in program.functions) {
			var summary = edges == null ? IrBodyEdges.trimmed(fn) : edges(fn);
			if (summary.fatal)
				fatal = true;
			for (name in summary.globals)
				globals.set(name, true);
			for (name in summary.classes)
				keep(name);
		}
		program.natives = [
			for (native in program.natives)
				if (walk.uses(native.name) || (fatal && native.name == "__unreachable")) native
		];
		program.staticFields = [for (field in program.staticFields) if (globals.exists(field.name)) field];
		// The classes the written program names, and what those classes hold: `functionTypes` and `tableTypes` are the one list of where a
		// program names a type, shared with `checkTables`, so what the trim keeps and what the check demands cannot drift apart.
		tableTypes(program, (_, type) -> mention(type));
		var index = 0;
		while (index < classes.length) {
			var object = objects.get(classes[index++]);
			if (object != null)
				objectTypes(object, (_, type) -> mention(type));
		}
		program.objects = [for (object in program.objects) if (kept.exists(object.name)) object];
	}

	/**
	 * A closure that crosses a Dynamic boundary (`ToDyn` of one, `SafeCast` of Dynamic to one) with an enum stored inline in its
	 * signature is adapted after this walk (`WasmScalarClosureEscapes`), and the adapter boxes and unboxes that enum: `keep` is
	 * called with the names of those helpers, for every such enum of `type`.
	 */
	public static function closureEnumHelpers(type:IrType, keep:String->Void):Void {
		var signature = switch type {
			case Function(_, _): type;
			case Nullable(inner): inner.match(Function(_, _)) ? inner : null;
			default: null;
		};
		switch signature {
			case Function(arguments, result):
				for (part in arguments.concat([result])) {
					var storage = switch part {
						case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name(); IrInlineEnumLayout.enumOfStorage(name);
						default: null;
					};
					if (storage != null) {
						keep(IrInlineEnumEscapes.boxName(storage));
						keep(IrInlineEnumEscapes.unboxName(storage));
					}
				}
			default:
		}
	}

	/** Calls `keep` with every class `type` names. */
	public static function namedClasses(type:IrType, keep:String->Void):Void
		switch type {
			case Obj(nameSym): var name = nameSym.name();
				keep(name);
			case Array(element), Nullable(element), Iterator(element):
				namedClasses(element, keep);
			case Function(arguments, result):
				for (argument in arguments)
					namedClasses(argument, keep);
				namedClasses(result, keep);
			default:
		}

	/**
	 * Every type the functions and tables of `program` name, as `visit(owner, type)`: the types of a function's arguments, result and instruction outputs;
	 * the types an instruction names without producing a value of them (a type value, the record a structure access tests); the signatures of the
	 * natives and C natives; the globals; the payloads of the enums; the interface method signatures. The classes of `program.objects` are not listed
	 * (`objectTypes`): the trim follows them from the classes named here, the check looks at every one.
	 */
	public static function namedTypes(program:IrProgram, visit:(String, IrType) -> Void):Void {
		for (fn in program.functions)
			functionTypes(fn, visit);
		tableTypes(program, visit);
	}

	/** The types function `fn` names (see `namedTypes`). */
	public static function functionTypes(fn:IrFunction, visit:(String, IrType) -> Void):Void {
		visit(fn.name, fn.result);
		for (argument in fn.arguments)
			visit(fn.name, argument.type);
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row);
				if (output.exists())
					visit(fn.name, body.valueType(output));
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						visit(fn.name, body.typeOperand(row));
					// A structure access tests its object against the shape's record, which a `Dynamic` alone may have reached.
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						switch body.valueType(body.operand(row, 0)) {
							case Structure(shapeSym): var shape = shapeSym.name(); visit(fn.name, Obj(SymbolTable.intern(shape)));
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** The types the tables of `program` name, its functions aside (see `namedTypes`). */
	public static function tableTypes(program:IrProgram, visit:(String, IrType) -> Void):Void {
		for (native in program.natives) {
			for (argument in native.arguments)
				visit("native " + native.name, argument);
			visit("native " + native.name, native.result);
		}
		for (native in program.cNatives) {
			for (argument in native.arguments)
				visit("native " + native.name, argument);
			visit("native " + native.name, native.result);
		}
		for (field in program.staticFields)
			visit("global " + field.name, IrTypeTools.valueType(field.type));
		for (declaration in program.enums)
			for (enumCase in declaration.cases)
				for (type in enumCase.params)
					visit("enum " + declaration.name, type);
		for (interfaceDecl in program.interfaces)
			for (method in interfaceDecl.methods) {
				visit("interface " + interfaceDecl.name, method.result);
				for (argument in method.arguments)
					visit("interface " + interfaceDecl.name, argument);
			}
	}

	/** The types a class names: the one it extends and the types of its fields. */
	public static function objectTypes(object:IrObject, visit:(String, IrType) -> Void):Void {
		if (object.base != null)
			visit("class " + object.name, Obj(SymbolTable.intern(object.base)));
		for (field in object.fields)
			visit("class " + object.name, IrTypeTools.valueType(field.type));
	}

	/**
	 * Check mode, after `trimTables`: every class the written program names (`namedTypes`, `objectTypes`) is in its class table. Without it a missing class
	 * surfaces as a lowering failure in the backend ("Object type must be registered before use"); this names the function or table that mentions it.
	 */
	public static function checkTables(program:IrProgram):Void {
		var present:Map<String, Bool> = [for (object in program.objects) object.name => true];
		function check(owner:String, type:IrType):Void
			switch type {
				case Obj(nameSym): var name = nameSym.name();
					if (!present.exists(name))
						throw new InternalError('trimmed tables: "$owner" names class "$name", which the module written for this build does not have');
				case Array(element), Nullable(element), Iterator(element):
					check(owner, element);
				case Function(arguments, result):
					for (argument in arguments)
						check(owner, argument);
					check(owner, result);
				default:
			}
		namedTypes(program, check);
		for (object in program.objects)
			objectTypes(object, check);
	}

	/** The toString implementation an object of exactly this class uses, if any. */
	public static function stringMethod(program:IrProgram, objectName:String):Null<String>
		return IrProgramIndex.of(program).findMethod(objectName, "__string");

	/** The names of the functions and natives called by the reachable functions (and the element reader dynamic iterators use). */
	public static function natives(program:IrProgram,
			reachable:compiler.core.Symbol.SymbolMap<Bool>):Map<String, Bool> {
		var result:Map<String, Bool> = [];
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId()))
				IrReachabilityWalk.collectCalled(fn, result);
		return result;
	}
}

/**
 * What a plain build's reachability walk (`IrReachabilityWalk`) and its trim (`IrReachability.trimTables`) read of one function. The
 * walk's part is the body in row order, which the walk replays instead of reading the rows, so a session that keeps it while the
 * function is the same object (`IrWalkMemo`) reads only the bodies an edit made; a function in blocks has none, and names itself
 * (`blocks`): the walk reads its blocks, and the edges of another function are never the same. A type mentioned again, a class constructed again and a dispatch made again change nothing in a walk, so each is
 * listed once. The trim's part is whether a block ends unreachable and the globals and classes the function names.
 */
class IrBodyEdges {
	public static inline final MENTION = 0;
	public static inline final CONSTRUCT = 1;
	public static inline final CALL = 2;
	public static inline final STATIC_CLOSURE = 3;
	public static inline final INSTANCE_CLOSURE = 4;
	public static inline final DYNAMIC_ITERATION = 5;
	public static inline final CLASS_DISPATCH = 6;
	public static inline final INTERFACE_DISPATCH = 7;

	/**
	 * IrSymbol ids occupy 24 bits. Keep the tag with the symbol and append a second
	 * word only for a type mention or method dispatch. Persist names and types, never process ids.
	 */
	final events:Array<Int> = [];
	public var count(default, null) = 0;

	static inline function hasDetail(kind:Int):Bool
		return kind == MENTION || kind == CLASS_DISPATCH || kind == INTERFACE_DISPATCH;

	/** Walk the event stream starting at word zero. */
	public inline function next(at:Int):Int
		return at + (hasDetail(kindAt(at)) ? 2 : 1);

	public inline function kindAt(at:Int):Int
		return events[at] & 7;

	public inline function nameAt(at:Int):IrSymbol
		return IrSymbol.at(events[at] >>> 3);

	public inline function detailAt(at:Int):Null<IrType>
		return switch kindAt(at) {
			case MENTION: IrTypeIds.type(events[at + 1]);
			case CLASS_DISPATCH | INTERFACE_DISPATCH: Obj(SymbolTable.intern(methodAt(at)));
			default: null;
		}

	public inline function methodAt(at:Int):String
		return IrSymbol.at(events[at + 1]).name;

	inline function add(kind:Int, name:IrSymbol, detail:Int = -1):Void {
		events.push((name.id << 3) | kind);
		if (hasDetail(kind))
			events.push(detail);
		count++;
	}

	/** Whether a block ends unreachable: that terminator lowers to a call of the fatal native, which no `Call` instruction names. */
	public var fatal(default, null) = false;

	/** The globals the function reads or writes, and the classes its types name, each once. */
	static final EMPTY_NAMES:haxe.ds.ReadOnlyArray<String> = [];
	var globalNames:Null<Array<String>>;
	var classNames:Null<Array<String>>;

	public var globals(get, never):haxe.ds.ReadOnlyArray<String>;
	public var classes(get, never):haxe.ds.ReadOnlyArray<String>;

	inline function get_globals():haxe.ds.ReadOnlyArray<String>
		return globalNames == null ? EMPTY_NAMES : globalNames;

	inline function get_classes():haxe.ds.ReadOnlyArray<String>
		return classNames == null ? EMPTY_NAMES : classNames;

	function addGlobal(name:String):Void {
		var names = globalNames;
		if (names == null)
			globalNames = names = [];
		names.push(name);
	}

	function addClass(name:String):Void {
		var names = classNames;
		if (names == null)
			classNames = names = [];
		names.push(name);
	}

	function new() {}

	/** What `fn` gives the walk and the trim. */
	public static function of(fn:IrFunction):IrBodyEdges {
		var summary = new IrBodyEdges();
		summary.readEdges(fn.encodedBody(), true);
		summary.readTrim(fn);
		return summary;
	}

	/** The trim's part alone, for a build that keeps no summaries: its walk reads the bodies. */
	public static function trimmed(fn:IrFunction):IrBodyEdges {
		var summary = new IrBodyEdges();
		summary.readTrim(fn);
		return summary;
	}

	static final EMPTY_DISPATCH = new IrBodyEdges();

	/** Only for walks with keepLiveClasses=false. They dispatch methods but ignore type mentions. */
	public static function forDispatchWalk(body:IrBody):IrBodyEdges {
		var summary = new IrBodyEdges();
		summary.readEdges(body, false);
		return summary.count == 0 ? EMPTY_DISPATCH : summary;
	}

	function readEdges(body:IrBody, includeMentions:Bool):Void {
		var summary = this,
			none = IrSymbol.of(""),
			constructed:Map<Int, Bool> = [],
			seen:Map<String, Bool> = [],
			mentioned:Null<Map<Int, Bool>> = includeMentions ? [] : null;
		function once(key:String):Bool {
			if (seen.exists(key))
				return false;
			seen.set(key, true);
			return true;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row), opcode = body.opcode(row);
				if (mentioned != null && output.exists()) {
					var type = body.valueTypeId(output);
					if (!mentioned.exists(type)) {
						mentioned.set(type, true);
						summary.add(MENTION, none, type);
					}
				}
				switch opcode {
					case IrOpcode.NewObject:
						var symbol = body.symbol(row);
						if (!constructed.exists(symbol.id)) {
							constructed.set(symbol.id, true);
							summary.add(CONSTRUCT, symbol);
						}
					case IrOpcode.Call:
						summary.add(CALL, body.symbol(row));
					case IrOpcode.StaticClosure:
						summary.add(STATIC_CLOSURE, body.symbol(row));
					case IrOpcode.InstanceClosure:
						summary.add(INSTANCE_CLOSURE, body.symbol(row));
					case IrOpcode.IteratorNext if (body.valueType(output).match(Dyn | SharedRef)):
						summary.add(DYNAMIC_ITERATION, none);
					case IrOpcode.ToDyn:
						IrReachability.closureEnumHelpers(body.valueType(body.operand(row, 0)),
							name -> summary.add(CALL, IrSymbol.of(name)));
					case IrOpcode.SafeCast if (body.valueType(body.operand(row, 0)).match(Dyn)):
						IrReachability.closureEnumHelpers(body.valueType(output),
							name -> summary.add(CALL, IrSymbol.of(name)));
					// A structure access reads any other object by name, and a split field through its helper.
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						IrStructureAccess.eachRequiredHelper(body, row, name -> summary.add(CALL, IrSymbol.of(name)));
					case IrOpcode.MethodCall:
						var methodSymbol = body.symbol(row), method = methodSymbol.name;
						switch body.valueType(body.operand(row, 0)) {
							case Obj(typeNameSym): var typeName = typeNameSym.name();
								if (once(typeName + "\u0001" + method))
									summary.add(CLASS_DISPATCH, IrSymbol.of(typeName), methodSymbol.id);
							case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
								if (once(interfaceName + "\u0002" + method))
									summary.add(INTERFACE_DISPATCH, IrSymbol.of(interfaceName), methodSymbol.id);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	function readTrim(fn:IrFunction):Void {
		var seenGlobals:Map<String, Bool> = [], seenClasses:Map<String, Bool> = [];
		function global(name:String):Void
			if (!seenGlobals.exists(name)) {
				seenGlobals.set(name, true);
				addGlobal(name);
			}
		function keep(name:String):Void
			if (!seenClasses.exists(name)) {
				seenClasses.set(name, true);
				addClass(name);
			}
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Unreachable)
				fatal = true;
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.GlobalGet || opcode == IrOpcode.GlobalSet)
					global(body.symbol(row).name);
				else if (opcode == IrOpcode.TypeDescriptor)
					global(compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row).name));
				row = body.nextRow(row);
			}
		}
		IrReachability.functionTypes(fn, (_, type) -> IrReachability.namedClasses(type, keep));
	}

	/**
	 * Writes `edges` to a store, types through the segment's identities (`IrFunctionTable.typeIndex`): a session keeps each function's
	 * edges there (`HlFunctionQueries.bodyEdges`, ADR 0025 decision 9), so a restarted walk reads no body.
	 */
	public static function write(edges:IrBodyEdges, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(edges.count);
		var index = 0;
		for (_ in 0...edges.count) {
			output.int(edges.kindAt(index));
			output.text(edges.nameAt(index).name);
			var detail = edges.detailAt(index);
			output.int(detail == null ? -1 : table.typeIndex(detail));
			index = edges.next(index);
		}
		output.int(edges.fatal ? 1 : 0);
		output.int(edges.globals.length);
		for (name in edges.globals)
			output.text(name);
		output.int(edges.classes.length);
		for (name in edges.classes)
			output.text(name);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrBodyEdges {
		var edges = new IrBodyEdges();
		for (_ in 0...input.count()) {
			var kind = input.int();
			if (kind < MENTION || kind > INTERFACE_DISPATCH)
				throw new compiler.core.InternalError("invalid walk edge in query store");
			var name = IrSymbol.of(input.text()), detail = input.int();
			switch kind {
				case MENTION:
					edges.add(kind, name, IrTypeIds.id(table.typeAt(detail)));
				case CLASS_DISPATCH | INTERFACE_DISPATCH:
					switch table.typeAt(detail) {
						case Obj(methodSym): var method = methodSym.name(); edges.add(kind, name, IrSymbol.of(method).id);
						default: throw new InternalError("invalid dispatch method in query store");
					}
				default:
					if (detail != -1)
						throw new InternalError("unexpected walk edge detail in query store");
					edges.add(kind, name);
			}
		}
		edges.fatal = input.int() != 0;
		for (_ in 0...input.count())
			edges.addGlobal(input.text());
		for (_ in 0...input.count())
			edges.addClass(input.text());
		return edges;
	}

	/** Whether two functions give the walk and the trim the same. */
	public static function same(left:IrBodyEdges, right:IrBodyEdges):Bool {
		if (left == right)
			return true;
		return left.fatal == right.fatal && IrObjectTools.sameNames(left.globals, right.globals)
			&& IrObjectTools.sameNames(left.classes, right.classes)
			&& IrTypeIds.sameList(left.events, right.events);
	}
}

/**
 * One walk over a program that takes more roots as they appear. Edges are `IrSymbol`s, as the rows hold them, and the walk keys
 * functions, calls and native results by symbol id; `reachable` is its result by name.
 */
class IrReachabilityWalk {
	public final reachable = new compiler.core.Symbol.SymbolMap<Bool>();

	public var count(default, null) = 0;

	final index:IrProgramIndex;

	/** Snapshot of the input order. The reachable set also marks visited functions. */
	final functions:IrFunctionIndex;

	/** The functions and natives called or referenced as static closures by the functions reached so far, by symbol id (`uses`). */
	final used:Map<Int, Bool> = [];

	final dispatched:Map<String, Bool> = [];
	final keepLiveClasses:Bool;
	final liveClasses:Map<String, Bool> = [];
	var reflectsMethods = false;

	/**
	 * Classes that can have instances: those a reached function constructs (`NewObject`) or a reached native returns. Value classes,
	 * anonymous records and interface boxes are created in other ways (copies, literals, boxing), so they always count.
	 */
	final instantiated:Map<String, Bool> = [];

	/** The method calls reached so far, by receiver type, so a class constructed later receives them too. */
	final dispatches:Array<{type:String, isInterface:Bool, method:String}> = [];

	/** The class each native's result is an instance of, for natives that return objects, by the native's symbol id. */
	final nativeResults:Map<Int, String>;

	/** The element reader dynamic iterators read through (`__array_get_any`). */
	final arrayGetAny:IrSymbol;

	/**
	 * With `keepLiveClasses`, every class that a reachable function mentions by type is live, and a live class keeps all its methods
	 * and those of the classes it extends: its method table is built from them, and anything holding an instance can call them by name
	 * (`Reflect.field`). A class nothing mentions has no instance, so its methods go. Every value a function uses is defined by an
	 * argument or an instruction output, so the types of those are all the types it mentions.
	 */
	/** The edges of a reached function, kept by a session while it is the same object (`IrWalkMemo`); null to read every body. */
	final edges:Null<IrFunction->IrBodyEdges>;

	/** Told of each reached function whose argument and result types the walk reads, when the walk is a session's. */
	final signature:Null<IrFunction->Void>;

	public function new(program:IrProgram, keepLiveClasses = false, ?edges:IrFunction->IrBodyEdges,
			?signature:IrFunction->Void) {
		index = IrProgramIndex.of(program);
		this.keepLiveClasses = keepLiveClasses;
		this.edges = edges;
		this.signature = signature;
		functions = new IrFunctionIndex("reachability", program.functions, null, []);
		functions.materialize();
		nativeResults = IrConstructed.nativeResults(program);
		arrayGetAny = IrSymbol.of("__array_get_any");
	}

	/** Whether a function reached so far calls `name`, or references it as a static closure. */
	public function uses(name:String):Bool {
		var symbol = IrSymbol.known(name);
		return symbol != null && used.exists(symbol.id);
	}

	public function visit(root:String):Void {
		// A name never interned names no function of the program, whose names the constructor interned.
		var symbol = IrSymbol.known(root);
		if (symbol != null)
			walk([symbol]);
	}

	function walk(pending:Array<IrSymbol>):Void
		while (pending.length > 0) {
			var symbol = pending.pop();
			if (symbol == null)
				break;
			if (reachable.exists(symbol.symbolId()))
				continue;
			var fn = functions.findSymbol(symbol);
			if (fn == null)
				continue;
			reachable.set(symbol.symbolId(), true);
			count++;
			if (keepLiveClasses) {
				var reads = signature;
				if (reads != null)
					reads(fn);
				mention(fn.result, pending);
				for (argument in fn.arguments)
					mention(argument.type, pending);
			}
			var read = edges;
			if (read != null)
				replay(read(fn), pending);
			else
				visitBody(fn.encodedBody(), pending);
		}

	/** A call of `target`: it is used, reached, and constructs the class a native returns. */
	inline function reachCall(target:IrSymbol, pending:Array<IrSymbol>):Void {
		var made = nativeResults.get(target.id);
		if (made != null)
			construct(made, pending);
		used.set(target.id, true);
		pending.push(target);
	}

	/** `visit`'s walk of a reached function: what its rows call, make and mention. */
	function visitBody(body:IrBody, pending:Array<IrSymbol>):Void
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row), opcode = body.opcode(row);
				if (keepLiveClasses && output.exists())
					mention(body.valueType(output), pending);
				switch opcode {
					case IrOpcode.NewObject:
						construct(body.symbol(row).name, pending);
					case IrOpcode.Call:
						reachCall(body.symbol(row), pending);
					case IrOpcode.StaticClosure:
						var target = body.symbol(row);
						used.set(target.id, true);
						pending.push(target);
					case IrOpcode.InstanceClosure:
						pending.push(body.symbol(row));
					// Dynamic and structure iterators read through the Array<Dynamic> element reader, as Wasm reads shared references.
					case IrOpcode.IteratorNext if (body.valueType(output).match(Dyn | SharedRef | Structure(_))):
						used.set(arrayGetAny.id, true);
					case IrOpcode.ToDyn:
						IrReachability.closureEnumHelpers(body.valueType(body.operand(row, 0)),
							name -> reachCall(IrSymbol.of(name), pending));
					case IrOpcode.SafeCast if (body.valueType(body.operand(row, 0)).match(Dyn)):
						IrReachability.closureEnumHelpers(body.valueType(output),
							name -> reachCall(IrSymbol.of(name), pending));
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						IrStructureAccess.eachRequiredHelper(body, row, name -> {
							var target = IrSymbol.of(name);
							used.set(target.id, true);
							pending.push(target);
						});
					case IrOpcode.MethodCall if (!keepLiveClasses):
						switch body.valueType(body.operand(row, 0)) {
							case Obj(typeNameSym): var typeName = typeNameSym.name();
								dispatch(typeName, false, body.symbol(row).name, pending);
							case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
								dispatch(interfaceName, true, body.symbol(row).name, pending);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}

	/** `visitBody` from a body's summary: the same steps in the same order. */
	function replay(summary:IrBodyEdges, pending:Array<IrSymbol>):Void {
		var index = 0;
		for (_ in 0...summary.count) {
			var name = summary.nameAt(index), kind = summary.kindAt(index);
			switch kind {
				case IrBodyEdges.MENTION:
					var type = summary.detailAt(index);
					if (keepLiveClasses && type != null)
						mention(type, pending);
				case IrBodyEdges.CONSTRUCT:
					construct(name.name, pending);
				case IrBodyEdges.CALL:
					reachCall(name, pending);
				case IrBodyEdges.STATIC_CLOSURE:
					used.set(name.id, true);
					pending.push(name);
				case IrBodyEdges.INSTANCE_CLOSURE:
					pending.push(name);
				case IrBodyEdges.DYNAMIC_ITERATION:
					used.set(arrayGetAny.id, true);
				case IrBodyEdges.CLASS_DISPATCH | IrBodyEdges.INTERFACE_DISPATCH:
					if (!keepLiveClasses)
						dispatch(name.name, kind == IrBodyEdges.INTERFACE_DISPATCH, summary.methodAt(index), pending);
				default:
			}
			index = summary.next(index);
		}
	}

	function dispatch(typeName:String, isInterface:Bool, method:String, pending:Array<IrSymbol>):Void {
		var key = typeName + (isInterface ? "\u0002" : "\u0001") + method;
		if (dispatched.exists(key))
			return;
		dispatched.set(key, true);
		dispatches.push({type: typeName, isInterface: isInterface, method: method});
		var candidates = isInterface ? index.implementorsOf(typeName) : index.subtypesOf(typeName);
		for (candidate in candidates)
			if (hasInstances(candidate.name))
				enqueue(index.findMethodSymbol(candidate.name, method), pending);
	}

	/** A lookup may be reached before or after the constructor of a reflected class. */
	public function keepReflectedMethods(program:IrProgram):Void {
		if (reflectsMethods)
			return;
		reflectsMethods = true;
		var pending:Array<IrSymbol> = [];
		for (object in program.objects)
			if (hasInstances(object.name))
				mention(Obj(SymbolTable.intern(object.name)), pending);
		walk(pending);
	}

	/** Records that `typeName` has instances, and reaches the methods of it that the calls seen so far dispatch to. */
	function construct(typeName:String, pending:Array<IrSymbol>):Void {
		if (instantiated.exists(typeName))
			return;
		instantiated.set(typeName, true);
		if (reflectsMethods)
			mention(Obj(SymbolTable.intern(typeName)), pending);
		for (call in dispatches)
			if (call.isInterface ? index.implementsInterface(typeName, call.type) : index.isObjectSubtype(typeName,
				call.type))
				enqueue(index.findMethodSymbol(typeName, call.method), pending);
	}

	function hasInstances(typeName:String):Bool {
		if (instantiated.exists(typeName))
			return true;
		return IrConstructed.withoutConstruction(typeName, index.object(typeName));
	}

	/**
	 * Whether the per-layout function `dependency` that the reflection native `native` dispatches to (named `native.Layout`) can be
	 * given a value: a layout reflects instances of its class and of the classes extending it that have no layout of their own, so it
	 * is needed once any of those has instances. A name not of that shape stays.
	 */
	public function layoutMayHaveInstances(native:String, dependency:String):Bool {
		var prefix = native + ".";
		if (!StringTools.startsWith(dependency, prefix))
			return true;
		var layout = index.object(dependency.substr(prefix.length));
		if (layout == null)
			return true;
		for (candidate in index.subtypesOf(layout.name))
			if (hasInstances(candidate.name))
				return true;
		return false;
	}

	function mention(type:IrType, pending:Array<IrSymbol>):Void
		switch type {
			case Obj(nameSym): var name = nameSym.name();
				var current:Null<String> = name;
				while (current != null && !liveClasses.exists(current)) {
					liveClasses.set(current, true);
					var object = index.object(current);
					if (object == null)
						break;
					for (method in object.methods)
						pending.push(method.functionName);
					current = object.base;
				}
			case Array(element), Nullable(element), Iterator(element):
				mention(element, pending);
			case Function(arguments, result):
				for (argument in arguments)
					mention(argument, pending);
				mention(result, pending);
			default:
		}

	static inline function enqueue(symbol:Null<IrSymbol>, pending:Array<IrSymbol>):Void
		if (symbol != null)
			pending.push(symbol);

	public static function collectCalled(fn:IrFunction, into:Map<String, Bool>):Void {
		var body = fn.encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Call, IrOpcode.StaticClosure:
					into.set(body.symbol(row).name, true);
				// Dynamic and structure iterators read through the Array<Dynamic> element reader.
				case IrOpcode.IteratorNext if (body.valueType(body.output(row)).match(Dyn | SharedRef | Structure(_))):
					into.set("__array_get_any", true);
				case IrOpcode.StructureGet, IrOpcode.StructureSet:
					IrStructureAccess.eachRequiredHelper(body, row, name -> into.set(name, true));
				default:
			}
	}
}

/**
 * What it means for a class to have instances: the one definition both reachability walks use (`IrReachabilityWalk`, the rapid type analysis
 * the Wasm builders run, and `IrTypeAwareWalk`, the prune). A class has instances once a reached function constructs it (`NewObject`) or a
 * reached native returns it; value classes, anonymous records and interface boxes are made in other ways (copies, literals, boxing), so they
 * always have; a name in no object table is a type only native code knows, which has instances too. `IrTypeAwareWalk` adds over-approximations
 * on top (a class it converts to Dynamic, a class in a signature).
 *
 * **The native contract.** A native constructs exactly the class its declaration returns, and no other: not a subclass of it, and not an argument's
 * class (an argument was constructed by its caller, which a walk sees). Native code that builds an instance of a class chosen at run time has to
 * be given that class, as a `Class<T>` or a type argument, which is a typed reference a walk counts as created. Audited on 2026-11-12: no runtime
 * native, std native or FFI native bound by the project allocates an object of a class its declaration does not name (`__reflect_copy` copies an
 * instance of its argument's own class, which its caller already constructed).
 */
class IrConstructed {
	/** Whether the class has instances without any function constructing them. `object` is its table entry, or null when there is none. */
	public static function withoutConstruction(typeName:String, object:Null<IrObject>):Bool
		return object == null
			|| object.isValue
			|| object.boxedValue != null
			|| SemanticSignature.isAnonymousName(typeName);

	/** The class a native's result type names (an optional one too), or null when the result is not an object. */
	public static function resultClass(type:IrType):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name(); name;
			case Nullable(inner): resultClass(inner);
			default: null;
		};

	/**
	 * The class each native, `IrNative` or `IrCNative`, returns an instance of, by the symbol id of the native's name (`IrSymbol.id`), as
	 * a call row names it.
	 */
	public static function nativeResults(program:IrProgram):Map<Int, String> {
		var results:Map<Int, String> = [];
		for (native in program.natives) {
			var result = resultClass(native.result);
			if (result != null)
				results.set(IrSymbol.of(native.name).id, result);
		}
		for (native in program.cNatives) {
			var result = resultClass(native.result);
			if (result != null)
				results.set(IrSymbol.of(native.name).id, result);
		}
		return results;
	}
}

/**
 * HAXEON_REACHABILITY_REPORT=<file>: appends, for the program at a named point of the pipeline, the counts of today's walk against the
 * type-aware walk (`IrTypeAwareWalk.compare`). The step 1 diagnostic of `docs/design/REACHABILITY_WALK.md`: it changes nothing and is off unless the
 * variable is set. The roots are the entry and every `@:keep` / `@:expose` function.
 */
class IrReachabilityReport {
	public static function enabled():Bool {
		var path = Sys.getEnv("HAXEON_REACHABILITY_REPORT");
		return path != null && path != "";
	}

	public static function report(point:String, program:IrProgram):Void {
		var path = Sys.getEnv("HAXEON_REACHABILITY_REPORT");
		if (path == null || path == "")
			return;
		var entries = [program.entryPoint];
		for (fn in program.functions)
			if (fn.retention != Reachable)
				entries.push(fn.name);
		var lines = IrTypeAwareWalk.compare(program, {functions: entries, types: []});
		var text = point + ", entry " + program.entryPoint + " (" + entries.length + " roots)\n  " + lines.join("\n  ")
			+ "\n";
		sys.io.File.saveContent(path, (sys.FileSystem.exists(path) ? sys.io.File.getContent(path) : "") + text);
	}
}
