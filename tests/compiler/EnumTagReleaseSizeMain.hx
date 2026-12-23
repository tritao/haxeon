import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.ir.Ir;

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
				Sys.println("SIZE " + target + " inline=" + inlining + " Int=" + integer.length + " enum="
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
		{code: 'Reflect.field(new Owner(),"mode")', text: "On"},
		{code: '(pick:Dynamic)()', text: "On"},
		{code: '(new Owner():Dynamic).go()', text: "On"}
	];

	static function checkText(target:String, inlining:Bool, reader:{code:String, text:String}):Void {
		var session = newSession(target, inlining);
		session.update("Main.hx",
			'enum Mode { Off; On; Hot; }\nenum Holding { None; Held(name:String,mode:Null<Mode>); }'
			+ '\nvar picked=1;\nfunction pick():Mode return picked>1 ? Off : On;'
			+ '\nclass Owner { public var mode:Mode=pick(); public function new() {} public function go():Mode return mode; }'
			+ '\nfunction main():Int { var found=Std.string(${reader.code}); picked=2; return pick()==Off && found=="${reader.text}" ? 42 : 1; }');
		run(target, encode(session.compile("Main").ir, target, session.sourceAnchors()));
		Sys.println('PASS: release tag text $target inline=$inlining: ${reader.code}');
	}

	static function newSession(target:String, inlining:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.configure("tag-release-size", "tag-release-size",
			compiler.backend.BackendTargets.defines(target));
		session.options = new CompileOptions({inlining: inlining, compatHaxe: true});
		session.livePatching = false;
		session.developmentMetadata = false;
		return session;
	}

	static function compile(target:String, inlining:Bool, nominal:Bool):haxe.io.Bytes {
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
		if (nominal && Lambda.exists(compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program),
			entry -> entry.name == "Mode"))
			throw "Unobserved tag retained a boxed descriptor";
		return encode(program, target, session.sourceAnchors());
	}

	static function checkReflection(target:String, inlining:Bool):Void {
		var session = newSession(target, inlining);
		session.update("Main.hx",
			'enum Mode implements Equatable { Off; On; Hot; }'
			+ '\nclass Inner { public var mode:Mode; public function new() mode=On; }'
			+ '\nclass Outer { public var inner:Inner; public function new() inner=new Inner(); }'
			+ '\nfunction main():Int { var owner=new Outer(), d:Dynamic=owner, inner=Reflect.field(d,"inner");'
			+ '\nif(Reflect.fields(d).length!=1 || Reflect.fields(inner).length!=1 || Reflect.field(inner,"mode")!=On) return 1;'
			+ '\nReflect.setField(inner,"mode",Hot); if(owner.inner.mode!=Hot) return 2;'
			+ '\nvar record={nested:{mode:On}}, exposed:Dynamic=record, child=Reflect.field(exposed,"nested");'
			+ '\nif(Reflect.fields(exposed).length!=1 || Reflect.fields(child).length!=1 || Reflect.field(child,"mode")!=On) return 5;'
			+ '\nReflect.setField(child,"mode",Hot); if(record.nested.mode!=Hot) return 6;'
			+ '\nvar values:Array<Mode>=[Off,On], erased:Dynamic=values, view:Array<Dynamic>=cast erased;'
			+ '\nvar recovered:Mode=cast view[1]; if(Type.enumIndex(recovered)!=1) return 3; view[0]=Hot; return values[0]==Hot ? 42 : 4; }');
		var program = session.compile("Main").ir;
		if (!Lambda.exists(compiler.ir.passes.enums.IrEnumRuntimeTypes.declarations(program),
			entry -> entry.name == "Mode"))
			throw "Transitive reflection lost its boxed enum descriptor";
		run(target, encode(program, target, session.sourceAnchors()));
		Sys.println("PASS: release tag reflection " + target + " inline=" + inlining);
	}

	static function encode(program:IrProgram, target:String,
			sources:compiler.core.SourceAnchor.SourceAnchors):haxe.io.Bytes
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

	static function run(target:String, bytes:haxe.io.Bytes):Void {
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null)
			temp = "out";
		var path = temp + "/tag-release-size-" + Std.random(0x7fffffff) + (target == "hl" ? ".hl" : ".wasm");
		sys.io.File.saveBytes(path, bytes);
		try {
			var script =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'if(e.main()!==42)throw Error("release enum tag semantics");';
			var child = new sys.io.Process(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				script,
				path
			]);
			var output = child.stdout.readAll().toString(),
				error = child.stderr.readAll().toString(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + ": " + status + " " + output + error;
		} catch (error:Dynamic) {
			sys.FileSystem.deleteFile(path);
			throw error;
		}
		sys.FileSystem.deleteFile(path);
	}
}
