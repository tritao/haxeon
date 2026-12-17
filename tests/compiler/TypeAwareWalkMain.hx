import compiler.core.Symbol.SymbolTable;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrFunctionKind;
import compiler.ir.IrProviders;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrTypeAwareWalk;
import compiler.ir.analysis.IrTypeAwareWalk.IrWalkSummary;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/** The type-aware reachability walk on small IR graphs (docs/design/REACHABILITY_WALK.md). */
class TypeAwareWalkMain {
	static function main():Void {
		storedSummaries();
		storedWalkSnapshots();
		providerMembership();
		dynamicSite();
		interfaceCall();
		typedOperation();
		nativeCreatedClass();
		declarationOnly();
		Sys.println("PASS: type-aware walk: dynamic sites over created types, interface calls over created implementors, typed operations need a provider");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function object(name:String, interfaces:Array<String>, methods:Array<String>):IrObject
		return {
			name: name,
			isValue: false,
			base: null,
			interfaces: interfaces,
			fields: [],
			methods: [for (method in methods) {
				name: method, functionName: compiler.ir.IrSymbol.of(name + "." + method)
			}]
		};

	static function empty(name:String, kind:IrFunctionKind, ?arguments:Array<IrType>, result:IrType = Void):IrFunction {
		var builder = new IrBuilder();
		if (arguments != null)
			for (index in 0...arguments.length)
				builder.argument("a" + index, arguments[index]);
		if (result == Void)
			builder.returnValue(builder.constVoid());
		else
			builder.returnValue(builder.constNull(result));
		return builder.finish(name, result, kind);
	}

	/** Stored summaries can share empty columns while repeated scans reuse only their own storage. */
	static function storedSummaries():Void {
		var table = new IrFunctionTable(), builder = new IrBuilder(), leaf = empty("leaf", Ordinary);
		builder.call("leaf", [], Void);
		builder.returnValue(builder.constVoid());
		var caller = builder.finish("caller", Void, Ordinary), scratch = IrWalkSummary.scratch();
		var writer = @:privateAccess new QueryStoreWriter();
		var section = writer.beginSection();
		IrWalkSummary.write(IrWalkSummary.of(leaf, scratch), table, writer);
		IrWalkSummary.write(IrWalkSummary.of(caller, scratch), table, writer);
		writer.endSection(section);
		var bytes = @:privateAccess writer.finish([1]).bytes();
		var reader = @:privateAccess QueryStoreReader.open(bytes);
		if (reader == null)
			throw "walk summaries failed to open";
		reader.sectionLength();
		var first = IrWalkSummary.readStored(table, reader), second = IrWalkSummary.readStored(table, reader);
		expect(first.staticClosures == second.staticClosures, "empty stored columns should share storage");
		expect(IrWalkSummary.same(first, IrWalkSummary.of(leaf, scratch)), "a leaf must have no calls");
		expect(IrWalkSummary.same(second, IrWalkSummary.of(caller, scratch)), "the caller must retain its call");
		expect(first.calls.length == 0 && second.calls.length == 1, "scratch changes must leave stored calls intact");
	}

	static function storedWalkSnapshots():Void {
		var program = new IrProgram("main"), decoded = 0;
		function register(db:compiler.query.QueryDatabase) {
			var table = db.registerTable(new IrFunctionTable());
			return db.register(new compiler.ir.reuse.IrWalkMemo<Int, Int>("snapshot", (a, b) -> a == b).persistAs(table,
				(value, _, output) -> output.int(value), (_, input) -> input.int(),
				(value, _, output) -> output.int(value), (_, input) -> {
					decoded++;
					return input.int();
				}));
		}
		var db = new compiler.query.QueryDatabase(), walk = register(db);
		function save(value:Int) {
			db.newRevision(false);
			walk.kept(db, program, [], [], [], null);
			walk.begin(db);
			walk.end(db, value);
			return db.save("walk", value == 1).bytes();
		}
		var base = save(1), next = save(2);
		db.newRevision(false);
		walk.clear();
		var cleared = db.save("walk", false).bytes();
		function restore(segments:Array<haxe.io.Bytes>):Null<Int> {
			var reader = new compiler.query.QueryDatabase(), restored = register(reader);
			expect(reader.load("walk", segments), "walk segments should load");
			reader.newRevision(false);
			return restored.kept(reader, program, [], [], [], null);
		}
		expect(restore([base, next]) == 2 && decoded == 1, "only the latest walk result should be decoded");
		decoded = 0;
		expect(restore([base, next, cleared]) == null && decoded == 0, "a cleared walk must supersede earlier results");
	}

	/** Membership alone matters to provider lookups. A summary-only step must still notice a later non-inert edit. */
	static function providerMembership():Void {
		var program = new IrProgram("main"),
			main = empty("main", Ordinary),
			kind = Provider(Enum(SymbolTable.intern("Color")), ProviderOperation.BoxDynamic),
			provider = empty("box", kind, [Enum(SymbolTable.intern("Color"))], Dyn),
			changed = empty("box", kind, [Enum(SymbolTable.intern("Color"))], Dyn);
		for (readsProviders in [true, false]) {
			var db = new compiler.query.QueryDatabase();
			var walk = db.register(new compiler.ir.reuse.IrWalkMemo<Bool, String>("membership", (a, b) -> a == b));
			if (readsProviders)
				walk.inertWhen(value -> !value);
			else
				walk.inertWhen(value -> !value, IgnoresProviders);
			function settle(functions:Array<IrFunction>):Null<String> {
				db.newRevision(false);
				program.functions = functions;
				return walk.kept(db, program, functions, [], [], fn -> fn == changed);
			}
			settle([main, provider]);
			walk.begin(db);
			walk.summary(main);
			walk.summary(provider);
			walk.end(db, "held");
			var removed = settle([main]);
			if (readsProviders) {
				expect(removed == null, "provider removal must invalidate walks that consult providers");
				continue;
			}
			expect(removed == "held", "an unobserved provider may leave");
			expect(settle([main, provider]) == "held", "an unobserved provider may return");
			expect(settle([main, changed]) == null, "a returning provider's summary must remain a dependency");
		}
	}

	/** A dynamic equality site reaches the equality helper of a created enum and not the one of an enum nothing creates. */
	static function dynamicSite():Void {
		// `use` converts one enum to Dynamic and only has the other in its signature, so only the first is created. It is not a root:
		// the types in a root's signature are created by the root.
		var use = new IrBuilder();
		var created = use.argument("created", Enum(SymbolTable.intern("Seen"))), spare = use.argument("spare", Enum(SymbolTable.intern("Unseen")));
		use.call("__dynamic_equal", [use.toDyn(created), use.toDyn(created)], Bool);
		use.returnValue(use.constVoid());
		var main = new IrBuilder();
		main.call("use", [], Void);
		main.returnValue(main.constInt(0));
		var program = new IrProgram("main");
		program.functions = [
			main.finish("main", I32, Ordinary),
			use.finish("use", Void, Ordinary),
			empty("$eq_Seen", EnumEquality(false), [Enum(SymbolTable.intern("Seen")), Enum(SymbolTable.intern("Seen"))], Bool),
			empty("$eq_Unseen", EnumEquality(false), [Enum(SymbolTable.intern("Unseen")), Enum(SymbolTable.intern("Unseen"))], Bool),
			empty("unusedHelper", Ordinary)
		];
		var result = IrTypeAwareWalk.run(program, {functions: ["main"], types: []});
		expect(result.reached.exists(sym("main")), "main is reached");
		expect(result.reached.exists(sym("$eq_Seen")),
			"the equality of a created enum is reached by a dynamic equality");
		expect(!result.reached.exists(sym("$eq_Unseen")),
			"the equality of an enum nothing creates is not reached");
		expect(!result.reached.exists(sym("unusedHelper")), "a function nothing calls is not reached");
		expect(result.providersReached == 1, "one provider reached, got " + result.providersReached);
		// A root can say a type exists.
		var rooted = IrTypeAwareWalk.run(program, {functions: ["main"], types: [IrTypeIds.id(Enum(SymbolTable.intern("Unseen")))]});
		expect(rooted.reached.exists(sym("$eq_Unseen")), "a type named by a root is created");
		expect(spare != null, "keeps the unused value in the test");
	}

	/** An interface call reaches the implementations of created implementors only. */
	/**
	 * A class only native code makes: a native constructs exactly the class its declaration returns (`IrConstructed`), for an `IrNative` and for an
	 * `IrCNative` (whose call becomes a `CNativeCall` at the end of assembly). A native declared to return the subclass reaches the override on it;
	 * one declared to return the base class does not create the subclass; an argument's class is not created; a native nothing calls creates nothing.
	 */
	static function nativeCreatedClass():Void {
		for (kind in ["native", "cnative"]) {
			var builder = new IrBuilder();
			var handle = builder.call("makeHandle", [builder.constNull(Obj(SymbolTable.intern("Unrelated")))], Obj(SymbolTable.intern("Base")));
			builder.methodCall(handle, "update", [], I32);
			builder.returnValue(builder.constInt(0));
			var base = object("Base", [], ["update"]), derived = object("Derived", [], ["update"]);
			var program = new IrProgram("main");
			program.objects = [
				base,
				{
					name: "Derived",
					isValue: false,
					base: "Base",
					interfaces: [],
					fields: [],
					methods: derived.methods
				},
				object("Unrelated", [], ["update"])
			];
			program.functions = [
				builder.finish("main", I32, Ordinary),
				empty("Base.update", Ordinary, [Obj(SymbolTable.intern("Base"))], I32),
				empty("Derived.update", Ordinary, [Obj(SymbolTable.intern("Derived"))], I32),
				empty("Unrelated.update", Ordinary, [Obj(SymbolTable.intern("Unrelated"))], I32)
			];
			// The native is declared to return the base class: exactly that class is created, not a subclass and not an unrelated class.
			if (kind == "native")
				program.natives = [{
					name: "makeHandle",
					library: "lib",
					symbol: "make",
					arguments: [Obj(SymbolTable.intern("Unrelated"))],
					result: Obj(SymbolTable.intern("Base"))
				}];
			else
				program.cNatives = [
					{
						name: "makeHandle",
						library: "lib",
						symbol: "make",
						signature: "",
						pointerOwnership: "none",
						pointerRelease: null,
						pointerLength: null,
						pointerNullable: false,
						arguments: [Obj(SymbolTable.intern("Unrelated"))],
						argumentModes: [Value],
						result: Obj(SymbolTable.intern("Base")),
						blocking: true
					}
				];
			var result = IrTypeAwareWalk.run(program, {functions: ["main"], types: []});
			expect(result.createdClasses.exists("Base"), kind + ": the result type of a called native is created");
			expect(result.reached.exists(sym("Base.update")),
				kind + ": the method of the class a native returns is reached");
			expect(!result.reached.exists(sym("Derived.update")),
				kind + ": a subclass of the declared result is not created: the contract is the declared class");
			expect(!result.reached.exists(sym("Unrelated.update")) && !result.createdClasses.exists("Unrelated"),
				kind + ": the class of an argument is not created by the native");
			// A native declared to return the subclass creates it.
			program.natives = [for (native in program.natives) {
				name: native.name, library: native.library, symbol: native.symbol, arguments: native.arguments,
				result: Obj(SymbolTable.intern("Derived"))
			}];
			program.cNatives = [for (native in program.cNatives) {
				name: native.name,
				library: native.library,
				symbol: native.symbol,
				signature: "",
				pointerOwnership: "none",
				pointerRelease: null,
				pointerLength: null,
				pointerNullable: false,
				arguments: native.arguments,
				argumentModes: native.argumentModes,
				result: Obj(SymbolTable.intern("Derived")),
				blocking: native.blocking
			}];
			var subclass = IrTypeAwareWalk.run(program, {functions: ["main"], types: []});
			expect(subclass.createdClasses.exists("Derived"), kind + ": a native's subclass result is created");
			expect(subclass.reached.exists(sym("Derived.update")),
				kind + ": the override on a class only native code makes is reached");
			// No call, no creation.
			var idle = new IrBuilder();
			idle.returnValue(idle.constInt(0));
			program.functions[0] = idle.finish("main", I32, Ordinary);
			expect(!IrTypeAwareWalk.run(program, {functions: ["main"], types: []}).createdClasses.exists("Derived"),
				kind + ": a native nothing calls creates nothing");
		}
	}

	/** A call on a class nothing can construct keeps the method's declaration, not its body: the callee of the body is not reached. */
	static function declarationOnly():Void {
		var builder = new IrBuilder();
		var receiver = builder.constNull(Obj(SymbolTable.intern("Base")));
		builder.methodCall(receiver, "update", [], I32);
		builder.returnValue(builder.constInt(0));
		var body = new IrBuilder();
		body.argument("this", Obj(SymbolTable.intern("Base")));
		body.call("onlyFromBase", [], Void);
		body.returnValue(body.constInt(1));
		var program = new IrProgram("main");
		program.objects = [object("Base", [], ["update"])];
		program.functions = [
			builder.finish("main", I32, Ordinary),
			body.finish("Base.update", I32, Ordinary),
			empty("onlyFromBase", Ordinary)
		];
		var result = IrTypeAwareWalk.run(program, {functions: ["main"], types: []});
		expect(!result.reached.exists(sym("Base.update")),
			"the method of a class nothing constructs is not reached");
		expect(result.declarationOnly.exists(sym("Base.update")),
			"it is kept as a declaration for the call that names it");
		expect(!result.reached.exists(sym("onlyFromBase")), "what its body calls is not reached");
		// Once something constructs the class the method is reached, with its body.
		var grown = IrTypeAwareWalk.run(program, {functions: ["main"], types: [IrTypeIds.id(Obj(SymbolTable.intern("Base")))]});
		expect(grown.reached.exists(sym("Base.update")) && grown.reached.exists(sym("onlyFromBase")),
			"a created class's method is reached with its body");
	}

	static function interfaceCall():Void {
		var builder = new IrBuilder();
		var instance = builder.newObject("Used");
		var virtual = builder.toVirtual(instance, Virtual(SymbolTable.intern("Shape")));
		builder.methodCall(virtual, "area", [], I32);
		builder.returnValue(builder.constInt(0));
		var program = new IrProgram("main");
		program.interfaces = [{name: "Shape", bases: [], methods: [{name: "area", arguments: [], result: I32}]}];
		program.objects = [object("Used", ["Shape"], ["area"]), object("Idle", ["Shape"], ["area"])];
		program.functions = [
			builder.finish("main", I32, Ordinary),
			empty("Used.area", Ordinary, [Obj(SymbolTable.intern("Used"))], I32),
			empty("Idle.area", Ordinary, [Obj(SymbolTable.intern("Idle"))], I32)
		];
		var result = IrTypeAwareWalk.run(program, {functions: ["main"], types: []});
		expect(result.reached.exists(sym("Used.area")), "the implementation of a created implementor is reached");
		expect(!result.reached.exists(sym("Idle.area")),
			"the implementation of an implementor nothing creates is not reached");
		// Once the second implementor is created by a root, its implementation is reached too: the edge is re-derived as types grow.
		var grown = IrTypeAwareWalk.run(program, {functions: ["main"], types: [IrTypeIds.id(Obj(SymbolTable.intern("Idle")))]});
		expect(grown.reached.exists(sym("Idle.area")),
			"a created implementor's implementation is reached when the root creates it");
		// Keeping the methods of a created class, as reflection by name needs, reaches the ones nothing calls.
		program.objects = [object("Used", ["Shape"], ["area", "spare"]), object("Idle", ["Shape"], ["area"])];
		program.functions.push(empty("Used.spare", Ordinary, [Obj(SymbolTable.intern("Used"))], I32));
		expect(!IrTypeAwareWalk.run(program, {functions: ["main"], types: []}).reached.exists(sym("Used.spare")),
			"an uncalled method is not reached");
		expect(IrTypeAwareWalk.run(program, {functions: ["main"], types: []}, null, false,
			true).reached.exists(sym("Used.spare")),
			"every method of a created class is reached when asked");
	}

	/** A call to an enum Dynamic helper not made yet reaches the row of its subject, and a missing row is an error. */
	static function typedOperation():Void {
		var builder = new IrBuilder();
		var value = builder.argument("value", Enum(SymbolTable.intern("Color")));
		builder.call(IrEnumDynamicDispatch.boxName(Enum(SymbolTable.intern("Color"))), [value], Dyn);
		builder.returnValue(builder.constVoid());
		var main = builder.finish("main", Void, Ordinary);
		var program = new IrProgram("main");
		program.functions = [main];
		var bare = IrTypeAwareWalk.run(program, {functions: ["main"], types: []}, null, true);
		expect(bare.missingProviders.length == 1,
			"a typed operation with no row is reported once, got " + bare.missingProviders.length);
		expect(bare.demanded.exists(IrProviders.row(Enum(SymbolTable.intern("Color")), ProviderOperation.BoxDynamic)),
			"the demand is recorded");
		// The first walk, before the producers have run, only collects the demand.
		expect(IrTypeAwareWalk.run(program, {functions: ["main"], types: []}).missingProviders.length == 0,
			"without requireProviders a missing row is not an error");
		program.functions.push(empty("$view_Color", Provider(Enum(SymbolTable.intern("Color")), ProviderOperation.ViewDynamic),
			[Array(Dyn)], Array(Dyn)));
		expect(IrTypeAwareWalk.run(program, {functions: ["main"], types: []}, null, true).missingProviders.length == 1,
			"the view helper does not answer a box");
		program.functions.push(empty("$box_Color", Provider(Enum(SymbolTable.intern("Color")), ProviderOperation.BoxDynamic),
			[Enum(SymbolTable.intern("Color"))], Dyn));
		program.functions.push(empty("$other", Provider(Enum(SymbolTable.intern("Shade")), ProviderOperation.BoxDynamic), [Enum(SymbolTable.intern("Shade"))],
			Dyn));
		var served = IrTypeAwareWalk.run(program, {functions: ["main"], types: []}, null, true);
		expect(served.missingProviders.length == 0, "no problem when the row exists");
		expect(served.reached.exists(sym("$box_Color")), "the provider of the subject is reached");
		expect(!served.reached.exists(sym("$view_Color")), "the provider of another operation is not");
		expect(!served.reached.exists(sym("$other")), "the provider of another subject is not");
		program.functions.push(empty("$helper", Ordinary));
		expect(IrTypeAwareWalk.kindlessHelpers(program).join(",") == "$helper", "a $ function with no kind is listed");
	}

	static inline function sym(name:String):compiler.core.Symbol.SymbolId
		return compiler.core.Symbol.SymbolTable.intern(name);
}
