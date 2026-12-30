import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.ir.Ir;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/** One paired release program: fields, scalar calls, closures and arrays have no tag representation cost. */
class EnumTagReleaseSizeMain {
	static function main():Void {
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) {
				var integer = compile(target, inlining, false),
					nominal = compile(target, inlining, true);
				if (nominal.length > integer.length)
					throw target + " tag representation overhead: " + nominal.length + " > " + integer.length;
				run(target, integer);
				run(target, nominal);
				println("SIZE " + target + " inline=" + inlining + " Int=" + integer.length + " enum="
					+ nominal.length);
				checkReflection(target, inlining);
				for (reader in readers)
					checkText(target, inlining, reader);
			}
	}

	/**
	 * Expressions whose text the runtime gives from a tag no code boxes: it finds the tag in an enum's argument, in a field, or as
	 * what a closure or a method returns to a caller that knows no types. The tag's type must still name its cases there.
	 */
	static final readers = [
		{code: '(Held("x",pick()):Dynamic)', text: "Held(x,On)"},
		{code: '(Held("x",null):Dynamic)', text: "Held(x,null)"},
		{code: 'runtime.DynamicAccess.field(new Owner(),"mode")', text: "On"},
		{code: '(pick:Dynamic)()', text: "On"},
		{code: '(new Owner():Dynamic).go()', text: "On"}
	];

	static function checkText(target:String, inlining:Bool, reader:{code:String, text:String}):Void {
		var session = newSession(target, inlining);
		session.update("Main.hx",
			'enum Mode { Off; On; Hot; }\nenum Holding { None; Held(name:String,mode:Null<Mode>); }'
			+ '\nvar picked=1;\nfunction pick():Mode return picked>1 ? Off : On;'
			+ '\nclass Owner { public var mode:Mode=pick(); public function new() {} public function go():Mode return mode; }'
			+ '\nfunction main():Int { var found=runtime.ValueText.of(${reader.code}); picked=2; return pick()==Off && found=="${reader.text}" ? 42 : 1; }');
		run(target, encode(session.compile("Main").ir, target, session.sourceAnchors()));
		println('PASS: release tag text $target inline=$inlining: ${reader.code}');
	}

	static function newSession(target:String, inlining:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.configure("tag-release-size", "tag-release-size",
			compiler.backend.BackendTargets.defines(target));
		session.options = new CompileOptions({inlining: inlining});
		session.livePatching = false;
		session.developmentMetadata = false;
		return session;
	}

	static function compile(target:String, inlining:Bool, nominal:Bool):std.bytes.Bytes {
		var session = newSession(target, inlining);
		session.update("Main.hx",
			(nominal ? 'enum Mode implements Equatable { Off; On; Hot; }'
			: 'enum abstract Mode(Int) { var Off=1; var On=2; var Hot=3; }')
			+ '\nclass Holder { public var mode:Mode; public function new(mode:Mode) this.mode=mode; }'
			+ '\nfunction same(a:Mode,b:Mode):Bool return a==b;'
			+ '\nfunction main():Int { var x:Dynamic=17, y:Dynamic=18; var h=new Holder(On), a:Array<Mode>=[Off,On,Hot], f:Mode->Mode=function(v:Mode):Mode return v; '
			+ 'a[0]=h.mode; return x!=y && same(a[0],f(On)) && a[2]==Hot ? 42 : 1; }');
		var program = session.compile("Main").ir;
		// Only `Mode` is the program's: the standard library modules every program has may keep descriptors of their own (Wasm keeps
		// what nothing reaches until its builders walk the program).
		if (nominal
			&& compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program).any(entry -> entry.name == "Mode"))
			throw "Unobserved tag retained a boxed descriptor";
		return encode(program, target, session.sourceAnchors());
	}

	static function checkReflection(target:String, inlining:Bool):Void {
		var session = newSession(target, inlining);
		session.update("Main.hx",
			'enum Mode implements Equatable { Off; On; Hot; }'
			+ '\nclass Inner { public var mode:Mode; public function new() mode=On; }'
			+ '\nclass Outer { public var inner:Inner; public function new() inner=new Inner(); }'
			+ '\nfunction main():Int { var owner=new Outer(), d:Dynamic=owner, inner=runtime.DynamicAccess.field(d,"inner");'
			+ '\nif(runtime.DynamicAccess.fields(d).length!=1 || runtime.DynamicAccess.fields(inner).length!=1 || runtime.DynamicAccess.field(inner,"mode")!=On) return 1;'
			+ '\nruntime.DynamicAccess.setField(inner,"mode",Hot); if(owner.inner.mode!=Hot) return 2;'
			+ '\nvar record={nested:{mode:On}}, exposed:Dynamic=record, child=runtime.DynamicAccess.field(exposed,"nested");'
			+ '\nif(runtime.DynamicAccess.fields(exposed).length!=1 || runtime.DynamicAccess.fields(child).length!=1 || runtime.DynamicAccess.field(child,"mode")!=On) return 5;'
			+ '\nruntime.DynamicAccess.setField(child,"mode",Hot); if(record.nested.mode!=Hot) return 6;'
			+ '\nvar values:Array<Mode>=[Off,On], erased:Dynamic=values, view:Array<Dynamic>=cast erased;'
			+ '\nvar recovered:Mode=cast view[1]; if(runtime.EnumOf.enumIndex(recovered)!=1) return 3; view[0]=Hot; return values[0]==Hot ? 42 : 4; }');
		var program = session.compile("Main").ir;
		if (!compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program).any(entry -> entry.name == "Mode"))
			throw "Transitive reflection lost its boxed enum descriptor";
		run(target, encode(program, target, session.sourceAnchors()));
		println("PASS: release tag reflection " + target + " inline=" + inlining);
	}

	static function encode(program:IrProgram, target:String,
			sources:compiler.core.SourceAnchor.SourceAnchors):std.bytes.Bytes
		return target == "hl" ? new compiler.backend.hl.HlBackend().compile(program, {
			target: HashLink,
			sources: sources,
			developmentMetadata: false,
			debugNames: true
		})
			.bytes : new compiler.backend.wasm.WasmBackend().compile(program,
			{
				target: target == "wasm32" ? Wasm32 : WasmGc,
				developmentMetadata: false,
				debugNames: true
			})
			.bytes;

	static function run(target:String, bytes:std.bytes.Bytes):Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null)
			temp = "out";
		var path = temp + "/tag-release-size-" + SystemRandom.next(0x7fffffff) + (target == "hl" ? ".hl" : ".wasm");
		HostFiles.writeBytes(path, bytes);
		try {
			var script =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'if(e.main()!==42)throw Error("release enum tag semantics");';
			var child = new TestProcess(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				script,
				path
			]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + ": " + status + " " + output + error;
		} catch (error:Dynamic) {
			HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
	}
}
