import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.passes.objects.IrTypedDispatch;

class InterfaceValueDispatchMain {
	static function main():Void {
		// A dispatcher and its entries declare what they are; a copy in another ABI, also a copy of one, stands for what its
		// original declares, whatever it is named. A fresh-arguments specialization stands for neither.
		var dispatch = IrTypedDispatch.PREFIX + "6:Reader:read:key",
			dispatcher:IrFunctionKind = Provider(Virtual(SymbolTable.intern("Reader")),
				ProviderOperations.detailed(ProviderOperation.DynamicDispatch, dispatch)),
			entry:IrFunctionKind = Provider(Obj(SymbolTable.intern("Owner")),
				ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry, dispatch));
		for (pair in [
			{dispatcher: dispatcher, entry: entry},
			{
				dispatcher: ScalarArguments("$optional-scalar:d", OptionalScalar("d", dispatcher)),
				entry: ScalarArguments("$optional-scalar:e", OptionalScalar("e", entry))
			}
		]) {
			var found = IrTypedDispatch.entryOf(pair.entry);
			if (IrTypedDispatch.dispatcherOf(pair.dispatcher) != dispatch
				|| IrTypedDispatch.entryOf(pair.dispatcher) != null
				|| found == null || found.dispatch != dispatch || found.object != "Owner"
				|| IrTypedDispatch.dispatcherOf(pair.entry) != null || !IrTypedDispatch.isDispatchOrEntry(pair.entry)
				|| !IrTypedDispatch.isDispatcher(pair.dispatcher))
				throw 'Wrong typed interface role for ${pair.entry}';
		}
		if (IrFunction.copyPath(ScalarArguments("e", OptionalScalar("o", entry)))
			== IrFunction.copyPath(OptionalScalar("e", ScalarArguments("o", entry))))
			throw "Copies made in another order must not pair";
		for (kind in [FreshArguments("d"), Ordinary, GeneratedHelper])
			if (IrTypedDispatch.isDispatchOrEntry(kind))
				throw 'Wrong typed interface role for $kind';
		var value:IrObject = {
			name: "Value",
			isValue: true,
			base: null,
			interfaces: [],
			methods: [],
			fields: [{name: "number", type: I32}]
		};
		var owner:IrObject = {
			name: "Owner",
			isValue: false,
			base: null,
			interfaces: ["Derived"],
			fields: [{name: "value", type: Obj(SymbolTable.intern("Value"))}],
			methods: [
				{name: "read", functionName: compiler.ir.IrSymbol.of("Owner.read")},
				{name: "accept", functionName: compiler.ir.IrSymbol.of("Owner.accept")},
				{name: "plain", functionName: compiler.ir.IrSymbol.of("Owner.plain")}
			]
		};
		var interfaces:Array<IrInterface>= [
			{
				name: "Base",
				bases: [],
				methods: [
					{name: "read", arguments: [], result: Obj(SymbolTable.intern("Value"))}, {
						name: "accept",
						arguments: [Obj(SymbolTable.intern("Value"))],
						result: Void
					}, {
						name: "plain",
						arguments: [],
						result: I32
					}
				]
			},
			{name: "Derived", bases: ["Base"], methods: []}
		];
		var read = new IrBuilder(), self = read.argument("this", Obj(SymbolTable.intern("Owner")));
		read.returnValue(read.fieldGet(self, "value", Obj(SymbolTable.intern("Value"))));
		var accept = new IrBuilder();
		accept.argument("this", Obj(SymbolTable.intern("Owner")));
		accept.argument("value", Obj(SymbolTable.intern("Value")));
		accept.returnValue(accept.constVoid());
		var plain = new IrBuilder();
		plain.argument("this", Obj(SymbolTable.intern("Owner")));
		plain.returnValue(plain.constInt(42));
		var b = new IrBuilder(),
			receiver = b.argument("reader", Virtual(SymbolTable.intern("Derived"))),
			result = b.methodCall(receiver, "read", [], Obj(SymbolTable.intern("Value")));
		b.methodCall(receiver, "accept", [result], Void);
		b.instanceClosure("Base.read", receiver, Function([], Obj(SymbolTable.intern("Value"))));
		b.instanceClosure("Base.accept", receiver, Function([Obj(SymbolTable.intern("Value"))], Void));
		b.returnValue(b.methodCall(receiver, "plain", [], I32));
		var main = b.finish("main", I32, Ordinary),
			original = [
				read.finish("Owner.read", Obj(SymbolTable.intern("Value")), Ordinary),
				accept.finish("Owner.accept", Void, Ordinary),
				plain.finish("Owner.plain", I32, Ordinary), main
			];
		// The rewrite owns the functions' bodies and may edit them in place: count the calls before it.
		var oldMethods = IrRows.count(main, IrOpcode.MethodCall);
		var rewritten = IrTypedDispatch.rewriteValueCalls(original, [value, owner], interfaces);
		if (rewritten[0] != original[0]
			|| rewritten[3] == main) throw "Value interface rewrite did not preserve unchanged functions";
		var prefixed = (body:compiler.ir.IrBody, row:Int) -> StringTools.startsWith(body.symbol(row).name,
			IrTypedDispatch.PREFIX),
			methods = IrRows.count(rewritten[3], IrOpcode.MethodCall, (body, row) -> body.symbol(row).name == "plain"),
			calls = IrRows.count(rewritten[3], IrOpcode.Call, prefixed),
			closures = IrRows.count(rewritten[3], IrOpcode.InstanceClosure, prefixed);
		if (oldMethods != 3 || methods != 1 || calls != 2
			|| closures != 2) throw "Wrong direct/bound value-interface normalization";
		IrTypedDispatch.generate(rewritten,
			compiler.ir.IrProgramIndex.ofTables([value, owner], interfaces), IrTypedDispatch.AT_DISPATCH);
		var length = rewritten.length;
		if (length != original.length + 4) throw "Direct and bound calls did not share their dispatchers";
		IrTypedDispatch.generate(rewritten,
			compiler.ir.IrProgramIndex.ofTables([value, owner], interfaces), IrTypedDispatch.AT_DISPATCH);
		if (rewritten.length != length) throw "Repeated dispatcher generation duplicated definitions";
		var p = new IrProgram("main");
		p.objects = [value, owner];
		p.interfaces = interfaces;
		// The plain interface call goes through its class id dispatch entry, as the pipeline makes it (`IrInterfaceDispatch`).
		p.classIds = compiler.ir.passes.objects.IrClassIds.assignClasses(null, p.objects);
		p.functions = compiler.ir.pipeline.IrFunctionStages.apply("interface-calls",
			new compiler.ir.passes.objects.IrInterfaceDispatch
			.IrInterfaceCalls(compiler.ir.IrProgramIndex.ofTables(p.objects,
			interfaces), true), rewritten);
		compiler.ir.passes.objects.IrInterfaceDispatch.generate(p.functions,
			compiler.ir.IrProgramIndex.ofTables(p.objects, interfaces), p.classIds, true, false);
		p.natives = [
			{
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			},
			{
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			},
			compiler.ir.passes.objects.IrInterfaceDispatch.METHOD_NATIVE
		];
		IrVerifier.verify(p);
		var tables = new compiler.backend.hl.lower.HlTypedMethodTables(p), entries = tables.entries.get("Owner");
		if (entries == null || entries.length != 2) throw "Missing per-class typed entries";
		var lowered = compiler.backend.hl.lower.HlLower.lower(p), privateEntries = 0;
		for (type in lowered.types) switch type {
			case Object(_, _, _, _, methods, _, _, _): for (method in methods) if (method.prototype
				== compiler.backend.hl.HlCode.TYPED_METHOD_PROTOTYPE) privateEntries++;
			default:
		}
		if (privateEntries != 2) throw "HashLink typed entries were emitted as source methods";
		compiler.backend.hl.HlValidator.validate(lowered);
		var stored = compiler.backend.hl.persistence.HlTypeDefStateCodec.encode(lowered.types);
		var restored = compiler.backend.hl.persistence.HlTypeDefStateCodec.decode(stored, lowered.strings.length,
			lowered.globals.length);
		if (compiler.backend.hl.persistence.HlTypeDefStateCodec.encode(restored).compare(stored) != 0)
			throw "Private typed entries did not survive persistence";
		var bad = rewritten.copy();
		for (i in 0...bad.length) if (IrTypedDispatch.entryOf(bad[i].kind) != null) {
			var entry = bad[i];
			bad[i] = entry.copyAs(entry.name, entry.kind, Bool);
			break;
		}
		var invalid = new IrProgram("main");
		invalid.functions = bad;
		invalid.objects = p.objects;
		invalid.interfaces = p.interfaces;
		var badRejected = false;
		try new compiler.backend.hl.lower.HlTypedMethodTables(invalid) catch (error:Dynamic) badRejected =
			Std.string(error).indexOf("Invalid private typed method entry") >= 0;
		if (!badRejected) throw "Unchecked typed method ABI was accepted";
		// Candidate discovery must be fresh even when an existing dispatcher has the same signature.
		IrTypedDispatch.generate(rewritten, compiler.ir.IrProgramIndex.ofTables([value], interfaces),
			IrTypedDispatch.AT_DISPATCH);
		for (fn in rewritten) if (StringTools.startsWith(fn.name, IrTypedDispatch.PREFIX))
			if (IrRows.has(fn, IrOpcode.Call, (body, row) -> {
				var name = body.symbol(row).name;
				name == "Owner.read" || name == "Owner.accept"
					|| StringTools.startsWith(name, IrTypedDispatch.ADAPTER_PREFIX);
			}))
				throw "Regeneration retained a removed implementation";
		IrTypedDispatch.generate(rewritten,
			compiler.ir.IrProgramIndex.ofTables([value, owner], interfaces), IrTypedDispatch.AT_DISPATCH);
		var index = -1;
		for (i in 0...rewritten.length) if (StringTools.startsWith(rewritten[i].name, IrTypedDispatch.PREFIX))
			{
			index = i;
			break;
		}
		if (index < 0) throw "Missing dispatcher definition";
		var existing = rewritten[index];
		rewritten[index] = existing.copyAs(existing.name, Ordinary, Bool);
		var rejected = false;
		try IrTypedDispatch.generate(rewritten,
			compiler.ir.IrProgramIndex.ofTables([value, owner], interfaces),
			IrTypedDispatch.AT_DISPATCH) catch (error:Dynamic) {
			rejected = Std.string(error).indexOf("Conflicting typed dispatch") >= 0;
		}
		if (!rejected) throw "Stale dispatcher signature was accepted";
		splicedEntries();
		Sys.println("PASS: value interface calls and bound inherited methods share typed dispatch; cached IR remains unchanged and regeneration is checked");
	}

	/**
	 * A call site splices an entry with few classes (`IrInterfaceDispatch.SPLICED_TARGETS`) as a class test and a direct call of each
	 * method, never the methods' bodies; an entry with more classes stays one shared function.
	 */
	static function splicedEntries():Void {
		var classes = [for (index in 0...6) 'class Wide$index implements Wide { public function new() {} '
			+ 'public function apply(a:Int):Int return a + $index; }'].join(" ");
		var session = new compiler.Compiler("stdlib");
		session.livePatching = false;
		session.update("Main.hx",
			"interface Narrow { function apply(a:Int):Int; } interface Wide { function apply(a:Int):Int; } "
			+ "class First implements Narrow { public function new() {} public function apply(a:Int):Int return a + 1; } "
			+ "class Second implements Narrow { public function new() {} public function apply(a:Int):Int return a * 2; } "
			+ classes
			+ " function narrow(ops:Array<Narrow>):Int { var sum = 0; for (op in ops) sum = op.apply(sum); return sum; } "
			+ "function wide(ops:Array<Wide>):Int { var sum = 0; for (op in ops) sum = op.apply(sum); return sum; } "
			+ "function main():Int return narrow([new First(), new Second()]) + wide(["
			+ [for (index in 0...6) 'new Wide$index()'].join(", ")
			+ "]);");
		var program = session.compile("Main", null, false).ir;
		var result = new compiler.ir.inspect.IrInterpreter(program).run("Main.main");
		if (result != 2 + 15)
			throw 'spliced interface calls returned $result';
		function calls(target:String):Int {
			var count = 0;
			// Call sites only: an entry that stays a function calls its methods as well.
			for (fn in program.functions)
				if (!compiler.ir.passes.objects.IrInterfaceDispatch.isEntry(fn.name))
					count += IrRows.count(fn, IrOpcode.Call, (body, row) -> body.symbol(row).name == target);
			return count;
		}
		var narrowEntry = compiler.ir.passes.objects.IrInterfaceDispatch.entryName("Narrow", "apply"),
			wideEntry = compiler.ir.passes.objects.IrInterfaceDispatch.entryName("Wide", "apply");
		if (calls(narrowEntry) != 0)
			throw "a call of an entry with two classes was not spliced";
		if (calls("First.apply") == 0 || calls("Second.apply") == 0)
			throw "a spliced entry's method calls were inlined at the call site";
		if (calls(wideEntry) == 0)
			throw "an entry with six classes was spliced";
		// Its arms end in the compare of the class id the search read, which proves the class where ids are the program's.
		for (fn in program.functions)
			if (fn.name == wideEntry && IrRows.count(fn, IrOpcode.ExactTypeTest) != 0)
				throw "an entry's arm tested the exact class after its class id search";
		Sys.println("PASS: call sites splice small interface entries as direct method calls; larger entries stay shared; arms compare class ids");
	}
}
