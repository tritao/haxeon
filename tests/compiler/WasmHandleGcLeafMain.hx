import compiler.backend.wasm.WasmBackend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.Files;
import std.process.Environment;

/** Numeric handles held in Dynamic must not retain an object whose address equals the handle. */
class WasmHandleGcLeafMain {
	static function main():Void {
		var position = IrPosition.generated("handle-gc-leaf"), program = new IrProgram("main");
		program.objects = [
			{
				name: "Victim",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [{name: "number", type: I32}],
				methods: []
			},
			{
				name: "Garbage",
				isValue: false,
				base: null,
				interfaces: [],
				fields: [for (index in 0...8) {
					name: 'field$index', type: I32
				}],
				methods: []
			}
		];
		program.staticFields = [
			{name: "victim", type: Obj(SymbolTable.intern("Victim"))},
			{name: "handle", type: Dyn},
			{name: "garbage", type: Obj(SymbolTable.intern("Garbage"))}
		];
		var main = new IrBuilder();
		main.returnValue(main.constInt(42));
		var make = new IrBuilder(), victim = make.newObject("Victim");
		make.rowsIn(make.currentBlock()).store(IrOpcode.GlobalSet, [victim], IrSymbol.of("victim").id,
			position);
		make.returnValue(victim);
		program.functions = [
			main.finish("main", I32, Ordinary),
			make.finish("make", Obj(SymbolTable.intern("Victim")), Ordinary)
		];
		for (entry in [
			{name: "holdType", type: TypeRef},
			{name: "holdCallback", type: Abstract(SymbolTable.intern("native_callback"))}
		]) {
			var hold = new IrBuilder(), handle = hold.argument("handle", entry.type), boxed = hold.toDyn(handle);
			hold.rowsIn(hold.currentBlock()).store(IrOpcode.GlobalSet, [boxed], IrSymbol.of("handle").id,
				position);
			var none = hold.constNull(Obj(SymbolTable.intern("Victim")));
			hold.rowsIn(hold.currentBlock()).store(IrOpcode.GlobalSet, [none], IrSymbol.of("victim").id,
				position);
			hold.returnValue(hold.constVoid());
			program.functions.push(hold.finish(entry.name, Void, Ordinary));
		}
		var collect = new IrBuilder(), garbage = collect.newObject("Garbage");
		collect.rowsIn(collect.currentBlock()).store(IrOpcode.GlobalSet, [garbage], IrSymbol.of("garbage").id,
			position);
		collect.returnValue(collect.constVoid());
		program.functions.push(collect.finish("collect", Void, Ordinary));
		var wasm = new WasmBackend().compile(program, {
			target: Wasm32,
			debugNames: true,
			wasmGcStress: true,
			exports: ["make", "holdType", "holdCallback", "collect"]
		}).bytes,
			directory = Environment.variable("TMPDIR");
		if (directory == null || directory == "") directory = Files.workingDirectory().toString() + "/out/test-tools";
		if (!HostFiles.exists(directory)) HostFiles.createDirectory(directory);
		var path = '$directory/haxeon-handle-leaf-${SystemRandom.next(0x7fffffff)}.wasm';
		HostFiles.writeBytes(path, wasm);
		var script = 'const fs=require("fs"), m=new WebAssembly.Module(fs.readFileSync(process.argv[1])); '
			+ 'for(const hold of ["holdType","holdCallback"]) { const e=new WebAssembly.Instance(m).exports, victim=e.make(); '
			+ 'e[hold](victim); const before=new DataView(e.memory.buffer).getInt32(victim-12,true); '
			+ 'for(let i=0;i<8;i++) e.collect(); '
			+ 'const after=new DataView(e.memory.buffer).getInt32(victim-12,true); '
			+ 'if(!(before&1) || (after&1)) throw Error(hold+" retained the victim: "+before+" / "+after); }';
		var process = new TestProcess("node", ["-e", script, path]),
			error = process.stderr.text(),
			status = process.exitCode();
		process.close();
		HostFiles.deleteFile(path);
		if (status != 0) throw 'Wasm32 numeric handle GC leaf failed: $error';
		println("PASS: erased callback and type handles are GC leaves");
	}
}
