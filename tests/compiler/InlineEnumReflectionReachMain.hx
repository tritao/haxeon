import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.hl.HlBackend;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

class InlineEnumReflectionReachMain {
	static function main():Void {
		for (inlining in [false, true])
			for (target in ["hl", "wasm32", "wasm-gc"])
				check(target, inlining);
		println("PASS: reflection reach keeps nested enum fields boxed on all targets");
	}

	static function check(target:String, inlining:Bool):Void {
		var driver = new Compiler("stdlib");
		driver.configure("inline-reflection-reach-" + target + "-" + inlining, "inline-reflection-reach",
			BackendTargets.defines(target));
		// Reflection reach is what is checked: the program reads and writes fields through Reflect.
		driver.options = new CompileOptions({inlining: inlining});
		driver.update("Main.hx", HostFiles.readText("tests/programs/inline-enum-reflection-reach.hx"));
		var result = driver.compile("Main");
		for (name in ["ReflectedIntent", "AnonymousIntent"]) {
			var declaration = result.ir.enums.find(entry -> entry.name == name);
			if (declaration == null || declaration.inlineStorage != null)
				throw '$name was not kept boxed on $target inline=$inlining';
		}

		var root = Environment.variable("TMPDIR");
		if (root == null || root == "") root = "/tmp";
		var stem = root + "/inline-reflection-reach-" + target + "-" + inlining + "-" + SystemRandom.next(0x7fffffff),
			module = stem + (target == "hl" ? ".hl" : ".wasm");
		if (target == "hl") {
			var program = result.ir;
			program.natives.push({name: "exit", library: "std", symbol: "sys_exit", arguments: [I32], result: Void});
			var entry = new IrBuilder();
			entry.call("exit", [entry.call("Main.main", [], I32)], Void);
			entry.returnValue(entry.constVoid());
			program.functions.push(entry.finish("entry", Void, Ordinary));
			program.entryPoint = "entry";
			HostFiles.writeBytes(module, new HlBackend().compile(program, {
				target: HashLink,
				debugNames: true,
				sources: driver.sourceAnchors()
			})
				.bytes);
			var vm = TestHashLink.directory(),
				process = new TestProcess(vm == null ? TestHashLink.vm() : vm + "/hl", [module]),
				error = process.stderr.text(),
				status = process.exitCode();
			process.close();
			if (status != 42) throw '$target inline=$inlining reflection module failed ($status): $error';
		} else {
			var backendTarget:BackendTarget = target == "wasm32" ? Wasm32 : WasmGc,
				bytes = new WasmBackend().compile(result.ir, {
					target: backendTarget,
					debugNames: true,
					wasmMemoryStats: target == "wasm32",
					wasmGcAllocationCount: target == "wasm-gc"
				}).bytes;
			HostFiles.writeBytes(module, bytes);
			var js =
				'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;'
				+ 'const r=e.main();if(r!==42)throw Error("reflection result "+r);';
			var process = new TestProcess("node", ["-e", js, module]),
				error = process.stderr.text(),
				status = process.exitCode();
			process.close();
			if (status != 0) throw '$target inline=$inlining reflection module failed ($status): $error';
		}
		if (HostFiles.exists(module)) HostFiles.deleteFile(module);
		println('PASS: $target inline=$inlining transitive reflection get/set and field listings');
	}
}
