import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.lower.WasmIrLowering;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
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
						new WasmBackend().compile(WasmIrLowering.run(program),
						{target: target, debugNames: true}).bytes);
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

	/** Which remainders `WasmIrLowering` writes without a division, by where their divisor comes from. */
	static function reductions():Void {
		expectDivisions("constant", 0, (builder, value) -> builder.mod(value, builder.constInt(8)));
		expectDivisions("constant from an earlier block", 0, (builder, value) -> {
			var divisor = builder.constInt(-16), next = builder.createBlock();
			var first = builder.mod(value, builder.constInt(4));
			builder.jump(next);
			builder.select(next);
			return builder.add(first, builder.mod(value, divisor));
		});
		expectDivisions("parameter", 1, (builder, value) -> builder.mod(builder.constInt(5), value));
		expectDivisions("one", 1, (builder, value) -> builder.mod(value, builder.constInt(1)));
		expectDivisions("not a power", 1, (builder, value) -> builder.mod(value, builder.constInt(6)));
		expectDivisions("64-bit", 1,
			(builder, value) -> builder.int64ToInt(builder.mod(builder.intToInt64(value), builder.constInt(8, I64))));
	}

	/**
	 * Lowers `main(value)` returning what `body` makes and checks that `left` of its remainders still divide, that the given
	 * program still has its own, and that a memo gives the same function again.
	 */
	static function expectDivisions(name:String, left:Int, body:(IrBuilder, IrValue) -> IrValue):Void {
		var builder = new IrBuilder(), value = builder.argument("value", I32);
		builder.returnValue(body(builder, value));
		var program = new IrProgram("main"), fn = builder.finish("main", I32, Ordinary);
		program.functions = [fn];
		var written = divisions(fn), memo = new WasmFunctionMemo();
		memo.begin("", false);
		var lowered = WasmIrLowering.run(program, memo);
		IrVerifier.verify(lowered);
		if (divisions(lowered.functions[0]) != left)
			throw '$name left ${divisions(lowered.functions[0])} divisions, not $left';
		if (program.functions[0] != fn || divisions(fn) != written)
			throw '$name edited the program it was given';
		if ((lowered == program) != (written == left))
			throw '$name copied a program with nothing to lower, or lowered one in place';
		memo.begin("", false);
		if (WasmIrLowering.run(program, memo).functions[0] != lowered.functions[0])
			throw '$name lowered an unchanged function anew';
	}

	static function divisions(fn:IrFunction):Int {
		var body = fn.encodedBody(), count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Mod)
					count++;
				row = body.nextRow(row);
			}
		}
		return count;
	}
}
