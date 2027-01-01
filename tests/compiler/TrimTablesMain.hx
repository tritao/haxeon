import compiler.backend.hl.incremental.HlTrimmedTables;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrReachability;
import runtime.ValueText;

/**
 * `IrReachability.trimTables` writes a module from the reached program: a class a reached function names only through a type value stays, and an unreferenced
 * class, native and global go.
 */
class TrimTablesMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function object(name:String):IrObject
		return {
			name: name,
			isValue: false,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};

	static function main():Void {
		var builder = new IrBuilder();
		builder.typeValue(Obj(SymbolTable.intern("Named")));
		// A native call whose declared signature names classes that no value of the function has the type of.
		builder.call("calledNative", [builder.constNull(Dyn)], Dyn);
		builder.returnValue(builder.constInt(0));
		var program = new IrProgram("main");
		program.objects = [object("Named"), object("Unused"), object("Declared"), object("Returned")];
		program.natives = [
			{
				name: "unusedNative",
				library: "std",
				symbol: "unused_native",
				arguments: [],
				result: Void
			},
			{
				name: "calledNative",
				library: "std",
				symbol: "called_native",
				arguments: [Obj(SymbolTable.intern("Declared"))],
				result: Obj(SymbolTable.intern("Returned"))
			}
		];
		program.staticFields = [{name: "Unused.global", type: I32}];
		program.functions = [builder.finish("main", I32, Ordinary)];
		var walk = IrReachability.walkWithGeneratedRuntimeRoots(program, "main", null, true);
		IrReachability.trimTables(program, walk);
		var names = [for (kept in program.objects) kept.name];
		expect(names.indexOf("Named") >= 0, 'A class named only by a type value was trimmed: $names');
		expect(names.indexOf("Unused") < 0, 'An unreferenced class stayed: $names');
		expect(names.indexOf("Declared") >= 0 && names.indexOf("Returned") >= 0,
			'A class named only by the signature of a kept native was trimmed: $names');
		expect([for (native in program.natives) native.name].join(",") == "calledNative",
			"An uncalled native stayed or the called one went");
		var broken = new IrProgram("main");
		broken.functions = [];
		broken.natives = program.natives;
		var named = false;
		try
			IrReachability.checkTables(broken)
		catch (error:Dynamic)
			named = ValueText.of(error).contains('names class "Declared"');
		expect(named, "The table check did not name the class a native signature needs");
		expect(program.staticFields.length == 0, "An unused global stayed");

		// Pre-pruned plain builds trim declaration tables directly via `trimTablesFromProgram` / `HlPlainBuild.trim`
		// without running a second reachability walk.
		var prePruned = new IrProgram("main");
		prePruned.reachedNatives = new compiler.core.Symbol.SymbolMap<Bool>();
		prePruned.objects = [
			{
				name: "Named",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [],
				methods: [
					{name: "live", functionName: compiler.ir.IrSymbol.of("main")},
					{name: "pruned", functionName: compiler.ir.IrSymbol.of("gone")}
				]
			},
			object("Unused"),
			object("Declared"),
			object("Returned")
		];
		prePruned.natives = [
			{
				name: "unusedNative",
				library: "std",
				symbol: "unused_native",
				arguments: [],
				result: Void
			},
			{
				name: "calledNative",
				library: "std",
				symbol: "called_native",
				arguments: [Obj(SymbolTable.intern("Declared"))],
				result: Obj(SymbolTable.intern("Returned"))
			}
		];
		prePruned.staticFields = [{name: "Unused.global", type: I32}];
		prePruned.functions = program.functions.copy();
		var trimmed = compiler.backend.hl.incremental.HlPlainBuild.trim(prePruned, true);
		var trimmedNames = [for (kept in trimmed.objects) kept.name];
		expect(trimmedNames.indexOf("Named") >= 0 && trimmedNames.indexOf("Unused") < 0
			&& trimmedNames.indexOf("Declared") >= 0 && trimmedNames.indexOf("Returned") >= 0,
			'HlPlainBuild.trim kept wrong classes: $trimmedNames');
		expect(trimmed.objects[0].methods.length == 1 && trimmed.objects[0].methods[0].name == "live",
			"HlPlainBuild.trim did not drop dangling method entries");
		expect([for (native in trimmed.natives) native.name].join(",") == "calledNative",
			"HlPlainBuild.trim kept an uncalled native or dropped the called one");
		expect(trimmed.staticFields.length == 0, "HlPlainBuild.trim kept an unused global");
		testKeptTables(prePruned);
		println("PASS: trimming the module tables keeps a class named by a type value and keeps a class named by the signature of a kept native, and drops unreferenced classes, natives and globals");
	}

	/** The tables a session keeps from its last trim stand for a program only while the trim would read the same of it. */
	static function testKeptTables(program:IrProgram):Void {
		var uses = ["N:calledNative", "C:Named"], trimmed = program.copy();
		var tables = new HlTrimmedTables(trimmed, uses, 0);
		IrReachability.trimTablesFromSummary(trimmed, uses);
		tables.made(trimmed);
		var next = program.copy();
		expect(tables.holdsFor(next, uses.copy()), "Kept tables did not hold for the same program");
		tables.applyTo(next);
		tables.verify(next);
		expect([for (kept in next.objects) kept.name].join(",") == "Named,Declared,Returned"
			&& next.natives.length == 1 && next.staticFields.length == 0,
			"Kept tables differ from the trim's");
		next.natives.push(program.natives[0]);
		var again = program.copy();
		tables.applyTo(again);
		expect(again.natives.length == 1, "A native added to one program reached the kept tables");
		expect(!tables.holdsFor(program.copy(), ["N:calledNative"]), "Kept tables held for other uses");
		function changed(change:(IrProgram) -> Void, what:String):Void {
			var other = program.copy();
			change(other);
			expect(!tables.holdsFor(other, uses), 'Kept tables held for a program with $what');
		}
		changed(other -> other.objects = other.objects.concat([object("Added")]), "another class");
		changed(other -> other.staticFields = [{name: "Unused.global", type: F64}], "a global of another type");
		changed(other -> other.natives.pop(), "one native fewer");
		changed(other -> other.interfaces = [{name: "Added", bases: [], methods: []}], "another interface");
		changed(other -> other.functions = [], "no functions");
	}
}
