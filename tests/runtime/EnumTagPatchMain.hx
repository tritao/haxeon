import compiler.core.Symbol.SymbolTable;
using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.backend.hl.persistence.HlSymbolStateCodec;
import compiler.backend.hl.persistence.HlTypeDefStateCodec;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrType;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.code.LoadedModule;
import std.code.Patch;
import std.memory.Collector;
import std.process.Environment;

/** Scalar enum metadata survives symbol persistence and live body patches. */
@:access(compiler.backend.hl.HlWriter)
class EnumTagPatchMain {
	static function source(version:Int):String
		return 'enum Mode { Off; On; }\n'
			+ 'enum Carrier { Wrap(mode:Mode); More(next:Carrier); }\n'
			+ 'class Holder { public var mode:Mode; public function new() mode=On; }\n'
			+ 'function make():Holder return new Holder();\n'
			+ 'function probe(value:Holder):Int {\n'
			+ ' var restored:Mode=cast Reflect.field(value,"mode"); if(restored!=On) return 1;\n'
			+ ' if(Std.string(Wrap(value.mode))!="Wrap(On)") return 2;\n'
			+ ' Reflect.setField(value,"mode",Off); if(value.mode!=Off) return 3;\n'
			+ ' Reflect.setField(value,"mode",On); return $version;\n}\n'
			+ 'function main():Int return probe(make());\n';

	static function main():Void {
		var compiler = new Compiler("stdlib");
		// The program checks scalar enum boxing through Reflect.field/setField and Std.string.
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.livePatching = true;
		compiler.update("Main.hx", source(41));
		var first = compiler.compile("Main");
		var symbols = new HlSymbolTable();
		var mode:IrEnum = {name: "Mode", cases: [{name: "Off", params: []}, {name: "On", params: []}]};
		symbols.reserveEnum(mode);
		symbols.internEnum(mode);
		// Completed boxed descriptors suffice even when no scalar descriptor has been interned yet.
		for (view in [
			symbols.copy(),
			symbols.fork(),
			HlSymbolStateCodec.restore(HlSymbolStateCodec.encode(symbols.exportState()))
		])
			view.internType(IrType.EnumTag(SymbolTable.intern("Mode")));
		var tagType = symbols.internType(IrType.EnumTag(SymbolTable.intern("Mode")));
		if (tagType == symbols.internType(IrType.I32))
			throw "HashLink erased the nominal tag type";
		var persisted = HlSymbolStateCodec.encode(symbols.exportState());
		var restored = HlSymbolStateCodec.restore(persisted);
		if (HlSymbolStateCodec.encode(restored.exportState()).compare(persisted) != 0)
			throw "Nominal enum type metadata lost during persistence";
		var boxedType = symbols.internType(IrType.Enum(SymbolTable.intern("Mode")));
		for (malformed in [
			HlTypeDef.EnumTag(symbols.internType(IrType.I32), [0, 1]),
			HlTypeDef.EnumTag(boxedType, []),
			HlTypeDef.EnumTag(boxedType, [0, symbols.globalCount])
		]) {
			var definitions = symbols.types.copy();
			definitions[tagType] = malformed;
			var rejected = false;
			try
				HlTypeDefStateCodec.decode(HlTypeDefStateCodec.encode(definitions), symbols.stringCount,
					symbols.globalCount)
			catch (_:Dynamic)
				rejected = true;
			if (!rejected)
				throw "Malformed scalar enum descriptor was accepted";
		}
		// Bypass the writer's verifier to exercise the VM reader on a forged cache-global index.
		var tagIndex = -1;
		for (i in 0...first.artifact.hashLink().module.types.length)
			switch first.artifact.hashLink().module.types[i] {
				case EnumTag(_, _): tagIndex = i;
				default:
			}
		if (tagIndex < 0) throw "Missing native scalar enum descriptor";
		var saved = first.artifact.hashLink().module.types[tagIndex];
		switch saved {
			case EnumTag(boxed, globals):
				var badGlobals = globals.copy();
				badGlobals[0] = first.artifact.hashLink().module.globals.length;
				first.artifact.hashLink().module.types[tagIndex] = EnumTag(boxed, badGlobals);
			default: throw "Missing enum tag metadata";
		}
		var uncheckedWriter = new HlWriter();
		uncheckedWriter.writeCode(first.artifact.hashLink().module);
		first.artifact.hashLink().module.types[tagIndex] = saved;
		var directory = Environment.variable("TMPDIR");
		if (directory == null) directory = "out";
		var invalidPath = directory + "/invalid-enum-cache-" + SystemRandom.next(0x7fffffff) + ".hl";
		HostFiles.writeBytes(invalidPath, uncheckedWriter.bytes());
		var child = ProcessStatus.start(TestHashLink.vm(), [invalidPath]);
		var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString(),
			error = ProcessStatus.readAll(ProcessStatus.errors(child)).toString(),
			status = ProcessStatus.wait(child);
		child.close();
		HostFiles.deleteFile(invalidPath);
		if (status == 0 || !(output + error).contains("Invalid scalar enum cache global"))
			throw "VM did not reject a forged scalar enum cache global: " + output + error;
		var live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().toBytes(),
			first.artifact.hashLink().runtimeIdentity).unwrap();
		var retained = live.retainObject(live.requireFunctionId("Main.make"));
		if (live.callIntObject(live.requireFunctionId("Main.probe"), retained) != 41)
			throw "Initial enum tag metadata failed";
		compiler.update("Main.hx", source(42));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "A body patch changed scalar enum layout";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		Collector.collectFully();
		if (live.callIntObject(live.requireFunctionId("Main.probe"), retained) != 42)
			throw "A retained object lost scalar enum metadata after patching";
		var fresh = LoadedModule.load(changed.artifact.hashLink().hashLinkBytes().toBytes(),
			changed.artifact.hashLink().runtimeIdentity).unwrap();
		if (fresh.callInt(fresh.requireFunctionId("Main.main")) != 42)
			throw "Reloaded enum tag metadata failed";
		retained.release();
		live.dispose();
		fresh.dispose();
		println("PASS: scalar enum metadata, cached boxes and retained fields survive persistence, patching and reload");
	}
}
