import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.inspect.IrInterpreter;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/** The cost of synthesized tag equality is independent of the number of cases and of inlining. */
class EnumTagEqualityMain {
	static function main():Void {
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true])
				check(target, inlining);
		println("PASS: 32-case tag equality is one scalar comparison on all targets, with inlining off/on");
	}

	static function check(target:String, inlining:Bool):Void {
		var session = new Compiler("stdlib");
		session.configure("tag-equality-" + target + inlining, "tag-equality",
			BackendTargets.defines(target));
		session.options = new CompileOptions({inlining: inlining});
		var cases = [for (index in 0...32) "C" + index + ";"].join(" ");
		session.update("Main.hx",
			'enum Wide implements Hashable { $cases } '
			+ 'struct Pair implements Equatable { public final value:Wide; public function new(value:Wide) this.value=value; } '
			+ 'class Compare { @:expose public static function same(left:Wide, right:Wide):Bool return left==right; } '
			+ 'function main():Int { var first:Null<Wide>=null, second:Null<Wide>=C31; '
			+ 'if (first==second || second!=C31 || !Compare.same(C31,C31) || Compare.same(C0,C31)) return 1; '
			+ 'return new Pair(C31)==new Pair(C31) && new Pair(C0)!=new Pair(C31) ? 42 : 2; }');
		var program = session.compile("Main").ir,
			scalarComparisons = 0,
			kinds = [for (fn in program.functions) fn.name => fn.kind];
		for (fn in program.functions) {
			var body = fn.body, same = fn.name == "Compare.same";
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.Call if ((switch kinds.get(body.symbol(row).name) {
						case EnumEquality(_), Provider(_, _): true;
						default: false;
					})):
						if (body.operandCount(row) == 2
						&& compiler.ir.IrVerifier.sameType(body.valueType(body.operand(row, 0)),
						EnumTag(SymbolTable.intern("Wide"))))
						throw "Typed tag equality retained a helper call";
					case IrOpcode.Equal if (same):
						var left = body.valueType(body.operand(row, 0)), right = body.valueType(body.operand(row, 1));
						if (!compiler.ir.IrVerifier.sameType(left, EnumTag(SymbolTable.intern("Wide")))
							|| !compiler.ir.IrVerifier.sameType(right, left))
							throw "Tag equality still compares extracted indices";
						scalarComparisons++;
					case IrOpcode.EnumIndex if (same):
						throw "Direct tag equality retained a dead index extraction";
					case IrOpcode.Call if (same):
						throw "Tag comparison must make no allocating or equality calls";
					default:
				}
		}
		if (scalarComparisons != 1 || new IrInterpreter(program).run("Main.main") != 42)
			throw "Tag equality changed its scalar shape or nullable/field semantics";
		var bytes = target == "hl" ? new compiler.backend.hl.HlBackend().compile(program, {
			target: HashLink,
			sources: session.sourceAnchors(),
			developmentMetadata: false,
			debugNames: true
		})
			.bytes : new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				developmentMetadata: false,
				debugNames: true
			}).bytes;
		var temp = Environment.variable("TMPDIR");
		if (temp == null)
			temp = "out";
		var path = temp + "/tag-equality-" + target + inlining + "-" + SystemRandom.next(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		HostFiles.writeBytes(path, bytes);
		try {
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'if(e.main()!==42||!e["Compare.same"](32,32)||e["Compare.same"](1,32))throw Error("tag equality");';
			var child = new TestProcess(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				js,
				path
			]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + ": " + status + " " + output + " " + error;
		} catch (error:Dynamic) {
			HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
	}
}
