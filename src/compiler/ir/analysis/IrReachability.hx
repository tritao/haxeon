package compiler.ir.analysis;

import compiler.core.DiskFiles;
import compiler.core.HostEnv;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrEdges.IrEdgeGivers;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.pipeline.IrColdReads;
import compiler.ir.pipeline.IrFunctionIndex;

import compiler.core.InternalError;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectTools;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.reuse.IrWalkMemo.IrWalkGrowth;
import compiler.semantic.SemanticSignature;
import std.thread.Mutex;

/**
 * Which functions of an IR program are reachable, and the natives they call.
 *
 * The one walker: the Wasm builders use it to emit only what is reachable, and HashLink prunes with it too. Roots are the entry,
 * the functions declared `@:keep` or `@:expose` (`IrFunction.retention`), the toString implementations a dynamic stringification
 * calls, the functions native declarations generate calls to, and `RuntimeError.raise` once a reached function can fail a runtime
 * check (`mayFailCheck`); edges are calls, closures and dispatch. Dispatch (a method call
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
	 * `withGeneratedRuntimeRoots`, with the finished walk: what it reached, the natives it calls and the classes it mentions. `session`
	 * gives the functions' edges to a walk a session keeps.
	 */
	public static function walkWithGeneratedRuntimeRoots(program:IrProgram, entry:String,
			?additionalRoots:Array<String>,
			keepLiveClasses = false, ?session:IrReachabilitySession):IrReachabilityWalk {
		var walk = new IrReachabilityWalk(program, keepLiveClasses, session), reports:Array<String> = [];
		function root(name:String):Void
			if (reportsToHost(name))
				reports.push(name);
			else
				walk.visit(name);
		root(entry);
		if (additionalRoots != null)
			for (name in additionalRoots)
				root(name);
		// `@:keep` and `@:expose` functions stay even when nothing calls them.
		for (fn in program.functions)
			if (fn.retention != Reachable)
				root(fn.name);
		followGenerated(program, walk);
		// The host calls these only with what the guest threw, or the text they gave it, which their checks hold for: what they
		// reach does not make the program need `RuntimeError.raise`.
		if (reports.length > 0) {
			for (name in reports)
				walk.visit(name);
			followGenerated(program, walk, false);
		}
		if (session != null)
			walk.rest();
		return walk;
	}

	/** Follows `walk` into the functions that code generated for the natives it reached calls, until it reaches nothing more. */
	public static function followGenerated(program:IrProgram, walk:IrReachabilityWalk, failures = true):Void {
		var stringRoots = false, failureRooted = !failures, dependenciesDone:Map<String, Bool> = [];
		// Dynamic stringification calls each class's toString, as HashLink's `__string` proto does.
		function keepStrings():Void {
			if (stringRoots)
				return;
			stringRoots = true;
			for (object in program.objects) {
				var method = stringMethod(program, object.name);
				if (method != null)
					walk.visit(method);
			}
		}
		while (true) {
			var before = walk.count;
			if (walk.throwsUnknown)
				keepStrings();
			for (native in program.natives) {
				if (!walk.uses(native.name))
					continue;
				// A runtime field lookup can return a bound method without any method-call edge.
				if (!walk.keepLiveClasses && native.symbol == "__reflect_field")
					walk.keepReflectedMethods(program);
				if (native.symbol == "__std_string")
					keepStrings();
				if (native.generatedFunctionDependencies != null)
					for (dependency in native.generatedFunctionDependencies)
						if (!dependenciesDone.exists(dependency)
							&& walk.layoutMayHaveInstances(native.name, dependency)
							&& (dependency != compiler.core.StdlibNames.FLOAT_TEXT_FORMAT
							|| walk.mayFormatFloat(program))) {
							dependenciesDone.set(dependency, true);
							walk.visit(dependency);
						}
			}
			// A failed check throws through `RuntimeError.raise` (ADR 0033), which the Wasm backends call from the check they emit:
			// a root once a reached function has one. HashLink's entry reaches it through `install`.
			if (!failureRooted && mayFailCheck(program, walk)) {
				failureRooted = true;
				walk.visit(StdlibNames.RUNTIME_ERROR_RAISE);
			}
			if (walk.count == before)
				return;
		}
	}

	/**
	 * Whether `name` is a function of a module a Wasm host calls to report an exception that escaped the guest
	 * (`CompilerSession.hostModules`): `haxeon.wasm.Uncaught`, `UncaughtStack` and `HostError`.
	 */
	static function reportsToHost(name:String):Bool
		return name.byteLength() > 12 && name.utf8Bytes().get(0) == "h".code
			&& name.startsWith("haxeon.wasm.")
			&& (name.startsWith(StdlibNames.WASM_UNCAUGHT + ".")
			|| name.startsWith(StdlibNames.WASM_UNCAUGHT_STACK + ".")
			|| name.startsWith(StdlibNames.WASM_HOST_ERROR + "."));

	/**
	 * Whether a function `walk` reached can fail a runtime check, so a program that has `RuntimeError.raise` needs it: false when
	 * it is reached already, or when no function has it. Only what cannot fail on any target says no: constants, scalar
	 * arithmetic, comparisons and conversions, globals, control flow, exceptions and calls of the program's functions, which the
	 * walk reached too. Any other instruction may check (a null access, a cast, an index), and so may a call of a native, which
	 * the runtime implements. It stops at the first such instruction.
	 */
	static function mayFailCheck(program:IrProgram, walk:IrReachabilityWalk):Bool {
		var raise = IrSymbol.known(StdlibNames.RUNTIME_ERROR_RAISE);
		if (raise == null || walk.reachable.exists(raise.symbolId()) || !walk.has(raise))
			return false;
		for (fn in program.functions)
			if (walk.reachable.exists(fn.symbol.symbolId()) && bodyMayFailCheck(fn.encodedBody(), walk))
				return true;
		return false;
	}

	static function bodyMayFailCheck(body:IrBody, walk:IrReachabilityWalk):Bool {
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Phi | IrOpcode.ConstVoid | IrOpcode.ConstInt | IrOpcode.ConstFloat | IrOpcode.ConstBool
					| IrOpcode.ConstNull | IrOpcode.ConstInt64 | IrOpcode.GlobalGet | IrOpcode.GlobalSet
					| IrOpcode.StaticClosure | IrOpcode.Upcast | IrOpcode.Select | IrOpcode.FloatUnary
					| IrOpcode.RefEqual | IrOpcode.BitCast | IrOpcode.StringLength | IrOpcode.StringByteAt
					| IrOpcode.NewObject | IrOpcode.BeginTry
					| IrOpcode.EndTry | IrOpcode.Catch | IrOpcode.Unreachable | IrOpcode.Return | IrOpcode.Throw
					| IrOpcode.Rethrow | IrOpcode.Jump | IrOpcode.Branch | IrOpcode.Switch:
				case IrOpcode.IntToFloat | IrOpcode.IntToInt64 | IrOpcode.Int64ToInt | IrOpcode.Int64ToFloat
					| IrOpcode.FloatToFloat | IrOpcode.UnsignedToFloat | IrOpcode.Add | IrOpcode.Sub | IrOpcode.Mul
					| IrOpcode.BitAnd | IrOpcode.BitXor | IrOpcode.BitOr | IrOpcode.ShiftLeft | IrOpcode.ShiftRight
					| IrOpcode.UnsignedShiftRight | IrOpcode.Less | IrOpcode.LessEqual | IrOpcode.Equal
					| IrOpcode.UnsignedLess | IrOpcode.UnsignedLessEqual:
					// A string's `+` and `==` are the runtime's.
					for (i in 0...body.operandCount(row))
						if (!isScalar(body.valueType(body.operand(row, i))))
							return true;
				case IrOpcode.Call:
					if (!walk.reachable.exists(body.symbol(row).symbolId()))
						return true;
				default:
					return true;
			}
		return false;
	}

	static function isScalar(type:IrType):Bool
		return switch type {
			case I32 | I64 | Bool | F32 | F64 | I8 | U8 | I16 | U16 | U32 | U64: true;
			default: false;
		};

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
	public static function trimTables(program:IrProgram, walk:IrReachabilityWalk):Void {
		var objects = compiler.ir.IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var kept:Map<String, Bool> = [], classes:Array<String> = [];
		function keep(name:String):Void
			if (!kept.exists(name)) {
				kept.set(name, true);
				classes.push(name);
			}
		function mention(type:IrType):Void
			namedClasses(type, keep);
		for (name in walk.liveClasses.keys())
			keep(name);
		for (type in walk.namedTypes)
			mention(IrTypeIds.type(type));
		program.natives = [
			for (native in program.natives)
				if (walk.uses(native.name) || (walk.endsUnreachable && native.name == "__unreachable")) native
		];
		program.staticFields = [
			for (field in program.staticFields)
				if (walk.accessed.exists(compiler.core.Symbol.SymbolTable.intern(field.name))) field
		];
		// The classes the written program names, and what those classes hold. `checkTables` reads the functions and tables again for them.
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
	 * Per-function table-trimming uses for a plain build (`HlPlainBuild.trim`), returned in deterministic order with no duplicates:
	 * `"C:<class>"` for named classes, `"N:<symbol>"` for called/referenced native symbols, `"G:<global>"` for accessed globals,
	 * and `"U"` when any block terminates in `IrOpcode.Unreachable`. Depends only on `fn`, so `IrContributionSummary` can persist it
	 * across restarts without decoding stored bodies.
	 */
	public static function tableUsesOf(fn:IrFunction):std.collections.ReadonlyArray<String>
		return tableUsesWithScratch(fn, new IrTableUsesScratch());

	public static function tableUsesWithScratch(fn:IrFunction,
			scratch:IrTableUsesScratch):std.collections.ReadonlyArray<String> {
		var result:Array<String> = [],
			seenClasses = scratch.seenClasses,
			seenNatives = scratch.seenNatives,
			seenGlobals = scratch.seenGlobals,
			seenTypeIds = scratch.seenTypeIds,
			seenUnreachable = false;
		seenClasses.clear();
		seenNatives.clear();
		seenGlobals.clear();
		seenTypeIds.clear();
		function addClass(name:String):Void
			if (!seenClasses.exists(name)) {
				seenClasses.set(name, true);
				result.push("C:" + name);
			}
		function addNativeId(sym:IrSymbol):Void {
			var id = sym.symbolId();
			if (!seenNatives.exists(id)) {
				seenNatives.set(id, true);
				result.push("N:" + sym.name);
			}
		}
		function addNativeName(name:String):Void {
			var id = SymbolTable.intern(name);
			if (!seenNatives.exists(id)) {
				seenNatives.set(id, true);
				result.push("N:" + name);
			}
		}
		inline function addGlobalId(sym:IrSymbol):Void {
			var id = sym.symbolId();
			if (!seenGlobals.exists(id)) {
				seenGlobals.set(id, true);
				result.push("G:" + sym.name);
			}
		}
		inline function addGlobalName(name:String):Void {
			var id = SymbolTable.intern(name);
			if (!seenGlobals.exists(id)) {
				seenGlobals.set(id, true);
				result.push("G:" + name);
			}
		}
		namedClasses(fn.result, addClass);
		for (argument in fn.arguments)
			namedClasses(argument.type, addClass);
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row);
				if (output.exists()) {
					var typeId = body.valueTypeId(output);
					if (!seenTypeIds.exists(typeId)) {
						seenTypeIds.set(typeId, true);
						namedClasses(body.valueType(output), addClass);
					}
				}
				switch body.opcode(row) {
					case IrOpcode.Call | IrOpcode.StaticClosure:
						addNativeId(body.symbol(row));
					case IrOpcode.GlobalGet | IrOpcode.GlobalSet:
						addGlobalId(body.symbol(row));
					case IrOpcode.TypeDescriptor:
						addGlobalName(compiler.ir.passes.objects.IrTypeDescriptors.global(body.symbol(row).name));
					case IrOpcode.IteratorNext:
						if (body.valueType(output).match(Dyn | SharedRef | Structure(_)))
							addNativeName("__array_get_any");
					case IrOpcode.TypeValue:
						namedClasses(body.typeOperand(row), addClass);
					case IrOpcode.StructureGet | IrOpcode.StructureSet:
						switch body.valueType(body.operand(row, 0)) {
							case Structure(shape): addClass(shape.name());
							default:
						}
						IrStructureAccess.eachRequiredHelper(body, row, addNativeName);
					default:
				}
				row = body.nextRow(row);
			}
			if (!seenUnreachable && terminator >= 0 && body.opcode(terminator) == IrOpcode.Unreachable) {
				seenUnreachable = true;
				result.push("U");
			}
		}
		return result;
	}

	/**
	 * Trims `program.natives`, `program.staticFields`, and `program.objects` (plus dangling class method entries)
	 * from the persisted `uses` union collected by `IrContributionSummary` over `tableUsesOf`, decoding no stored bodies.
	 */
	public static function trimTablesFromSummary(program:IrProgram, uses:Array<String>):Void {
		var presentFunctions = new compiler.core.Symbol.SymbolMap<Bool>(),
			usedNatives = new compiler.core.Symbol.SymbolMap<Bool>(),
			accessedGlobals = new compiler.core.Symbol.SymbolMap<Bool>(),
			kept:Map<String, Bool> = [],
			classes:Array<String> = [],
			endsUnreachable = false;
		for (fn in program.functions)
			presentFunctions.set(fn.symbol.symbolId(), true);
		for (entry in uses) {
			if (entry == "U") {
				endsUnreachable = true;
			} else if (entry.byteLength() >= 2 && entry.utf8Bytes().get(1) == ":".code) {
				var name = entry.slice(entry.utf8Bytes().textIndex(2));
				switch entry.utf8Bytes().get(0) {
					case "N".code:
						usedNatives.set(SymbolTable.intern(name), true);
					case "G".code:
						accessedGlobals.set(SymbolTable.intern(name), true);
					case "C".code:
						if (!kept.exists(name)) {
							kept.set(name, true);
							classes.push(name);
						}
					default:
				}
			}
		}
		applyTrimmedTables(program, presentFunctions, usedNatives, accessedGlobals, kept, classes, endsUnreachable);
	}

	/**
	 * Trims `program.natives`, `program.staticFields`, and `program.objects` (plus dangling class method entries)
	 * directly from the already-pruned `program.functions`, without running a second reachability walk. The bodies are
	 * read on the IR threads, each into sets of its own: only what is in them matters to the trim,
	 * which keeps the tables' order.
	 */
	public static function trimTablesFromProgram(program:IrProgram):Void {
		var read:Array<IrTableUses> = [], guard = new Mutex();
		IrColdReads.each(program.functions, () -> {
			var uses = new IrTableUses();
			guard.acquire();
			read.push(uses);
			guard.release();
			uses;
		}, (fn, uses) -> {
			uses.add(fn);
			null;
		});
		var presentFunctions = new compiler.core.Symbol.SymbolMap<Bool>(), all = new IrTableUses();
		for (fn in program.functions)
			presentFunctions.set(fn.symbol.symbolId(), true);
		for (uses in read)
			all.merge(uses);
		applyTrimmedTables(program, presentFunctions, all.natives, all.globals, all.kept, all.classes,
			all.endsUnreachable);
	}

	static function applyTrimmedTables(program:IrProgram,
			presentFunctions:compiler.core.Symbol.SymbolMap<Bool>,
			usedNatives:compiler.core.Symbol.SymbolMap<Bool>,
			accessedGlobals:compiler.core.Symbol.SymbolMap<Bool>,
			kept:Map<String, Bool>, classes:Array<String>, endsUnreachable:Bool):Void {
		var objects = compiler.ir.IrObjectTable.ofIndex(IrProgramIndex.of(program));
		function keep(name:String):Void
			if (!kept.exists(name)) {
				kept.set(name, true);
				classes.push(name);
			}
		function mention(type:IrType):Void
			namedClasses(type, keep);
		program.natives = [
			for (native in program.natives)
				if (usedNatives.exists(SymbolTable.intern(native.name))
				|| (endsUnreachable && native.name == "__unreachable")) native
		];
		program.staticFields = [
			for (field in program.staticFields)
				if (accessedGlobals.exists(SymbolTable.intern(field.name))) field
		];
		tableTypes(program, (_, type) -> mention(type));
		var index = 0;
		while (index < classes.length) {
			var object = objects.get(classes[index++]);
			if (object != null)
				objectTypes(object, (_, type) -> mention(type));
		}
		program.objects = [for (object in program.objects)
			if (kept.exists(object.name)) {
				var methods = [
					for (method in object.methods)
						if (presentFunctions.exists(method.functionName.symbolId())) method
				];
				methods.length == object.methods.length ? object : IrObjectTools.withMethods(object, methods);
			}];
	}

	/** Calls `keep` with every class `type` names. */
	public static function namedClasses(type:IrType, keep:(String) -> Void):Void
		switch type {
			case Obj(name):
				keep(name.name());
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
							case Structure(shape): visit(fn.name, Obj(shape));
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
				case Obj(name):
					if (!present.exists(name.name()))
						throw new InternalError('trimmed tables: "$owner" names class "${name.name()}", which the module written for this build does not have');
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

/** What a session's walk reads the functions through (`IrWalkMemo`), in place of their bodies. */
typedef IrReachabilitySession = {
	/** The edges of a reached function, `IrEdges.ofModule` for a walk that keeps live classes, else `IrEdges.ofDispatch`. */
	final edges:(IrFunction) -> IrEdges;

	/** The program's function with a name, if it has one. */
	final find:(IrSymbol) -> Null<IrFunction>;

	/** Told of each reached function whose argument and result types the walk reads. */
	final signature:(IrFunction) -> Void;

	/** Where the walk notes the edges it follows (`IrWalkMemo.followEdges`). */
	final followed:IrEdgeGivers;
}

/**
 * One walk over a program that takes more roots as they appear. Edges are `IrSymbol`s, as the rows hold them, and the walk keys
 * functions, calls and native results by symbol id; `reachable` is its result by name.
 */
class IrReachabilityWalk {
	public var reachable(default, null) = new compiler.core.Symbol.SymbolMap<Bool>();

	public var count(default, null) = 0;

	/** The index of the program being walked; a session's walk lets it go (`rest`). */
	var walked:Null<IrProgramIndex>;

	var index(get, never):IrProgramIndex;

	/** The program's functions by name, for a walk outside a session. */
	final functions:Null<IrFunctionIndex>;

	/** The names the walk went to that no function has. */
	final absent = new compiler.core.Symbol.SymbolMap<Bool>();

	public final keepLiveClasses:Bool;

	/**
	 * With `keepLiveClasses`, every class that a reachable function mentions by type is live, and a live class keeps all its methods
	 * and those of the classes it extends: its method table is built from them, and anything holding an instance can call them by name
	 * (`Reflect.field`). A class nothing mentions has no instance, so its methods go. Every value a function uses is defined by an
	 * argument or an instruction output, so the types of those are all the types it mentions.
	 */
	public final liveClasses:Map<String, Bool> = [];

	/** With `keepLiveClasses`, the ids of the types reached functions name without having a value of them... */
	public final namedTypes:Array<Int> = [];

	/** ...the static fields they read or write, and whether a block of one ends unreachable. */
	public final accessed = new compiler.core.Symbol.SymbolMap<Bool>();

	public var endsUnreachable(default, null) = false;

	/** Whether a reached function throws a value whose class it does not tell (`IrEdgeKind.Thrown`). */
	public var throwsUnknown(default, null) = false;

	var reflectsMethods = false;

	/** Whether any reached function can send a Float/Float32 value into Dynamic or enum payload formatting. */
	var floatMayEscape = false;

	final floatEscapeChecked = new compiler.core.Symbol.SymbolMap<Bool>();

	/**
	 * Classes that can have instances: those a reached function constructs (`NewObject`) or a reached native returns. Value classes,
	 * anonymous records and interface boxes are created in other ways (copies, literals, boxing), so they always count.
	 */
	final instantiated:Map<String, Bool> = [];

	/** The methods called so far through each class, and through each interface, so a class constructed later receives them too. */
	final classCalls = new compiler.core.Symbol.SymbolMap<Array<String>>();

	final interfaceCalls = new compiler.core.Symbol.SymbolMap<Array<String>>();

	/** The names of the methods those calls name (`callsMethod`). */
	final calledMethods:Map<String, Bool> = [];

	/** The class each native's result is an instance of, for natives that return objects, by the native's symbol id. */
	final nativeResults:Map<Int, String>;

	/** The edges followed: each is followed once, whatever other functions give it. */
	final followed:IrEdgeGivers;

	/** What gives a session's walk the functions' edges; null for one that reads each body into `scratch`. */
	final session:Null<IrReachabilitySession>;

	final scratch = IrEdges.scratch();

	public function new(program:IrProgram, keepLiveClasses = false, ?session:IrReachabilitySession) {
		walked = IrProgramIndex.of(program);
		this.keepLiveClasses = keepLiveClasses;
		this.session = session;
		followed = session == null ? new IrEdgeGivers() : session.followed;
		if (session == null) {
			var named = new IrFunctionIndex("reachability", program.functions, null, new compiler.core.IntColumn());
			named.materialize();
			functions = named;
		} else
			functions = null;
		nativeResults = IrConstructed.nativeResults(program);
	}

	/** Whether a function reached so far calls `name`, or references it as a static closure. */
	public function uses(name:String):Bool {
		var symbol = IrSymbol.known(name);
		return symbol != null && (followed.has(IrEdges.edge(Call, symbol.id))
			|| followed.has(IrEdges.edge(StaticClosure, symbol.id)) || followed.has(IrEdges.edge(Use, symbol.id)));
	}

	/** Whether a reached function calls a method `name` through a class or an interface, in a walk that follows those calls. */
	public function callsMethod(name:String):Bool
		return calledMethods.exists(name);

	public function visit(root:String):Void {
		// A name never interned names no function of the program, whose names the constructor interned.
		var symbol = IrSymbol.known(root);
		if (symbol != null)
			walk([symbol]);
		else
			absent.set(compiler.core.Symbol.SymbolTable.intern(root), true);
	}

	/**
	 * Goes on from where the walk ended, in `program`, which adds `growth` to the program walked. False, and nothing followed, when
	 * the walk went to a name that now has a function or a class: what it found there may be no more; nor when a class has more
	 * methods, which a method lookup of the walk may now find. A class that only has other
	 * fields (`IrWalkGrowth.widened`) adds nothing: the walk reads a class's methods, base and kind, and the types its fields hold
	 * are read of the program at hand once it ended (`trimTables`).
	 */
	public function goOn(program:IrProgram, growth:IrWalkGrowth):Bool {
		for (fn in growth.joined)
			if (absent.exists(fn.symbol.symbolId()))
				return false;
		for (object in growth.classes)
			if (liveClasses.exists(object.name) || instantiated.exists(object.name))
				return false;
		for (entry in growth.widened)
			if (entry.methods.length > 0)
				return false;
		walked = IrProgramIndex.of(program);
		// The set the walk gave before stays what it was.
		reachable = reachable.copy();
		var pending:Array<IrSymbol> = [];
		for (object in growth.classes)
			if (IrConstructed.withoutConstruction(object.name, object))
				construct(object.name, pending);
		for (fn in growth.changed) {
			floatEscapeChecked.remove(fn.symbol.symbolId());
			followEdges(fn, pending);
		}
		for (fn in growth.joined)
			if (fn.retention != Reachable)
				pending.push(fn.symbol);
		walk(pending);
		IrReachability.followGenerated(program, this);
		rest();
		return true;
	}

	/** Lets go of the program walked: a session keeps the walk for the next one (`goOn`). */
	public function rest():Void
		walked = null;

	function get_index():IrProgramIndex {
		var known = walked;
		if (known == null)
			throw new InternalError("a reachability walk looked at its program after it ended");
		return known;
	}

	/** Whether the program walked has a function `symbol`, reached or not. */
	public function has(symbol:IrSymbol):Bool
		return find(symbol) != null;

	function find(symbol:IrSymbol):Null<IrFunction> {
		var named = functions, given = session;
		return given != null ? given.find(symbol) : named == null ? null : named.findSymbol(symbol);
	}

	function walk(pending:Array<IrSymbol>):Void
		while (pending.length > 0) {
			var symbol = pending.pop();
			if (symbol == null)
				break;
			if (reachable.exists(symbol.symbolId()))
				continue;
			var fn = find(symbol);
			if (fn == null) {
				absent.set(symbol.symbolId(), true);
				continue;
			}
			reachable.set(symbol.symbolId(), true);
			count++;
			if (keepLiveClasses) {
				if (session != null)
					session.signature(fn);
				mention(fn.result, pending);
				for (argument in fn.arguments)
					mention(argument.type, pending);
			}
			followEdges(fn, pending);
		}

	/** Follows the edges `fn` is the first to give. */
	function followEdges(fn:IrFunction, pending:Array<IrSymbol>):Void {
		var edges = session != null ? session.edges(fn)
			: keepLiveClasses ? IrEdges.ofModule(fn, scratch) : IrEdges.ofDispatch(fn.encodedBody(), scratch),
			giver = fn.symbol.functionKey();
		for (index in 0...edges.length)
			if (followed.take(edges.at(index), giver))
				follow(edges.at(index), pending);
	}

	/** Follows `edge`, which the function the walk reads is the first to give. */
	function follow(edge:Int, pending:Array<IrSymbol>):Void
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Call:
				var target = IrEdges.symbolOf(edge), made = nativeResults.get(target.id);
				// A native returns an instance of the class its declaration names.
				if (made != null)
					construct(made, pending);
				pending.push(target);
			case IrEdgeKind.StaticClosure, IrEdgeKind.InstanceClosure:
				pending.push(IrEdges.symbolOf(edge));
			case IrEdgeKind.Use:
			case IrEdgeKind.Construct:
				construct(IrEdges.nameOf(edge), pending);
			case IrEdgeKind.ClassSite:
				dispatch(IrEdges.siteType(edge), false, IrEdges.siteMethod(edge), pending);
			case IrEdgeKind.InterfaceSite:
				dispatch(IrEdges.siteType(edge), true, IrEdges.siteMethod(edge), pending);
			case IrEdgeKind.Value:
				mention(IrTypeIds.type(IrEdges.subject(edge)), pending);
			case IrEdgeKind.Name:
				namedTypes.push(IrEdges.subject(edge));
			case IrEdgeKind.GlobalAccess:
				accessed.set(compiler.core.Symbol.SymbolId.fromInt(IrEdges.subject(edge)), true);
			case IrEdgeKind.Fatal:
				endsUnreachable = true;
			case IrEdgeKind.Thrown:
				throwsUnknown = true;
			default:
				throw new InternalError('This walk follows no edge of kind ${(IrEdges.kindOf(edge) : Int)}');
		}

	/** A site followed for the first time reaches the method in each class it is called through that has instances. */
	function dispatch(typeName:String, isInterface:Bool, method:String, pending:Array<IrSymbol>):Void {
		var calls = isInterface ? interfaceCalls : classCalls,
			type = SymbolTable.intern(typeName),
			called = calls.get(type);
		if (called == null)
			calls.set(type, called = []);
		called.push(method);
		calledMethods.set(method, true);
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
		var seen = new compiler.core.Symbol.SymbolMap<Bool>(), current:Null<String> = typeName;
		function receive(calls:compiler.core.Symbol.SymbolMap<Array<String>>, type:compiler.core.Symbol.SymbolId):Void {
			var methods = calls.get(type);
			if (methods != null)
				for (method in methods)
					enqueue(index.findMethodSymbol(typeName, method), pending);
		}
		function implement(name:String):Void {
			var id = SymbolTable.intern(name);
			if (seen.exists(id))
				return;
			seen.set(id, true);
			receive(interfaceCalls, id);
			var declared = index.interfaceById(id);
			if (declared != null)
				for (base in declared.bases)
					implement(base);
		}
		// A call through each class it extends, and each interface those implement, may be one of it.
		while (current != null) {
			receive(classCalls, SymbolTable.intern(current));
			var object = index.object(current);
			if (object == null)
				break;
			for (name in object.interfaces)
				implement(name);
			current = object.base;
		}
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
		if (!dependency.startsWith(prefix))
			return true;
		var layout = index.object(dependency.removePrefix(prefix));
		if (layout == null)
			return true;
		for (candidate in index.subtypesOf(layout.name))
			if (hasInstances(candidate.name))
				return true;
		return false;
	}

	/**
	 * Whether any reached function can pass a `Float`/`Float32` value into `__std_string` / `Dynamic` formatting
	 * (via boxing `ToDyn`, enum payloads `MakeEnum`, `Array<Float>`-to-`Array<Dynamic>` casts, reflection, or exported
	 * `Dynamic` parameters). When false, `runtime.FloatText.format` and its 11.2 KiB power-of-ten table are dead.
	 */
	public function mayFormatFloat(program:IrProgram):Bool {
		if (floatMayEscape)
			return true;
		if (uses("__reflect_field") || uses("__reflect_get_property") || uses("__reflect_call_method")
			|| uses("__reflect_copy") || uses("__type_enum_parameters") || uses("__type_create_enum")
			|| uses("__type_create_enum_index") || uses("__string_from_f64")) {
			floatMayEscape = true;
			return true;
		}
		var enumFloats:Null<Map<String, Bool>> = null;
		var enumByName:Null<Map<String, compiler.ir.Ir.IrEnum>> = null;
		function enumHasFloat(name:String):Bool {
			var cache = enumFloats;
			if (cache == null) {
				cache = [];
				enumFloats = cache;
			}
			var cached = cache.get(name);
			if (cached != null)
				return cached;
			// Break cycles on recursive enum definitions before inspecting fields.
			cache.set(name, false);
			var table = enumByName;
			if (table == null) {
				table = [for (en in program.enums) en.name => en];
				enumByName = table;
			}
			var en = table.get(name);
			if (en == null)
				return false;
			for (c in en.cases)
				for (param in c.params)
					if (typeMayCarryFloat(param, enumHasFloat)) {
						cache.set(name, true);
						return true;
					}
			return false;
		}
		for (fn in program.functions) {
			var id = fn.symbol.symbolId();
			if (!reachable.exists(id) || floatEscapeChecked.exists(id))
				continue;
			floatEscapeChecked.set(id, true);
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.ToDyn:
						if (typeMayCarryFloat(body.valueType(body.operand(row, 0)), enumHasFloat)) {
							floatMayEscape = true;
							return true;
						}
					case IrOpcode.MakeEnum:
						for (i in 0...body.operandCount(row))
							if (typeMayCarryFloat(body.valueType(body.operand(row, i)), enumHasFloat)) {
								floatMayEscape = true;
								return true;
							}
					case IrOpcode.SafeCast:
						var dst = body.valueType(body.output(row));
						if (dst.match(Dyn | SharedRef | Array(Dyn))
							&& typeMayCarryFloat(body.valueType(body.operand(row, 0)), enumHasFloat)) {
							floatMayEscape = true;
							return true;
						}
					default:
				}
		}
		return false;
	}

	static function typeMayCarryFloat(type:IrType, enumHasFloat:(String) -> Bool):Bool
		return switch type {
			case F64 | F32: true;
			case Nullable(inner) | Array(inner) | Iterator(inner): typeMayCarryFloat(inner, enumHasFloat);
			case Function(args, result):
				if (typeMayCarryFloat(result, enumHasFloat)) true;
				else {
					var found = false;
					for (arg in args)
						if (typeMayCarryFloat(arg, enumHasFloat)) {
							found = true;
							break;
						}
					found;
				}
			case Enum(name): enumHasFloat(name.name());
			case Structure(_):
				// A structure's fields are formatted by its generated `toString`, which `followGenerated` visits
				// and scans for `ToDyn(F64/F32)` directly.
				false;
			default: false;
		};

	function mention(type:IrType, pending:Array<IrSymbol>):Void
		switch type {
			case Obj(name):
				var current:Null<String> = name.name();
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
				case IrOpcode.NewArray:
					var element = switch body.valueType(body.output(row)) {
						case Array(e): e;
						default: Dyn;
					};
					into.set("__array_alloc_" + compiler.ir.IrArrayNatives.kindOf(element), true);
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
			case Obj(name): name.name();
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
		var path = HostEnv.variable("HAXEON_REACHABILITY_REPORT");
		return path != null && path != "";
	}

	public static function report(point:String, program:IrProgram):Void {
		var path = HostEnv.variable("HAXEON_REACHABILITY_REPORT");
		if (path == null || path == "")
			return;
		var entries = [program.entryPoint];
		for (fn in program.functions)
			if (fn.retention != Reachable)
				entries.push(fn.name);
		var lines = IrTypeAwareWalk.compare(program, {functions: entries, types: []});
		var text = point + ", entry " + program.entryPoint + " (" + entries.length + " roots)\n  " + lines.join("\n  ")
			+ "\n";
		DiskFiles.writeText(path, (DiskFiles.exists(path) ? DiskFiles.readText(path) : "") + text);
	}
}

/** Reusable per-function deduplication maps for `IrReachability.tableUsesWithScratch`. */
class IrTableUsesScratch {
	public final seenClasses:Map<String, Bool> = [];
	public final seenNatives = new compiler.core.Symbol.SymbolMap<Bool>();
	public final seenGlobals = new compiler.core.Symbol.SymbolMap<Bool>();
	public final seenTypeIds = new Map<Int, Bool>();

	public function new() {}
}

/** What the bodies `IrReachability.trimTablesFromProgram` reads use of the program's tables. */
private class IrTableUses {
	public final natives = new compiler.core.Symbol.SymbolMap<Bool>();
	public final globals = new compiler.core.Symbol.SymbolMap<Bool>();
	public final kept:Map<String, Bool> = [];
	public final classes:Array<String> = [];
	public var endsUnreachable = false;

	/** The ids of the value types already looked into: most instructions of a body give a type met before. */
	final seenTypeIds = new Map<Int, Bool>();

	public function new() {}

	function keep(name:String):Void
		if (!kept.exists(name)) {
			kept.set(name, true);
			classes.push(name);
		}

	public function add(fn:IrFunction):Void {
		var mention = keep;
		IrReachability.namedClasses(fn.result, mention);
		for (argument in fn.arguments)
			IrReachability.namedClasses(argument.type, mention);
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				var output = body.output(row);
				if (output.exists()) {
					var typeId = body.valueTypeId(output);
					if (!seenTypeIds.exists(typeId)) {
						seenTypeIds.set(typeId, true);
						IrReachability.namedClasses(body.valueType(output), mention);
					}
				}
				switch body.opcode(row) {
					case IrOpcode.Call | IrOpcode.StaticClosure:
						natives.set(body.symbol(row).symbolId(), true);
					case IrOpcode.GlobalGet | IrOpcode.GlobalSet:
						globals.set(body.symbol(row).symbolId(), true);
					case IrOpcode.TypeDescriptor:
						globals.set(SymbolTable.intern(compiler.ir.passes.objects.IrTypeDescriptors
							.global(body.symbol(row)
							.name)), true);
					case IrOpcode.IteratorNext:
						if (body.valueType(output).match(Dyn | SharedRef | Structure(_)))
							natives.set(SymbolTable.intern("__array_get_any"), true);
					case IrOpcode.TypeValue:
						IrReachability.namedClasses(body.typeOperand(row), mention);
					case IrOpcode.StructureGet | IrOpcode.StructureSet:
						switch body.valueType(body.operand(row, 0)) {
							case Structure(shape): keep(shape.name());
							default:
						}
						IrStructureAccess.eachRequiredHelper(body, row,
							name -> natives.set(SymbolTable.intern(name), true));
					default:
				}
				row = body.nextRow(row);
			}
			if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Unreachable)
				endsUnreachable = true;
		}
	}

	public function merge(other:IrTableUses):Void {
		for (id in other.natives.keys())
			natives.set(id, true);
		for (id in other.globals.keys())
			globals.set(id, true);
		for (name in other.classes)
			keep(name);
		if (other.endsUnreachable)
			endsUnreachable = true;
	}
}
