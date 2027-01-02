import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrObjectTable;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.values.IrValueLaneLayout;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.TargetCapabilities;
import compiler.ir.pipeline.TargetProfile;

/**
 * `@:only` (ADR 0021): a declaration exists on the targets it names. On any other target it is left out before anything reads
 * it, so its body may use what only its targets have, and a use of it says where it is available. A session that changes
 * target parses the module again.
 */
class TargetOnlyMain {
	static final DEVICE = "class Device {\n"
		+ "\t// std.process.Environment is an #error on Wasm: the body is read only where the method is there.\n"
		+ "\t@:only(hl) public static function collections():Int return std.process.Environment.arguments().length >= 0 ? 1 : 0;\n"
		+ "\t@:only(hl, wasm32) public static function linear():Int return 2;\n"
		+ "\tpublic static function shared():Int return 40;\n"
		+ "\t@:only(hl) public var handle = 3;\n"
		+ "\tpublic function new() {}\n"
		+ "}\n"
		+ "@:only(hl) class Native {}\n"
		+ "@:only(hl) class Cell<T> {}\n"
		+ "@:only(hl) function ticks():Int return 1;\n";

	static function main():Void {
		var session = new Compiler("stdlib");
		function compile(target:String, body:String):Null<String> {
			session.configure("target-only-" + target, "target-only", BackendTargets.defines(target));
			session.update("Main.hx", DEVICE + "function main():Int {\n" + body + "\n}\n");
			return try {
				session.compile("Main");
				null;
			} catch (error:CompileError) error.diagnostic.message;
		}
		function expect(target:String, body:String, error:Null<String>):Void {
			var actual = compile(target, body);
			if (actual != error)
				throw 'On $target, `$body` gave ${actual == null ? "no error" : '"$actual"'}, not ${error == null ? "none" : '"$error"'}';
		}
		var shared = "return Device.shared() + 2;";
		for (target in ["hl", "wasm32", "wasm-gc"])
			expect(target, shared, null);
		expect("hl", "return Device.collections() + Device.linear() + Device.shared() - 1;", null);
		expect("wasm32", "return Device.collections();", "Device.collections is only available on hl");
		expect("wasm32", "return Device.linear() + Device.shared();", null);
		expect("wasm-gc", "return Device.linear();", "Device.linear is only available on hl and wasm32");
		expect("wasm-gc", "return new Device().handle;", "Device.handle is only available on hl");
		expect("wasm32", "var native:Null<Native> = null; return 42;", "Native is only available on hl");
		// A module-level function called bare is named by its module.
		expect("hl", "return ticks() + 41;", null);
		expect("wasm32", "return ticks() + 41;", "Main.ticks is only available on hl");
		// A type with parameters is named with its arguments, and the error is the same.
		expect("wasm32", "var cell:Null<Cell<Int>> = null; return 42;", "Cell is only available on hl");
		expect("hl", "var cell:Null<Cell<Int>> = null; return 42;", null);
		session.configure("target-only-wasm32", "target-only", BackendTargets.defines("wasm32"));
		session.update("Main.hx", DEVICE + "class Sub extends Cell<Int> {}\nfunction main():Int return 42;\n");
		var extended = try {
			session.compile("Main");
			null;
		} catch (error:CompileError) error.diagnostic.message;
		if (extended != "Cell is only available on hl")
			throw 'On wasm32, extending Cell<Int> gave ${extended == null ? "no error" : '"$extended"'}';
		// A member the main class keeps to hl is no module-level name: module code calling `twice` reaches the imported one.
		session.update("Helpers.hx", "function twice(value:Int):Int return value * 2;\n");
		session.update("Main.hx",
			"import Helpers.twice;\nclass Main {\n\t@:only(hl) public static function twice(value:Int):Int return value;\n}\n"
			+ "function main():Int return twice(21);\n");
		var imported = try {
			session.compile("Main");
			null;
		} catch (error:CompileError) error.diagnostic.message;
		if (imported != null)
			throw 'On wasm32, a module function calling an imported twice beside an hl-only Main.twice gave "$imported"';
		// Back on hl, the same session has the declarations again.
		expect("hl", "return new Device().handle + Device.collections() + 38;", null);
		println("PASS: @:only leaves declarations out of other targets and names where they are");

		for (written => error in [
			"@:only(wasm33)"
				=> 'Unknown target "wasm33" in @:only; the targets are hl, hlc, wasm, wasm32, wasm64, wasmgc',
			"@:only" => "@:only names the targets a declaration is on: hl, hlc, wasm, wasm32, wasm64, wasmgc",
			"@:only(hl, hl)" => '@:only names "hl" twice',
			"@:only(\"hl\")" => "@:only takes target names (hl, hlc, wasm, wasm32, wasm64, wasmgc), not an expression"
		]) {
			var source =
				'class Odd {\n\t$written public static function value():Int return 42;\n}\nfunction main():Int return 42;\n';
			for (target in ["hl", "wasm32"]) {
				session.configure("target-only-" + target, "target-only", BackendTargets.defines(target));
				session.update("Main.hx", source);
				var actual = try {
					session.compile("Main");
					null;
				} catch (error:CompileError) error.diagnostic.message;
				if (actual != error)
					throw 'On $target, $written gave ${actual == null ? "no error" : '"$actual"'}, not "$error"';
			}
		}
		println("PASS: a malformed @:only is an error on every target");
		checkTargetCapabilities();
		println("PASS: TargetCapabilities unifies backend, lane, and IR pipeline capabilities");
	}

	static function checkTargetCapabilities():Void {
		function expect(condition:Bool, message:String):Void
			if (!condition)
				throw 'TargetCapabilities: $message';

		var hlDebug = TargetCapabilities.forBackend(BackendTarget.HashLink, true),
			hlRelease = TargetCapabilities.forBackend(BackendTarget.HashLink, false),
			hlc = TargetCapabilities.forBackend(BackendTarget.HashLinkC),
			wasm32 = TargetCapabilities.forBackend(BackendTarget.Wasm32),
			wasm64 = TargetCapabilities.forBackend(BackendTarget.Wasm64),
			wasmGc = TargetCapabilities.forBackend(BackendTarget.WasmGc);

		expect(hlDebug == TargetCapabilities.hashLink && hlDebug == TargetCapabilities.canonical,
			"HashLink debug maps to canonical singleton");
		expect(hlRelease == TargetCapabilities.hashLinkRelease, "HashLink release maps to release singleton");
		expect(hlc == TargetCapabilities.hashLinkC, "HashLinkC maps to hashLinkC singleton");
		expect(wasm32 == TargetCapabilities.wasm32, "Wasm32 maps to wasm32 singleton");
		expect(wasm64 == TargetCapabilities.wasm64, "Wasm64 maps to wasm64 singleton");
		expect(wasmGc == TargetCapabilities.wasmGc, "WasmGc maps to wasmGc singleton");

		// HashLink (debug & release) and HashLinkC: 64-bit, HashLink lanes, full scalar/live/failure-hook support.
		for (caps in [hlDebug, hlRelease, hlc]) {
			expect(caps.pointerBits == 64 && caps.portableAbi == TargetCapabilities.PORTABLE_ABI_64,
				"HashLink targets are 64-bit portable-abi64");
			expect(caps.laneTarget == IrValueLaneTarget.HashLink && caps.lanes() == IrValueLaneTarget.HashLink,
				"HashLink targets use HashLink value lanes");
			expect(!caps.isWasm && caps.isHashLink && caps.hasValueLanes, "HashLink flags");
			expect(caps.usesScalarArguments && caps.usesScalarClosures && !caps.scalarArgumentsOnly,
				"HashLink scalar argument and closure capabilities");
			expect(!caps.usesNullableValuePairs && caps.retainsLiveObjects && caps.installsRuntimeFailureHook,
				"HashLink live, nullable, and runtime hook capabilities");
			expect(caps.supportsFrameBytes && caps.reflectsDynamicEnumArrays && caps.verifiesInFrontendPipeline,
				"HashLink frame-bytes, dynamic enum array, and frontend verification capabilities");
			expect(caps.typeRefBits == 64 && caps.nativeCallbackScalarBits == null,
				"HashLink TypeRef and NativeCallback lane widths");
		}
		expect(hlDebug.profile == TargetProfile.hashLink
			&& hlRelease.profile == TargetProfile.hashLinkRelease
			&& hlc.profile == TargetProfile.c, "HashLink profiles");

		// Wasm32 and WasmGc: 32-bit, Wasm profile, arguments-only scalar ABI, value-pair nullables.
		for (entry in [
			{caps: wasm32, lane: IrValueLaneTarget.Wasm32},
			{caps: wasmGc, lane: IrValueLaneTarget.WasmGc}
		]) {
			var caps = entry.caps;
			expect(caps.profile == TargetProfile.wasm, "Wasm32/WasmGc profile");
			expect(caps.pointerBits == 32 && caps.portableAbi == TargetCapabilities.PORTABLE_ABI_32,
				"Wasm32/WasmGc are 32-bit portable-abi32");
			expect(caps.laneTarget == entry.lane && caps.lanes() == entry.lane, "Wasm32/WasmGc lane targets");
			expect(caps.isWasm && !caps.isHashLink && caps.hasValueLanes, "Wasm32/WasmGc flags");
			expect(caps.usesScalarArguments && !caps.usesScalarClosures && caps.scalarArgumentsOnly,
				"Wasm32/WasmGc scalar capabilities");
			expect(caps.usesNullableValuePairs && !caps.retainsLiveObjects && !caps.installsRuntimeFailureHook,
				"Wasm32/WasmGc nullable, live, and runtime hook capabilities");
			expect(!caps.supportsFrameBytes && !caps.reflectsDynamicEnumArrays && !caps.verifiesInFrontendPipeline,
				"Wasm32/WasmGc frame-bytes, enum array, and frontend verification capabilities");
			expect(caps.typeRefBits == 32 && caps.nativeCallbackScalarBits == 32,
				"Wasm32/WasmGc TypeRef and NativeCallback lane widths");
		}

		// Wasm64: 64-bit Wasm with HashLink lanes and scalar arguments disabled.
		expect(wasm64.profile == TargetProfile.wasm && wasm64.pointerBits == 64
			&& wasm64.portableAbi == TargetCapabilities.PORTABLE_ABI_64
			&& wasm64.laneTarget == IrValueLaneTarget.HashLink
			&& wasm64.isWasm && !wasm64.usesScalarArguments && wasm64.reflectsDynamicEnumArrays,
			"Wasm64 capabilities");

		// TargetCapabilities.of reuses singletons and supports null laneTarget (portable / whole-program generation).
		expect(TargetCapabilities.of(TargetProfile.hashLink, IrValueLaneTarget.HashLink) == hlDebug,
			"of reuses hashLink singleton");
		expect(TargetCapabilities.of(TargetProfile.wasm, IrValueLaneTarget.Wasm32) == wasm32,
			"of reuses wasm32 singleton");
		expect(TargetCapabilities.of(TargetProfile.wasm, IrValueLaneTarget.WasmGc) == wasmGc,
			"of reuses wasmGc singleton");
		var portableNoLanes = TargetCapabilities.of(TargetProfile.portable, null),
			wasmNoLanes = TargetCapabilities.of(TargetProfile.wasm, null);
		expect(!portableNoLanes.hasValueLanes && portableNoLanes.pointerBits == 64
			&& portableNoLanes.usesScalarArguments && !portableNoLanes.reflectsDynamicEnumArrays,
			"portable without lanes");
		expect(!wasmNoLanes.hasValueLanes && wasmNoLanes.pointerBits == 32 && !wasmNoLanes.usesScalarArguments,
			"wasm without lanes");
		var threw = false;
		try
			portableNoLanes.lanes()
		catch (_:InternalError)
			threw = true;
		expect(threw, "lanes() throws when laneTarget is null");

		// IrPipelineContext keeps capabilities in sync across both constructors.
		for (caps in [hlDebug, hlc, wasm32, wasmGc]) {
			var direct = IrPipelineContext.forCapabilities(caps),
				paired = new IrPipelineContext(caps.profile, caps.laneTarget);
			expect(direct.capabilities == caps && paired.capabilities == caps, "IrPipelineContext capabilities");
			expect(direct.pointerBits() == caps.pointerBits && direct.lanes() == caps.lanes()
				&& direct.isWasm() == caps.isWasm, "IrPipelineContext delegates to capabilities");
			direct.livePatching = true;
			expect(direct.retainsLiveObjects() == caps.retainsLiveObjects,
				"IrPipelineContext.retainsLiveObjects matches capabilities");
		}

		// Compiler.targetCapabilities agrees with targetProfile, isWasmTarget, and nativeLayoutTarget.
		var compiler = new Compiler("stdlib");
		for (entry in [
			{name: "hl", dev: true, expected: hlDebug},
			{name: "hl", dev: false, expected: hlRelease},
			{name: "hlc", dev: false, expected: hlc},
			{name: "wasm32", dev: false, expected: wasm32},
			{name: "wasm-gc", dev: false, expected: wasmGc}
		]) {
			compiler.developmentMetadata = entry.dev;
			compiler.configure("caps-" + entry.name + "-" + entry.dev, "caps", BackendTargets.defines(entry.name));
			var caps = compiler.targetCapabilities();
			expect(caps == entry.expected, 'Compiler.targetCapabilities for ${entry.name} (dev=${entry.dev})');
			expect(compiler.targetProfile() == caps.profile && compiler.isWasmTarget() == caps.isWasm
				&& compiler.nativeLayoutTarget() == caps.portableAbi,
				'Compiler delegates to targetCapabilities for ${entry.name}');
		}

		// Inline enum lane configurations and value lane layouts derive from TargetCapabilities.
		var configs = IrInlineEnumLayout.configurations();
		expect(configs.join(",") == "64 HashLink false,32 Wasm32 false,32 WasmGc false,64 HashLink true",
			'unexpected inline enum configurations: ${configs.join(",")}');
		var emptyObjects = IrObjectTable.of([]);
		for (caps in TargetCapabilities.laneProfiles()) {
			var viaCaps = IrValueLaneLayout.forCapabilities(emptyObjects, caps),
				viaArgs = new IrValueLaneLayout(emptyObjects, caps.pointerBits, caps.lanes());
			for (type in [
				IrType.RawPtr,
				IrType.TypeRef,
				IrType.Abstract(SymbolTable.intern("runtime.NativeCallback"))
			])
				expect(IrValueLaneLayout.sameShape(viaCaps.shape(type), viaArgs.shape(type)),
					'IrValueLaneLayout.forCapabilities matches explicit constructor for $type');
		}
	}
}
