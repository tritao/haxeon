import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmCompositeType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValidator;
import compiler.backend.wasm.gc.WasmGcTypeSealing;
import compiler.backend.wasm.lower.WasmExceptionLowering;
import compiler.backend.wasm.lower.WasmOptimizer;
import platform.HostFiles;
import platform.ProcessStatus;
import std.bytes.Bytes;
import std.process.Environment;

/**
 * A Wasm GC object is made with its fields across calls, except where a handler could see that a throwing call left it
 * unmade, and a release module declares its leaf structs final and their never-written fields immutable.
 */
class WasmGcStructSealingMain {
	static final module = new WasmModule("struct-sealing");

	static function add(name:String, type:WasmFunctionType, locals:Array<WasmLocal>, body:Array<WasmInstruction>):Int {
		var index:Int = module.addFunction(new WasmFunction(name, type, locals, body));
		module.exports.push({name: name, functionIndex: index});
		return index;
	}

	static function main():Void {
		// The types are one recursion group: a node of two nodes, a pair, and a base class with its subclass.
		var node = 0,
			pair = 1,
			base = 2,
			derived = 3,
			nodeRef:WasmValueType = Ref({nullable: true, heap: Type(node)});
		function i32Fields(count:Int):WasmCompositeType
			return Struct([for (_ in 0...count) {type: Value(I32), mutable: true}]);
		module.addRecGroup([
			{
				finalType: false,
				supertypes: [],
				composite: Struct([{type: Value(nodeRef), mutable: true}, {type: Value(nodeRef), mutable: true}])
			},
			{finalType: false, supertypes: [], composite: i32Fields(2)},
			{finalType: false, supertypes: [], composite: i32Fields(1)},
			{finalType: false, supertypes: [base], composite: i32Fields(2)}
		]);
		var unary:WasmFunctionType = {parameters: [I32], results: [I32]},
			pairLocal:WasmLocal = {type: Ref({nullable: true, heap: Type(pair)})},
			nodeLocal:WasmLocal = {type: nodeRef};
		module.exceptionTagType = module.typeIndex({parameters: [I32], results: []});
		var check = add("checked", unary, [], [
			LocalGet(0), I32Const(0), I32LtS, If(null), LocalGet(0), Throw(0), End,
			LocalGet(0), Return
		]);

		// The object is made before both recursive calls.
		var makeIndex = module.functionCount();
		var make = add("make", {parameters: [I32], results: [nodeRef]}, [nodeLocal, nodeLocal, nodeLocal], [
			LocalGet(0), I32Eqz, If(null), StructNewDefault(node), Return, End,
			LocalGet(0), I32Const(1), I32Sub, LocalSet(0),
			StructNewDefault(node), LocalSet(1),
			LocalGet(0), Call(makeIndex), LocalSet(2),
			LocalGet(0), Call(makeIndex), LocalSet(3),
			LocalGet(1), LocalGet(2), StructSet(node, 0),
			LocalGet(1), LocalGet(3), StructSet(node, 1),
			LocalGet(1), Return
		]);
		var countIndex = module.functionCount();
		add("count", {parameters: [nodeRef], results: [I32]}, [], [
			LocalGet(0), RefIsNull, If(null), I32Const(0), Return, End,
			LocalGet(0), StructGet(node, 0), Call(countIndex),
			LocalGet(0), StructGet(node, 1), Call(countIndex), I32Add, I32Const(1), I32Add, Return
		]);
		add("tree", unary, [], [LocalGet(0), Call(make), Call(countIndex), Return]);

		// Fields 0 = 5 and 1 = checked(x): a handler reads field 0 of the object whose second value threw.
		var construct:Array<WasmInstruction> = [
			StructNewDefault(pair), LocalSet(1),
			LocalGet(1), I32Const(5), StructSet(pair, 0),
			LocalGet(1), LocalGet(0), Call(check), StructSet(pair, 1),
			LocalGet(1), StructGet(pair, 1), Return
		],
			readFirst:Array<WasmInstruction> = [LocalGet(1), StructGet(pair, 0), Return];
		var caught = add("caught", unary, [pairLocal],
			[Try(null)].concat(construct).concat([Catch(0), Drop]).concat(readFirst).concat([End, Unreachable]));
		var tabled = add("tabled", unary, [pairLocal],
			[Block(I32), TryTable(null, [Tag(0, 0)])].concat(construct)
			.concat([End, Unreachable, End, Drop])
			.concat(readFirst));
		// Neither a handler's own body nor what follows a `try` is protected by it.
		var handling = add("handling", unary, [pairLocal],
			[
				Try(null), LocalGet(0), Call(check), Return,
				Catch(0), Drop, I32Const(1), LocalSet(0)
			].concat(construct)
			.concat([End, Unreachable]));
		var after = add("after", unary, [pairLocal],
			[Try(null), LocalGet(0), Call(check), Drop, Catch(0), Drop, End].concat(construct));

		// Field 1 is written after its object is made, so it stays mutable.
		add("bump", unary, [pairLocal], [
			LocalGet(0), LocalGet(0), StructNew(pair), LocalSet(1),
			LocalGet(1), LocalGet(0), I32Const(1), I32Add, StructSet(pair, 1),
			LocalGet(1), StructGet(pair, 0), LocalGet(1), StructGet(pair, 1), I32Add, Return
		]);
		add("inherited", unary, [], [
			LocalGet(0), StructNew(base), StructGet(base, 0),
			LocalGet(0), LocalGet(0), StructNew(derived), StructGet(derived, 1), I32Add, Return
		]);

		WasmOptimizer.compactAndOptimizeModule(module);
		function has(index:Int, matches:(WasmInstruction) -> Bool):Bool
			return module.functionAt(index).body.any(matches);
		for (index in [make, handling, after])
			expect(!has(index, i -> i.match(StructSet(_, _))),
				'A call kept an object from being made with its fields: ${module.functionAt(index).body}');
		// Only the field written before the call is folded: the object is made, then the call, then its other write.
		for (index in [caught, tabled]) {
			var body = module.functionAt(index).body, made = -1, called = -1, written = -1;
			for (position in 0...body.length)
				switch body[position] {
					case StructNew(_) | StructNewDefault(_): made = position;
					case Call(_): called = position;
					case StructSet(_, _): written = position;
					default:
				}
			expect(made >= 0 && made < called && called < written,
				'An object a handler reads was made after a call: $body');
		}

		// As in a build: exceptions take their `try_table` form, then the finished module is sealed.
		WasmExceptionLowering.lower(module);
		WasmGcTypeSealing.run(module);
		expectType(node, true, [false, false]);
		expectType(pair, true, [false, true]);
		expectType(base, false, [true]);
		expectType(derived, true, [true, true]);
		WasmValidator.validate(module);
		var encoded = WasmEncoder.encode(module);
		// A final struct with no supertype is its composite type alone, with no `sub` prefix.
		expect(contains(encoded, [0x4e, 4, 0x5f, 2, 0x63, node, 0, 0x63, node, 0, 0x5f, 2, 0x7f, 0, 0x7f, 1, 0x50]),
			"The sealed types are not encoded compactly");
		run(encoded);
		println("PASS: Wasm GC structs are made across calls and sealed");
	}

	static function expectType(index:Int, final_:Bool, mutable:Array<Bool>):Void {
		var type = module.knownTypeAt(index);
		var found = switch type.composite {
			case Struct(fields): [for (field in fields) field.mutable];
			default: [];
		};
		expect(type.finalType == final_ && found.join(",") == mutable.join(","),
			'Type $index: final ${type.finalType}, mutable fields ${found.join(", ")}');
	}

	static function contains(bytes:Bytes, pattern:Array<Int>):Bool {
		for (start in 0...bytes.length - pattern.length + 1) {
			var index = 0;
			while (index < pattern.length && bytes.get(start + index) == pattern[index])
				index++;
			if (index == pattern.length)
				return true;
		}
		return false;
	}

	static function run(bytes:Bytes):Void {
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "")
			throw "TMPDIR is required";
		var temp = new TestProcess("mktemp", ["-d", root + "/wasm-gc-sealing.XXXXXX"]),
			dir = temp.stdout.text().trim(),
			status = temp.exitCode();
		temp.close();
		if (status != 0 || dir == "")
			throw "Cannot create Wasm struct sealing test directory";
		var path = dir + "/module.wasm";
		HostFiles.writeBytes(path, bytes);
		var js =
			'let e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports,got=[e.tree(4),e.caught(-1),e.caught(7),e.tabled(-1),e.tabled(7),e.handling(-1),e.handling(3),e.after(9),e.bump(4),e.inherited(3)].join();if(got!=="31,5,7,5,7,1,3,9,9,6")throw Error("sealed module changed behavior: "+got)';
		var passed = ProcessStatus.run("node", ["-e", js, path]) == 0;
		HostFiles.deleteFile(path);
		HostFiles.deleteDirectory(dir);
		expect(passed, "The sealed module changed behavior");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw "WasmGcStructSealingMain: " + message;
	}
}
