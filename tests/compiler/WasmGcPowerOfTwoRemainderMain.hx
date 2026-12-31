import compiler.backend.wasm.WasmBackend;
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
			for (divisor in divisors) {
				var builder = new IrBuilder(), value = builder.argument("value", I32);
				builder.returnValue(builder.mod(value, builder.constInt(divisor)));
				var program = new IrProgram("main");
				program.functions = [builder.finish("main", I32, Ordinary)];
				HostFiles.writeBytes(path,
					new WasmBackend().compile(program, {target: WasmGc, debugNames: true}).bytes);
				// `--` keeps node from reading a negative divisor as one of its options.
				if (ProcessStatus.run("node", ["-e", script, "--", path, '$divisor']) != 0)
					throw 'Wasm GC remainder by $divisor differs from the division';
			}
		} catch (error:Dynamic) {
			if (HostFiles.exists(path)) HostFiles.deleteFile(path);
			HostFiles.deleteDirectory(dir);
			throw error;
		}
		if (HostFiles.exists(path)) HostFiles.deleteFile(path);
		HostFiles.deleteDirectory(dir);
		println('PASS: Wasm GC remainders by ${divisors.length} constants match the division');
	}
}
