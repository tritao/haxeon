import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import platform.HostFiles;

class WasmDeepStructureMain {
	static function main():Void {
		var builder = new IrBuilder();
		for (_ in 0...1500) {
			var next = builder.createBlock();
			builder.jump(next);
			builder.select(next);
		}
		builder.returnValue(builder.constInt(42));
		var program = new IrProgram("main");
		program.functions = [builder.finish("main", I32, Ordinary)];
		for (target in [Wasm32, WasmGc]) {
			var binary = new WasmBackend().compile(program, {target: target, debugNames: false});
			var path = 'out/wasm-deep-structure-$target.wasm';
			HostFiles.writeBytes(path, binary.bytes);
			var process = new TestProcess("node", [
				"-e",
				'const fs=require("fs"); '
					+ 'const instance=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1])),{}); '
					+ 'if(instance.exports.main()!==42) throw Error("wrong result");',
				path
			]);
			var error = process.stderr.text(), status = process.exitCode();
			process.close();
			if (HostFiles.exists(path)) HostFiles.deleteFile(path);
			if (status != 0) throw 'deep $target function failed: $error';
		}
		println("PASS: deep structured Wasm functions execute on both targets");
	}
}
