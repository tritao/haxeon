import compiler.CompileOptions;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes;
import compiler.backend.wasm.linear.WasmLinearContext;
import compiler.backend.wasm.linear.WasmLinearRuntime;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrPosition;

/** The stringifier is built once, complete, in its own slot: an orphan copy duplicated the whole of it. */
@:access(compiler.backend.wasm.gc.WasmGcModuleBuilder)
class WasmStringFinalizationMain {
	static function main():Void {
		checkSlots();
		checkSharedLinearFormatter();
		checkSharedGcFormatter();
		checkGcPayloadLayout();
		checkSharedEnumDescriptors();
		checkGcDescriptorWidths();
		checkGcDescriptorKeys();
		checkGcWideDescriptorExecution();
		checkReachableEnums();
		checkPrunedTagDeclarations();
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true])
				checkExecution(target, inlining);
	}

	/** Adding constructors changes metadata, not the shared formatter's instruction count. */
	static function checkSharedLinearFormatter():Void {
		function instructionCount(cases:Int):Int {
			var program = new IrProgram("main"),
				constructors:Array<compiler.ir.Ir.IrEnumCase> = [];
			for (i in 0...cases)
				constructors.push({name: "Case" + i, params: [I32]});
			program.enums = [{name: "Sample", cases: constructors}];
			program.natives = [
				{
					name: "__std_string",
					library: "haxeon_runtime",
					symbol: "__std_string",
					arguments: [Dyn],
					result: Bytes
				}
			];
			var module = new WasmModule(), functions:Map<String, Int> = [], strings:Map<String, Int> = [], index = 8;
			module.runtimeTypeIds = WasmTypeIdPlan.forProgram(program);
			for (text in ["null", "Object", "true", "false", ",", ")"]) {
				strings.set(text, index);
				index += 8;
			}
			var allocator = module.addFunction(new WasmFunction("allocator", {parameters: [I32], results: [I32]}, [], [
				I32Const(0),
				Return
			]));
			var context = new WasmLinearContext(module, program, new WasmLayout(program), {
				target: Wasm32,
				debugNames: true
			}, {
				functions: functions,
				globals: [],
				rootGlobals: [],
				strings: strings,
				heapStart: 0,
				rootBase: 0,
				rootTop: 0,
				rootFrameTop: 0,
				rootLimit: 0,
				markStackTop: 0,
				heapState: 0,
				reflectionTable: 0,
				reflectionCount: 0,
				reflectionBytes: null
			});
			context.allocatorFunction = allocator;
			context.enumStringDescriptors = new EnumStringDescriptors(program, ["Sample" => true], program.enums);
			context.enumStringTable = 256;
			context.enumStringRows = 1;
			WasmLinearRuntime.register(context, [for (native in program.natives) native.name => true]);
			return module.functions[Needed.present(functions.get("__std_string"), "__std_string")].body.length;
		}
		if (instructionCount(1) != instructionCount(100))
			throw "Enum constructors grew the shared Wasm32 formatter";
		Sys.println("PASS: enum constructors do not grow the shared Wasm32 formatter");
	}

	static function checkSharedGcFormatter():Void {
		function instructionCount(cases:Int, enums:Int):Int {
			var program = new IrProgram("main"),
				constructors:Array<compiler.ir.Ir.IrEnumCase> = [];
			for (i in 0...cases)
				constructors.push({name: "Case" + i, params: [I32]});
			program.enums = [for (i in 0...enums) {
				name: "Sample" + i, cases: constructors
			}];
			var selected:Map<String, Bool> = [];
			for (entry in program.enums)
				selected.set(entry.name, true);
			var plan = new compiler.backend.wasm.gc.WasmGcTypePlan(program),
				module = new WasmModule();
			var functions:Map<String, Int> = [
				"__std_string" => 0,
				"__haxeon_enum_string_name" => 1,
				"__dynamic_text_concat" => 2
			];
			var context = new compiler.backend.wasm.gc.WasmGcContext(module, plan, functions, [], []);
			context.enumStringDescriptors = new EnumStringDescriptors(program, selected, program.enums);
			context.enumStringTable = {
				segment: 0,
				words: 1,
				names: cases,
				dataGlobal: 0,
				cacheGlobal: 1,
				dataTypeIndex: 0,
				cacheTypeIndex: 0,
				narrow: true
			};
			var next = 2;
			var representation = new compiler.backend.wasm.gc.WasmGcRepresentation(context).forFunction({
				allocateLocal: _ -> next++,
				exceptionTag: null,
				body: null
			});
			return representation.stdStringBody(0, 1).length;
		}
		if (instructionCount(1, 1) != instructionCount(100, 1) || instructionCount(1, 1) != instructionCount(1, 100))
			throw "Enum constructors grew the shared Wasm GC formatter";
		Sys.println("PASS: enum types and constructors do not grow the shared Wasm GC formatter");
	}

	/** Formatter data types must not alter the recursive group that defines enum identity. */
	static function checkGcPayloadLayout():Void {
		var program = new IrProgram("main");
		program.enums = [
			{name: "Payload", cases: [{name: "None", params: []}, {name: "Item", params: [I32, F64, Dyn]}]}
		];
		var plan = new compiler.backend.wasm.gc.WasmGcTypePlan(program),
			module = new WasmModule();
		plan.addTo(module);
		function encodeGroup():haxe.io.Bytes {
			var isolated = new WasmModule();
			isolated.types.push(module.types[0]);
			return compiler.backend.wasm.WasmEncoder.encode(isolated);
		}
		var originalGroup = encodeGroup(), originalCount = module.types.length;
		var context = new compiler.backend.wasm.gc.WasmGcContext(module, plan, [], [], []);
		context.enumStringDescriptors = new EnumStringDescriptors(program, ["Payload" => true], program.enums);
		var representation = new compiler.backend.wasm.gc.WasmGcRepresentation(context);
		compiler.backend.wasm.gc.WasmGcModuleBuilder.addGcEnumStringTable(module, plan, context, representation);
		if (originalGroup.compare(encodeGroup()) != 0 || module.types.length <= originalCount)
			throw "Enum stringification changed the Wasm GC recursive type group";
		switch module.typeAt(plan.enumConstructorType("Payload", 1)).composite {
			case Struct(fields) if (fields.length == compiler.backend.wasm.gc.WasmGcTypePlan.ENUM_HEADER_FIELDS + 3):
			default:
				throw "Stringification changed the Wasm GC enum payload layout";
		}
		Sys.println("PASS: enum stringification preserves the Wasm GC recursive type group and payload fields");
	}

	/** Both backends consume one logical selection and intern equal kind/tag sequences. */
	static function checkSharedEnumDescriptors():Void {
		var program = new IrProgram("main");
		program.enums = [
			{
				name: "Carrier",
				cases: [
					{name: "First", params: [I32, EnumTag(SymbolTable.intern("TagA"))]},
					{name: "Second", params: [I32, EnumTag(SymbolTable.intern("TagB"))]},
					{name: "Other", params: [EnumTag(SymbolTable.intern("TagA")), I32]},
					{name: "Empty", params: []}
				]
			},
			{name: "Unused", cases: [{name: "Hidden", params: [I32]}]}
		];
		var declarations = program.enums.concat([
			{name: "TagA", cases: [{name: "Same", params: []}]},
			{name: "TagB", cases: [{name: "Same", params: []}]}
		]);
		var model = new EnumStringDescriptors(program, ["Carrier" => true], declarations),
			cases = model.groups[0].cases;
		if (model.groups.length != 1
			|| !model.hasPayload
			|| cases[0].descriptor != cases[1].descriptor
			|| cases[0].descriptor == cases[2].descriptor
			|| cases[3].descriptor != -1)
			throw "Enum string descriptor selection or interning is inconsistent";
		if (model.names().join("|") != "First(|Second(|Other(|Empty|Same|Same|Same")
			throw "Enum string descriptor names or tags are inconsistent";
		Sys.println("PASS: shared enum string descriptors select names and intern matching field kinds");
	}

	/** The compact table must also support modules exceeding 16-bit offsets or table slots. */
	static function checkGcDescriptorWidths():Void {
		function make(name:String, matcher:Int):compiler.backend.wasm.gc.WasmGcEnumStringTable {
			var program = new IrProgram("main");
			program.enums = [{name: "E", cases: [{name: name, params: []}]}];
			return new compiler.backend.wasm.gc.WasmGcEnumStringTable(new EnumStringDescriptors(program, ["E" => true],
				program.enums), ["E" => [-1]],
				["E" => matcher]);
		}
		var small = make("Short", 17),
			bigName = make(StringTools.lpad("X", "x", 70000), 17),
			bigSlot = make("Short", 70000);
		if (!small.narrow || bigName.narrow || bigSlot.narrow)
			throw "Wrong enum descriptor word width";
		if (small.bytes.getUInt16(8) != 17 || bigSlot.bytes.getInt32(16) != 70000)
			throw "Enum descriptor slot was truncated";
		Sys.println("PASS: enum descriptor slots and long names retain their full width");
	}

	/** Distinct logical tag types must not share a descriptor because their names contain separators. */
	static function checkGcDescriptorKeys():Void {
		var program = new IrProgram("main");
		program.enums = [
			{
				name: "Carrier",
				cases: [
					{name: "First", params: [EnumTag(SymbolTable.intern("A")), EnumTag(SymbolTable.intern("B"))]},
					{name: "Second", params: [EnumTag(SymbolTable.intern("A;e:B"))]}
				]
			}
		];
		var declarations = program.enums.concat([
			{name: "A", cases: [{name: "A1", params: []}]},
			{name: "B", cases: [{name: "B1", params: []}]},
			{name: "A;e:B", cases: [{name: "Combined", params: []}]}
		]);
		var table = new compiler.backend.wasm.gc.WasmGcEnumStringTable(new EnumStringDescriptors(program,
			["Carrier" => true], declarations),
			["Carrier" => [
				1,
				2
			]], ["Carrier" => 0]);
		if (!table.narrow)
			throw "Expected compact descriptors";
		var casesAt = table.bytes.getUInt16(6 * 2),
			first = table.bytes.getUInt16((casesAt + 1) * 2),
			second = table.bytes.getUInt16((casesAt + 4) * 2);
		if (first == second)
			throw "Distinct enum tag descriptors were merged";
		Sys.println("PASS: enum tag descriptor keys distinguish separator-containing names");
	}

	/** Exercise the wide descriptor encoding in an actual GC module. */
	static function checkGcWideDescriptorExecution():Void {
		var name = StringTools.lpad("X", "x", 65536);
		var session = new compiler.Compiler("stdlib");
		session.configure("enum-string-wide", "enum-string-wide",
			compiler.backend.BackendTargets.defines("wasm-gc"));
		// Std.string of a Dynamic is the dynamic stringifier whose wide descriptors this executes.
		session.options = new CompileOptions({compatHaxe: true});
		session.update("Main.hx",
			'enum LongName { $name(v:Int); } function main():Int { var value:Dynamic = $name(7); return Std.string(value).length == 65539 ? 42 : 1; }');
		var program = session.compile("Main").ir;
		var bytes = new compiler.backend.wasm.WasmBackend().compile(program, {target: WasmGc, debugNames: false}).bytes;
		var script =
			'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(0))).exports;if(e.main()!==42)throw Error("wide descriptor");';
		var child = new sys.io.Process("node", ["-e", script]);
		child.stdin.write(bytes);
		child.stdin.close();
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			status = child.exitCode();
		child.close();
		if (status != 0)
			throw output + error;
		Sys.println("PASS: wide enum string descriptors execute on Wasm GC");
	}

	static function checkSlots():Void {
		var program = new IrProgram("main");
		program.natives = [
			{
				name: "__std_string",
				library: "haxeon_runtime",
				symbol: "__std_string",
				arguments: [Dyn],
				result: Bytes
			}
		];
		var module = new WasmModule(), functions:Map<String, Int> = [], strings:Map<String, Int> = [], index = 8;
		module.runtimeTypeIds = WasmTypeIdPlan.forProgram(program);
		for (text in ["null", "Object", "true", "false"]) {
			strings.set(text, index);
			index += 8;
		}
		var allocator = module.addFunction(new WasmFunction("allocator", {parameters: [I32], results: [I32]}, [], [
			I32Const(0),
			Return
		])),
			context = new WasmLinearContext(module, program, new WasmLayout(program),
				{target: Wasm32, debugNames: true}, {
					functions: functions,
					globals: [],
					rootGlobals: [],
					strings: strings,
					heapStart: 0,
					rootBase: 0,
					rootTop: 0,
					rootFrameTop: 0,
					rootLimit: 0,
					markStackTop: 0,
					heapState: 0,
					reflectionTable: 0,
					reflectionCount: 0,
					reflectionBytes: null
				});
		context.allocatorFunction = allocator;
		WasmLinearRuntime.register(context, [for (native in program.natives) native.name => true]);
		if (functions.get("__std_string") == null)
			throw "Missing stringifier";
		// Numbers are formatted by the program's runtime.WasmStrings, not by functions the runtime builds.
		var found = 0;
		for (fn in module.functions)
			if (fn.name == "__std_string")
				found++;
		if (found != 1)
			throw 'Expected one "__std_string", found $found';
		Sys.println("PASS: the dynamic stringifier is built once");
	}

	static function checkReachableEnums():Void {
		var program = new IrProgram("main");
		program.enums = [
			{name: "Live", cases: [{name: "LiveCase", params: [I32]}]},
			{name: "Dead", cases: [{name: "DeadCase", params: [I32]}]},
			{name: "TypedOnly", cases: [{name: "TypedCase", params: [I32]}]}
		];
		function make(name:String, enumName:String):compiler.ir.IrFunction {
			var b = new compiler.ir.IrBuilder(),
				value = b.constInt(7),
				result = b.freshValue("v", Enum(SymbolTable.intern(enumName)));
			b.rowsIn(b.currentBlock()).makeEnum(result, enumName, 0, [value], IrPosition.generated("test"));
			if (enumName == "Live") {
				b.toDyn(result);
				var typedOnly = b.freshValue("v", Enum(SymbolTable.intern("TypedOnly")));
				b.rowsIn(b.currentBlock()).makeEnum(typedOnly, "TypedOnly", 0, [value], IrPosition.generated("test"));
			}
			b.returnValue(b.constInt(42));
			return b.finish(name, I32, Ordinary);
		}
		program.functions = [make("main", "Live"), make("unused", "Dead")];
		var reached = new compiler.core.Symbol.SymbolMap<Bool>();
		reached.set(compiler.core.Symbol.SymbolTable.intern("main"), true);
		var selected = compiler.backend.wasm.WasmModuleSupport.stringifiableEnums(program, reached);
		if (!selected.exists("Live") || selected.exists("Dead") || selected.exists("TypedOnly"))
			throw "enum formatting includes an unreachable or non-escaping enum";
		var exposed = new compiler.ir.IrBuilder();
		exposed.argument("hostValue", Dyn);
		exposed.returnValue(exposed.constInt(42));
		program.functions.push(exposed.finish("entry", I32, Ordinary, null, false, Expose));
		reached.set(compiler.core.Symbol.SymbolTable.intern("entry"), true);
		if (!compiler.backend.wasm.WasmModuleSupport.stringifiableEnums(program, reached).exists("Dead"))
			throw "an exposed Dynamic parameter must preserve possible enum inputs";
		Sys.println("PASS: enum formatting follows reachable escapes and host inputs");
	}

	static function checkPrunedTagDeclarations():Void {
		var program = new IrProgram("main");
		program.enums = [
			{name: "TagOnly", cases: [{name: "One", params: []}, {name: "Two", params: []}]},
			{name: "Payload", cases: [{name: "With", params: [EnumTag(SymbolTable.intern("TagOnly"))]}]}
		];
		program.natives = [
			{
				name: "__std_string",
				library: "haxeon_runtime",
				symbol: "__std_string",
				arguments: [Dyn],
				result: Bytes
			}
		];
		var b = new compiler.ir.IrBuilder(),
			tag = b.constNull(EnumTag(SymbolTable.intern("TagOnly"))),
			payload = b.freshValue("v", Enum(SymbolTable.intern("Payload")));
		b.rowsIn(b.currentBlock()).makeEnum(payload, "Payload", 0, [tag], IrPosition.generated("test"));
		b.call("__std_string", [b.toDyn(payload)], Bytes);
		b.returnValue(b.constInt(42));
		program.functions = [b.finish("main", I32, Ordinary)];
		if (Lambda.exists(compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(program).enums,
			entry -> entry.name == "TagOnly"))
			throw "the test requires a tag-only enum with no physical descriptor";
		for (target in ([Wasm32, WasmGc]:Array<BackendTarget>)) {
			var bytes = new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target,
				debugNames: true,
				developmentMetadata: false
			}).bytes;
			if (!containsBytes(bytes, "One"))
				throw 'missing logical tag name for $target';
		}
		Sys.println("PASS: release stringification keeps tag names without a boxed descriptor");
	}

	static function containsBytes(bytes:haxe.io.Bytes, text:String):Bool {
		var needle = haxe.io.Bytes.ofString(text);
		for (offset in 0...(bytes.length - needle.length + 1)) {
			var matches = true;
			for (index in 0...needle.length)
				if (bytes.get(offset + index) != needle.get(index)) {
					matches = false;
					break;
				}
			if (matches)
				return true;
		}
		return false;
	}

	static function checkExecution(target:String, inlining:Bool):Void {
		var session = new compiler.Compiler("stdlib");
		session.configure("string-finalization-" + target + inlining, "string-finalization",
			compiler.backend.BackendTargets.defines(target));
		// Std.string is the dynamic stringification checked here.
		session.options = new CompileOptions({inlining: inlining, compatHaxe: true});
		session.update("Main.hx",
			'enum Tone { Dark; Light; Shade(value:Int); } enum Unused { NeverSeen(value:Int); } '
			+ 'class Label { public function new() {} public function toString():String return "label"; } '
			+ 'function main():Int { var number:Dynamic=17, tone:Dynamic=Light, payload:Dynamic=Shade(7), label:Dynamic=new Label(); '
			+ 'return Std.string(number)=="17" && Std.string(tone)=="Light" && Std.string(payload)=="Shade(7)" && Std.string(label)=="label" '
			+ '&& Std.string(true)=="true" && Std.string(null)=="null" ? 42 : 1; }');
		var program = session.compile("Main").ir;
		var binary = target == "hl" ? new compiler.backend.hl.HlBackend().compile(program, {
			target: HashLink,
			debugNames: true,
			sources: session.sourceAnchors()
		})
			.bytes : new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true
			}).bytes;
		if (target != "hl" && containsBytes(binary, "NeverSeen("))
			throw target + " emitted formatting for an unreachable enum";
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null)
			temp = "/tmp";
		var path = temp + "/string-finalization-" + target + inlining + "-" + Std.random(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		sys.io.File.saveBytes(path, binary);
		try {
			var script =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'if(e.main()!==42)throw Error("dynamic stringification");';
			var child = new sys.io.Process(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				script,
				path
			]);
			var output = child.stdout.readAll().toString(),
				error = child.stderr.readAll().toString(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + " inline=" + inlining + ": " + output + error;
		} catch (error:Dynamic) {
			sys.FileSystem.deleteFile(path);
			throw error;
		}
		sys.FileSystem.deleteFile(path);
		Sys.println("PASS: dynamic stringification " + target + " inline=" + inlining);
	}
}
