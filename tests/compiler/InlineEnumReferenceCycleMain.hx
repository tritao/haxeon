using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.Ir;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Reference cycles have finite inline size; their payloads remain traced through a carrier's only root. Compiled as a build
 * compiles them, so what is measured is what a program gets. The cycles go through an array and an object; the closure's
 * holds its enum in its environment, as a callback taking or giving the enum (a nominal callable payload) or a `Map` of it
 * (a Dynamic escape) keeps the enum boxed (IrInlineEnumEligibility).
 */
class InlineEnumReferenceCycleMain {
	static final source =
		'
enum Links {
	Leaf(code:Int);
	Children(values:Array<Links>);
	Action(callback:Int->Int);
	Held(holder:Holder);
}
enum Direct { Again(next:Null<Direct>); }
function makeArray(code:Int):Array<Links> return [Leaf(code)];
function makeAction(code:Int):Int->Int {
	var held:Links = Leaf(code);
	return ignored -> switch held { case Leaf(value): value; default: 0; };
}
class Holder {
	public final value:Links;
	public function new(value:Links) this.value = value;
}
function makeHolder(code:Int):Holder return new Holder(Leaf(code));
function readArray(values:Array<Links>):Int return switch values[0] { case Leaf(code): code; default: 0; };
function readAction(callback:Int->Int):Int return callback(0);
function readHolder(holder:Holder):Int return switch holder.value { case Leaf(code): code; default: 0; };
// Each carrier is a static, the only root of its payload; `probe` copies each case and reads its payload back.
@:nullSafety(Off) class Census {
	static var children:Links;
	static var action:Links;
	static var held:Links;
	static var direct:Direct;
	@:expose public static function prepareRoots():Void {
		children = Children(makeArray(42));
		action = Action(makeAction(42));
		held = Held(makeHolder(42));
		direct = Again(Again(null));
	}
	@:expose public static function churnRoots():Void {
		makeArray(-1);
		makeAction(-1);
		makeHolder(-1);
	}
	static function copy(value:Links):Links
		return switch value {
			case Leaf(code): Leaf(code);
			case Children(values): Children(values);
			case Action(callback): Action(callback);
			case Held(holder): Held(holder);
		};
	@:expose public static function probe():Int {
		if ((switch copy(children) { case Children(values): readArray(values); default: 0; }) != 42) return 1;
		if ((switch copy(action) { case Action(callback): readAction(callback); default: 0; }) != 42) return 1;
		if ((switch copy(held) { case Held(holder): readHolder(holder); default: 0; }) != 42) return 1;
		if (!direct.match(Again(Again(null)))) return 1;
		return 42;
	}
}
function main():Int {
	Census.prepareRoots();
	#if !wasm
	std.memory.Collector.collectFully();
	for (_ in 0...128) Census.churnRoots();
	std.memory.Collector.collectFully();
	if (Census.probe() != 42) return 3;
	for (count in [8, 1024]) {
		std.memory.Collector.startCensus(0);
		var before = std.memory.Collector.allocatedBytes();
		for (_ in 0...count) if (Census.probe() != 42) return 1;
		var allocated = std.memory.Collector.allocatedBytes() - before;
		std.memory.Collector.stopCensus();
		if (allocated != 0) return 2;
	}
	#end
	return 42;
}
';

	static function main():Void {
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) check(target, inlining);
		println("PASS: reference-cycle enum carriers are inline, allocation-free and GC-rooted on all targets");
	}

	static function check(target:String, inlining:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.configure("reference-cycle-" + target + inlining, "reference-cycle", BackendTargets.defines(target));
		compiler.options = new CompileOptions({inlining: inlining});
		// A plain build, as `haxeon build` makes: a live one keeps reflection, which boxes enums.
		compiler.livePatching = false;
		compiler.update("Main.hx", source);
		var compiled = compiler.compile("Main");
		var links:Null<IrEnum> = null, direct:Null<IrEnum> = null;
		for (declaration in compiled.ir.enums)
			if (declaration.name == "Links") links = declaration;
		else if (declaration.name == "Direct") direct = declaration;
		if (links == null || links.inlineStorage == null || links.isRecursive == true)
			throw 'Reference edges must break cycles: Links must be stored inline on $target inline=$inlining';
		if (direct == null || (direct.inlineStorage != null || direct.isRecursive != true))
			throw 'Direct nullable value containment must remain boxed on $target inline=$inlining';
		var lanes:IrValueLaneTarget = target == "hl" ? HashLink : target == "wasm32" ? Wasm32 : WasmGc;
		var shape = new IrInlineEnumLayout(compiled.ir.enums, compiled.ir.objects, target == "hl" ? 64 : 32,
			lanes).shape("Links");
		if (shape == null || shape.references != 1 || shape.scalarWords != 1)
			throw 'Links lost its one-reference, one-word inline layout on $target inline=$inlining';
		var temp = Environment.variable("TMPDIR"), directory = temp == null || temp == "" ? "/tmp" : temp;
		var path = directory + "/reference-cycle-" + SystemRandom.next(0x7fffffff) + "-" + target + "-" + inlining
			+ (target == "hl" ? ".hl" : ".wasm");
		HostFiles.writeBytes(path, target == "hl"
			? compiled.artifact.hashLink().hashLinkBytes().toBytes()
			: new WasmBackend().compile(compiled.ir, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true,
				wasmGcAllocationCount: target == "wasm-gc",
				wasmMemoryStats: target == "wasm32",
				wasmGcStress: target == "wasm32"
			}).bytes);
		var js =
			'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;'
			+ 'if(e.main()!==42)throw Error("result");const collections=e["haxeon.memory.collection_count"],beforeGC=collections?collections():0;'
			+ 'global.gc();for(let i=0;i<128;i++)e["Census.churnRoots"]();global.gc();'
			+ 'if(collections&&collections()<=beforeGC)throw Error("wasm32 guest did not collect");'
			+ 'if(e["Census.probe"]()!==42)throw Error("lost reference-cycle payload root");'
			+ 'const count=e.__allocation_count||e["haxeon.memory.allocation_count"];'
			+ 'for(const n of [8,1024]){const before=count();for(let i=0;i<n;i++)if(e["Census.probe"]()!==42)throw Error("payload");'
			+ 'if(count()!==before)throw Error("reference-cycle carrier allocated "+(count()-before)+" objects for "+n+" calls");}';
		var status = ProcessStatus.run(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
			"--expose-gc",
			"-e",
			js,
			path
		]);
		HostFiles.deleteFile(path);
		if (status != (target == "hl" ? 42 : 0))
			throw 'Reference-cycle carriers failed on $target inline=$inlining ($status)';
		println(target + " inline=" + inlining
			+ ": rooted array/function/object payloads; zero objects for 8/1024 copies");
	}
}
