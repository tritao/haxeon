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

class InlineEnumDynamicReachMain {
	static final enums = ["DirectIntent", "ArrayIntent", "MapIntent", "ClosureIntent"];

	static function main():Void {
		for (inlining in [false, true]) for (target in ["hl", "wasm32", "wasm-gc"])
			check(target, inlining);
		println("PASS: Dynamic class escape follows class, array, map, and closure fields to nested enums");
	}

	static function check(target:String, inlining:Bool):Void {
		var driver = new Compiler("stdlib");
		driver.configure("inline-dynamic-reach-" + target + "-" + inlining, "inline-dynamic-reach",
			BackendTargets.defines(target));
		driver.options = new CompileOptions({inlining: inlining});
		driver.update("Main.hx", HostFiles.readText("tests/programs/inline-enum-dynamic-reach.hx"));
		var program = driver.compile("Main").ir;
		var laneTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget = switch target {
			case "hl": HashLink;
			case "wasm32": Wasm32;
			default: WasmGc;
		}, eligibility = new compiler.ir.passes.enums.IrInlineEnumEligibility(program,
			new compiler.ir.passes.enums.IrInlineEnumLayout(program.enums, program.objects,
			target == "wasm-gc" ? 64 : 32,
			laneTarget));
		for (name in enums) {
			var declaration = program.enums.find(entry -> entry.name == name);
			if (declaration == null || declaration.inlineStorage != null)
				throw '$name was not kept boxed after transitive Dynamic escape on $target inline=$inlining';
			if (eligibility.reasons.get(name) != "Dynamic escape")
				throw '$name was not rejected by the transitive Dynamic escape graph on $target inline=$inlining: ${eligibility.reasons.get(name)}';
		}

		var root = Environment.variable("TMPDIR");
		if (root == null || root == "") root = "/tmp";
		var stem = root + "/inline-dynamic-reach-" + target + "-" + inlining + "-" + SystemRandom.next(0x7fffffff),
			module = stem + (target == "hl" ? ".hl" : ".wasm");
		if (target == "hl") {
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
			if (status != 42) throw '$target inline=$inlining dynamic-reach module failed ($status): $error';
		} else {
			var backendTarget:BackendTarget = target == "wasm32" ? Wasm32 : WasmGc,
				bytes = new WasmBackend().compile(program, {
					target: backendTarget,
					debugNames: true,
					wasmMemoryStats: target == "wasm32",
					wasmGcAllocationCount: target == "wasm-gc"
				}).bytes;
			HostFiles.writeBytes(module, bytes);
			var js =
				'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;'
				+ 'if(e.main()!==42)throw Error("dynamic reach result");';
			var process = new TestProcess("node", ["-e", js, module]),
				error = process.stderr.text(),
				status = process.exitCode();
			process.close();
			if (status != 0) throw '$target inline=$inlining dynamic-reach module failed ($status): $error';
		}
		if (HostFiles.exists(module)) HostFiles.deleteFile(module);
		println('PASS: $target inline=$inlining transitive Dynamic escape retains boxed enum fields');
	}
}
