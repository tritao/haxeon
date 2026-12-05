import compiler.backend.wasm.WasmBackend;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;
import sys.io.File;

/** Numeric handles held in Dynamic must not retain an object whose address equals the handle. */
class WasmHandleGcLeafMain {
	static function main():Void {
		var provenance = SourceProvenance.generated("handle-gc-leaf"), program = new IrProgram("main");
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
			{name: "victim", type: Obj("Victim")},
			{name: "handle", type: Dyn},
			{name: "garbage", type: Obj("Garbage")}
		];
		var main = new IrBuilder();
		main.returnValue(main.constInt(42));
		var make = new IrBuilder(), victim = make.newObject("Victim");
		make.rowsIn(make.currentBlock()).store(IrOpcode.GlobalSet, [victim], IrSymbol.of("victim").id,
			IrPosition.of(provenance));
		make.returnValue(victim);
		program.functions = [
			main.finish("main", I32, Ordinary),
			make.finish("make", Obj("Victim"), Ordinary)
		];
		for (entry in [{name: "holdType", type: TypeRef}, {name: "holdCallback", type: Abstract("native_callback")}]) {
			var hold = new IrBuilder(), handle = hold.argument("handle", entry.type), boxed = hold.toDyn(handle);
			hold.rowsIn(hold.currentBlock()).store(IrOpcode.GlobalSet, [boxed], IrSymbol.of("handle").id,
				IrPosition.of(provenance));
			var none = hold.constNull(Obj("Victim"));
			hold.rowsIn(hold.currentBlock()).store(IrOpcode.GlobalSet, [none], IrSymbol.of("victim").id,
				IrPosition.of(provenance));
			hold.returnValue(hold.constVoid());
			program.functions.push(hold.finish(entry.name, Void, Ordinary));
		}
		var collect = new IrBuilder(), garbage = collect.newObject("Garbage");
		collect.rowsIn(collect.currentBlock()).store(IrOpcode.GlobalSet, [garbage], IrSymbol.of("garbage").id,
			IrPosition.of(provenance));
		collect.returnValue(collect.constVoid());
		program.functions.push(collect.finish("collect", Void, Ordinary));
		var wasm = new WasmBackend().compile(program, {
			target: Wasm32,
			debugNames: true,
			wasmGcStress: true,
			exports: ["make", "holdType", "holdCallback", "collect"]
		}).bytes,
			directory = Sys.getEnv("TMPDIR");
		if (directory == null || directory == "") directory = Sys.getCwd() + "/out/test-tools";
		if (!sys.FileSystem.exists(directory)) sys.FileSystem.createDirectory(directory);
		var path = '$directory/haxeon-handle-leaf-${Std.random(0x7fffffff)}.wasm';
		File.saveBytes(path, wasm);
		var script = 'const fs=require("fs"), m=new WebAssembly.Module(fs.readFileSync(process.argv[1])); '
			+ 'for(const hold of ["holdType","holdCallback"]) { const e=new WebAssembly.Instance(m).exports, victim=e.make(); '
			+ 'e[hold](victim); const before=new DataView(e.memory.buffer).getInt32(victim-12,true); e.collect(); '
			+ 'const after=new DataView(e.memory.buffer).getInt32(victim-12,true); '
			+ 'if(!(before&1) || (after&1)) throw Error(hold+" retained the victim: "+before+" / "+after); }';
		var process = new sys.io.Process("node", ["-e", script, path]),
			error = process.stderr.readAll().toString(),
			status = process.exitCode();
		process.close();
		sys.FileSystem.deleteFile(path);
		if (status != 0) throw 'Wasm32 numeric handle GC leaf failed: $error';
		Sys.println("PASS: erased callback and type handles are GC leaves");
	}
}
