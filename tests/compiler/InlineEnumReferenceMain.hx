import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.enums.IrInlineEnumCaseAccess.IrInlineEnumReferenceAccess;
import compiler.ir.passes.values.IrValueLaneReference;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.process.Environment;

class InlineEnumReferenceMain {
	static function tempRoot():String {
		var root = Environment.variable("TMPDIR");
		return root == null ? "/tmp" : root;
	}

	static final uniqueStem = "InlineEnumReferenceMain-" + SystemRandom.next(0x7fffffff) + "-";

	static function checkRejected(label:String, make:IrBuilder->IrValue, result:IrType, expected:String) {
		var b = new IrBuilder();
		b.returnValue(make(b));
		var p = new IrProgram("main");
		p.objects = [
			{
				name: "Source",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "code", type: I32}]
			}
		];
		p.functions = [b.finish("main", result, Ordinary)];
		var error = "";
		try
			IrVerifier.verify(p)
		catch (e:Dynamic)
			error = ValueText.of(e);
		if (!error.contains(expected))
			throw "Verifier did not reject " + label + " with " + expected + ": " + error;
	}

	static function main() {
		var b = new IrBuilder(),
			ref = b.newObject("Source"),
			owner = b.valueInit("Payload");
		b.fieldSet(ref, "code", b.constInt(42));
		IrInlineEnumReferenceAccess.write(b, owner, 0, ref);
		var restored = IrInlineEnumReferenceAccess.read(b, owner, 0, Obj(SymbolTable.intern("Source")));
		var picked = b.call("pick", [ref, b.constBool(true)], Obj(SymbolTable.intern("Source"))),
			cleared = b.call("pick", [ref, b.constBool(false)], Obj(SymbolTable.intern("Source")));
		var yes = b.createBlock(),
			no = b.createBlock(),
			next = b.createBlock(),
			next2 = b.createBlock();
		b.branch(b.equal(picked, ref), next, no);
		b.select(next);
		b.branch(b.equal(cleared, b.constNull(Obj(SymbolTable.intern("Source")))), next2, no);
		b.select(next2);
		b.branch(b.equal(ref, restored), yes, no);
		b.select(yes);
		b.returnValue(b.fieldGet(restored, "code", I32));
		b.select(no);
		b.returnValue(b.constInt(1));
		var p = new IrProgram("main");
		p.objects = [
			{
				name: "Source",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "code", type: I32}]
			},
			{
				name: "Payload",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "reference0", type: IrValueLaneReference.type()}]
			}
		];
		p.functions = [b.finish("main", I32, Ordinary)];
		var pick = new IrBuilder(),
			arg = pick.argument("source", Obj(SymbolTable.intern("Source"))),
			keep = pick.argument("keep", Bool),
			storage = pick.valueInit("Payload");
		IrInlineEnumReferenceAccess.write(pick, storage, 0, arg);
		var retained = pick.createBlock(),
			empty = pick.createBlock(),
			done = pick.createBlock();
		pick.branch(keep, retained, empty);
		pick.select(retained);
		var present = pick.fieldGet(storage, "reference0", IrValueLaneReference.type());
		pick.jump(done);
		pick.select(empty);
		pick.fieldSet(storage, "reference0", pick.constNull(IrValueLaneReference.type()));
		var absent = pick.fieldGet(storage, "reference0", IrValueLaneReference.type());
		pick.jump(done);
		pick.select(done);
		var selected = pick.phi(IrValueLaneReference.type(), [
			{block: retained.id, value: present},
			{block: empty.id, value: absent}
		]);
		pick.returnValue(pick.call(IrValueLaneReference.UNPACK, [selected], Obj(SymbolTable.intern("Source"))));
		p.functions.push(pick.finish("pick", Obj(SymbolTable.intern("Source")), Ordinary));
		var entry = new IrBuilder();
		entry.call("__exit", [entry.call("main", [], I32)], Void);
		entry.returnValue(entry.constVoid());
		p.functions.push(entry.finish("entry", Void, Ordinary));
		p.natives = [
			{
				name: "__exit",
				library: "std",
				symbol: "sys_exit",
				arguments: [I32],
				result: Void
			}
		];
		IrVerifier.verify(p);
		var casts = 0;
		for (fn in compiler.backend.hl.lower.HlLower.lower(p).functions)
			for (op in fn.opcodes)
				switch op {
					case UnsafeCast(_, _):
						casts++;
					default:
				}
		if (casts != 4)
			throw "Reference leaves must use two non-boxing casts";
		checkRejected("Dynamic escape", b -> b.toDyn(b.constNull(IrValueLaneReference.type())), Dyn,
			"A value lane reference cannot escape its operation");
		checkRejected("function return", b -> b.constNull(IrValueLaneReference.type()),
			IrValueLaneReference.type(),
			"A value lane reference cannot be returned");
		checkRejected("mismatched field", b -> {
			b.fieldGet(b.newObject("Source"), "code", IrValueLaneReference.type());
			return b.constInt(42);
		}, I32, "Unknown or mismatched IR field");
		if (new IrInterpreter(p).run() != 42)
			throw "reference interpreter";
		for (target in [
			compiler.backend.BackendTarget.HashLink,
			compiler.backend.BackendTarget.Wasm32,
			compiler.backend.BackendTarget.WasmGc
		]) {
			p.entryPoint = target == HashLink ? "entry" : "main";
			var bytes = target == HashLink ? new compiler.backend.hl.HlBackend().compile(p, {
				target: target,
				debugNames: true
			})
				.bytes : new compiler.backend.wasm.WasmBackend().compile(p, {
					target: target,
					debugNames: true,
					wasmGcAllocationCount: target == WasmGc,
					wasmMemoryStats: target == Wasm32
				}).bytes;
			var path = tempRoot() + "/" + uniqueStem + "reference-payload-" + ValueText.of(target)
				+ (target == HashLink ? ".hl" : ".wasm");
			HostFiles.writeBytes(path, bytes);
			var command = target == HashLink ? TestHashLink.vm() : "node";
			var js =
				'const fs=require("fs");const e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;const count=e.__allocation_count||e["haxeon.memory.allocation_count"];const before=count();if(e.main()!==42)throw Error("reference payload");if(count()-before>1)throw Error("reference-slot box allocation: "+(count()-before));console.log(count()-before);';
			var child = new TestProcess(command, target == HashLink ? [path] : ["-e", js, path]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				code = child.exitCode();
			child.close();
			HostFiles.deleteFile(path);
			if (code != (target == HashLink ? 42 : 0))
				throw ValueText.of(target) + ": " + code + " " + output + " " + error;
			if (target != HashLink)
				println(ValueText.of(target) + " managed reference program allocations: " + output.trim());
		}
		checkCollectedRoots();
		println("PASS: reference payload fields retain object identity and payload on all targets");
	}

	static function checkCollectedRoots():Void {
		for (target in [
			compiler.backend.BackendTarget.HashLink,
			compiler.backend.BackendTarget.Wasm32,
			compiler.backend.BackendTarget.WasmGc
		]) {
			var p = new IrProgram("checkRoot");
			p.objects = [
				{
					name: "RootSource",
					isValue: false,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "code", type: I32}]
				},
				{
					name: "RootPayload",
					isValue: true,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "reference0", type: IrValueLaneReference.type()}]
				}
			];
			p.staticFields = [{name: "root", type: Obj(SymbolTable.intern("RootPayload"))}];
			var prepare = new IrBuilder(),
				source = prepare.newObject("RootSource"),
				payload = prepare.valueInit("RootPayload");
			prepare.fieldSet(source, "code", prepare.constInt(42));
			IrInlineEnumReferenceAccess.write(prepare, payload, 0, source);
			prepare.rowsIn(prepare.currentBlock()).store(IrOpcode.GlobalSet, [payload], IrSymbol.of("root").id,
				IrPosition.generated("test"));
			prepare.returnValue(prepare.constVoid());
			var check = new IrBuilder(),
				saved = check.freshValue("v", Obj(SymbolTable.intern("RootPayload")));
			check.rowsIn(check.currentBlock()).plain(IrOpcode.GlobalGet, saved, IrSymbol.of("root").id,
				IrPosition.generated("test"));
			var restored = IrInlineEnumReferenceAccess.read(check, saved, 0, Obj(SymbolTable.intern("RootSource")));
			check.returnValue(check.fieldGet(restored, "code", I32));
			p.functions = [
				prepare.finish("prepareRoot", Void, Ordinary, null, false,
					compiler.ir.IrFunction.IrRetention.Expose),
				check.finish("checkRoot", I32, Ordinary)
			];
			if (target == HashLink) {
				p.natives = [
					{
						name: "major",
						library: "std",
						symbol: "gc_major",
						arguments: [],
						result: Void
					},
					{
						name: "__exit",
						library: "std",
						symbol: "sys_exit",
						arguments: [I32],
						result: Void
					}
				];
				var entry = new IrBuilder();
				entry.call("prepareRoot", [], Void);
				entry.call("major", [], Void);
				// The constructor's stack frame has gone. Reuse any incorrectly freed source slot.
				for (_ in 0...128) {
					var garbage = entry.newObject("RootSource");
					entry.fieldSet(garbage, "code", entry.constInt(-1));
				}
				entry.call("major", [], Void);
				entry.call("__exit", [entry.call("checkRoot", [], I32)], Void);
				entry.returnValue(entry.constVoid());
				p.functions.push(entry.finish("entry", Void, Ordinary));
				p.entryPoint = "entry";
			}
			IrVerifier.verify(p);
			var bytes = target == HashLink ? new compiler.backend.hl.HlBackend().compile(p, {
				target: target,
				debugNames: true
			})
				.bytes : new compiler.backend.wasm.WasmBackend().compile(p, {target: target, debugNames: true}).bytes;
			var path = tempRoot() + "/" + uniqueStem + "gc-roots-" + ValueText.of(target)
				+ (target == HashLink ? ".hl" : ".wasm");
			HostFiles.writeBytes(path, bytes);
			try {
				var js =
					'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;e.prepareRoot();for(let i=0;i<3;i++)global.gc();if(e.main()!==42)throw Error("reference payload lost its only root");';
				var child = new TestProcess(target == HashLink ? TestHashLink.vm() : "node",
					target == HashLink ? [path] : [
						"--expose-gc",
						"-e",
						js,
						path
					]);
				var out = child.stdout.text(),
					err = child.stderr.text(),
					code = child.exitCode();
				child.close();
				if (code != (target == HashLink ? 42 : 0))
					throw ValueText.of(target) + " reference root: " + code + " " + out + " " + err;
			} catch (error:Dynamic) {
				HostFiles.deleteFile(path);
				throw error;
			}
			HostFiles.deleteFile(path);
		}
	}
}
