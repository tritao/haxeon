import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmValidator;
import compiler.backend.wasm.lower.WasmOptimizer;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBuilder;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/** A remainder by a constant power of two, lowered without a division, keeps the sign and value of the division's. */
class WasmGcPowerOfTwoRemainderMain {
	static function main():Void {
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "") throw "TMPDIR is required";
		var temp = new TestProcess("mktemp", ["-d", root + "/wasm-gc-remainder.XXXXXX"]),
			dir = (temp.stdout.text()).trim(),
			status = temp.exitCode();
		temp.close();
		if (status != 0 || dir == "") throw "Cannot create Wasm remainder test directory";
		reductions();
		var path = dir + "/test.wasm";
		// Every power and its negation (the last is the most negative `Int`), and divisors that still divide.
		var divisors = [1, -1, 3, -6, 139968];
		for (exponent in 1...32) {
			divisors.push(1 << exponent);
			if (exponent < 31) divisors.push(-(1 << exponent));
		}
		var script = 'const fs=require("fs"),d=Number(process.argv[2]);'
			+ 'const e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;'
			+ 'const v=[0,1,-1,2,-2,7,-7,100,-100,2147483647,-2147483647,-2147483648];'
			+ 'for(let k=1;k<31;k++)for(const b of [1<<k,-(1<<k)])v.push(b-1,b,b+1);'
			+ 'for(const x of v)if(e.main(x|0)!==((x|0)%d|0))throw Error((x|0)+" % "+d+" gave "+e.main(x|0));';
		try {
			for (divisor in divisors)
				for (target in [WasmGc, Wasm32]) {
					var builder = new IrBuilder(), value = builder.argument("value", I32);
					builder.returnValue(builder.mod(value, builder.constInt(divisor)));
					var program = new IrProgram("main");
					program.functions = [builder.finish("main", I32, Ordinary)];
					HostFiles.writeBytes(path,
						new WasmBackend().compile(program, {target: target, debugNames: true}).bytes);
					// `--` keeps node from reading a negative divisor as one of its options.
					if (ProcessStatus.run("node", ["-e", script, "--", path, '$divisor']) != 0)
						throw '$target remainder by $divisor differs from the division';
				}
		} catch (error:Dynamic) {
			if (HostFiles.exists(path)) HostFiles.deleteFile(path);
			HostFiles.deleteDirectory(dir);
			throw error;
		}
		if (HostFiles.exists(path)) HostFiles.deleteFile(path);
		HostFiles.deleteDirectory(dir);
		println('PASS: Wasm remainders by ${divisors.length} constants match the division');
	}

	/** Which remainders `WasmOptimizer` writes without a division, by where their divisor comes from. */
	static function reductions():Void {
		// Local 0 is the parameter, 1 and 2 are the function's own.
		expectDivisions("constant", 0, [LocalGet(0), I32Const(8), I32RemS, Return]);
		expectDivisions("constant local, read in a later block", 1, [
			I32Const(-16), LocalSet(1),
			Block(null), LocalGet(0), I32Const(3), I32RemS, Drop, End,
			LocalGet(0), LocalGet(1), I32RemS, Return
		]);
		expectDivisions("reused local", 1, [
			I32Const(3), LocalSet(1), LocalGet(0), LocalGet(1), I32RemS, LocalSet(2),
			I32Const(4), LocalSet(1), LocalGet(0), If(null), Nop, End, LocalGet(0), LocalGet(1), I32RemS, Return
		]);
		expectDivisions("local reused for a value", 1, [
			I32Const(4), LocalSet(1), LocalGet(0), LocalSet(1), LocalGet(0), LocalGet(1), I32RemS, Return
		]);
		expectDivisions("local written in a branch", 1, [
			I32Const(3), LocalSet(1), LocalGet(0), If(null), I32Const(4), LocalSet(1), End,
			LocalGet(0), LocalGet(1), I32RemS, Return
		]);
		expectDivisions("parameter", 1, [I32Const(5), LocalGet(0), I32RemS, Return]);
		expectDivisions("one", 1, [LocalGet(0), I32Const(1), I32RemS, Return]);
	}

	/** Optimizes `body` and checks that `left` of its remainders still divide. */
	static function expectDivisions(name:String, left:Int, body:Array<WasmInstruction>):Void {
		var module = new WasmModule("remainders");
		module.addFunction(new WasmFunction("main", {parameters: [I32], results: [I32]}, [{type: I32}, {type: I32}],
			body));
		WasmOptimizer.optimizeModule(module);
		WasmValidator.validate(module);
		var divisions = 0;
		for (instruction in module.functions[0].body)
			if (instruction.match(I32RemS))
				divisions++;
		if (divisions != left)
			throw '$name left $divisions divisions: ${module.functions[0].body}';
	}
}
