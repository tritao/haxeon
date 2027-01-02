import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.runtime.CompilerIntrinsics;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import editor.debug.HlRuntimeAbi;
import editor.debug.HlRuntimeAbi.HlTargetAbi;
import platform.HostFiles;
import runtime.NumberText;
import runtime.ValueText;
import std.process.Environment;

private typedef Declaration = {
	final symbol:String;
	final argCount:Int;
	final types:String;
	final pure:Bool;
	final where:String;
}

/**
 * A runtime native is one symbol declared in one place: a compiler intrinsic when the compiler's lowering emits it, a std
 * extern when only std calls it. This holds the runtime's declarations to that:
 *
 * - No symbol is both an intrinsic and a std extern: std calls an intrinsic by its name.
 * - Std's own declarations of one symbol (one per module that calls it) agree on its argument types and on `@:pure`.
 * - Every symbol std declares for HashLink is a native of the runtime's C sources (`DEFINE_PRIM`), which the VM loads, or one
 *   the compiler makes per program.
 * - Every symbol std declares for Wasm GC is one its backend lowers, or one replaced or made before any backend sees it.
 */
class RuntimeNativeContractMain {
	static inline final LIBRARY = "haxeon_runtime";

	static var failures = 0;

	static function main():Void {
		var intrinsics:Map<String, String> = [];
		for (native in CompilerIntrinsics.configuration())
			if (native.library == LIBRARY)
				intrinsics.set(native.symbol, native.name);
		var hashLink = stdDeclarations(["haxeon", "target=hl", "hl"]),
			wasm = stdDeclarations(["haxeon", "target=wasm-gc", "wasm", "wasmgc"]);

		for (declaration in hashLink.concat(wasm))
			if (intrinsics.exists(declaration.symbol))
				fail('${declaration.symbol} is both the intrinsic ${intrinsics.get(declaration.symbol)} and declared in '
					+ '${declaration.where}: call the intrinsic instead');

		agree(hashLink, "HashLink");
		agree(wasm, "Wasm");

		var prims:Map<String, Bool> = [];
		for (name in cli.RuntimeLibrary.definedIn([for (file in runtimeSources()) HostFiles.readText(file)]))
			prims.set(name, true);
		// Made by the compiler per program, from the program's classes and enums (IrTypeDescriptors.ofValues).
		var generated:Map<String, Bool> =
			[for (symbol in compiler.ir.passes.objects.IrTypeDescriptors.generatedSymbols()) symbol => true];
		for (declaration in hashLink)
			if (!generated.exists(declaration.symbol) && !prims.exists(declaration.symbol))
				fail('${declaration.where} declares ${declaration.symbol}, which no C source of the runtime defines with DEFINE_PRIM');

		// Replaced before the backends: reflection helpers by IrObjectReflection, the data address by the typer
		// (BuiltinFunctionCalls.typeRuntimeDataCall).
		var replaced:Map<String, Bool> =
			[for (symbol in compiler.ir.passes.objects.IrObjectReflection.helperSymbols()) symbol => true];
		replaced.set("__runtime_data_address", true);
		for (symbol in generated.keys())
			replaced.set(symbol, true);
		for (declaration in wasm)
			if (!replaced.exists(declaration.symbol)
				&& compiler.ir.pipeline.ProgramFacts.IrNativeLowering.bySymbol(declaration.symbol,
				declaration.argCount) == None
				&& !compiler.backend.wasm.gc.WasmGcModuleBuilder.isSupportedGcRuntimeNative(declaration.symbol))
				fail('${declaration.where} declares ${declaration.symbol}, which Wasm GC does not lower');

		var debugAbiCount = checkDebugRuntimeAbiContract();

		if (failures > 0) {
			println('FAIL: $failures runtime native declarations break the contract');
			Environment.exit(1);
		}
		println('PASS: ${hashLink.length} HashLink and ${wasm.length} Wasm std natives are declared once each, agree, '
			+ 'HashLink and Wasm GC implement them, and $debugAbiCount debugger ABI constants match C _Static_asserts');
	}

	/**
	 * Verifies that every `HX_DEBUG_ABI*` constant checked at C compile time in `native/runtime/debug_abi_contract.h`
	 * agrees 1-to-1 with `editor.debug.HlRuntimeAbi` (for both 64-bit and 32-bit layouts).
	 */
	static function checkDebugRuntimeAbiContract():Int {
		final contractPath = "native/runtime/debug_abi_contract.h";
		if (!HostFiles.exists(contractPath)) {
			fail('$contractPath is missing');
			return 0;
		}
		var expected:Map<String, Int> = [];
		for (name => value in HlRuntimeAbi.for64().contractConstants())
			expected.set(name, value);
		for (name => value in HlRuntimeAbi.for32().contractConstants())
			expected.set(name, value);
		for (name => value in HlRuntimeAbi.sharedContractConstants())
			expected.set(name, value);

		var found:Map<String, Int> = [];
		for (rawLine in HostFiles.readText(contractPath).split("\n")) {
			var line = rawLine.trim();
			if (!line.startsWith("#define HX_DEBUG_ABI") || line == "#define HX_DEBUG_ABI_CONTRACT_H")
				continue;
			var rest = line.removePrefix("#define ").trim(),
				parts = rest.splitOnce(" ");
			if (parts == null) {
				fail('$contractPath: malformed macro "$line"');
				continue;
			}
			var name = parts.before.trim(),
				valueText = parts.after.trim(),
				parsed = NumberText.parseIntPrefix(valueText);
			if (parsed == null) {
				fail('$contractPath: non-integer value "$valueText" for $name');
				continue;
			}
			found.set(name, parsed);
		}

		for (name => haxeValue in expected) {
			var cValue = found.get(name);
			if (cValue == null)
				fail('$contractPath is missing #define $name (expected $haxeValue from HlRuntimeAbi)');
			else if (cValue != haxeValue)
				fail('$contractPath defines $name=$cValue, but HlRuntimeAbi computes $haxeValue');
		}
		var checked = 0;
		for (name => cValue in found) {
			checked++;
			if (!expected.exists(name))
				fail('$contractPath defines $name=$cValue, which HlRuntimeAbi does not verify');
		}
		final abi64 = HlRuntimeAbi.for64(), abi32 = HlRuntimeAbi.for32();
		if (abi64.trapCtxPcOffset(Win64X64) != HlRuntimeAbi.WIN64_JMP_BUF_PC
			|| abi32.trapCtxPcOffset(Win32X86) != HlRuntimeAbi.WIN32_JMP_BUF_PC
			|| abi64.trapCtxPcOffset(MacX64) != HlRuntimeAbi.MAC_X64_JMP_BUF_PC
			|| abi64.trapCtxPcOffset(LinuxX64) != -1
			|| abi64.trapCtxPcOffset(LinuxArm64) != -1
			|| abi64.trapCtxPcOffset(MacArm64) != -1)
			fail("HlRuntimeAbi.trapCtxPcOffset violated target-platform jmp_buf PC contract");
		if (abi64.threadInfoExcStackOffset(2.0, Win64X64) != 192 + 256
			|| abi64.threadInfoExcStackOffset(2.0, LinuxX64) != 192 + 200
			|| abi64.threadInfoExcStackOffset(2.0, LinuxArm64) != 192 + 312
			|| abi64.threadInfoExcStackOffset(2.0, MacX64) != 192 + 152
			|| abi64.threadInfoExcStackOffset(2.0, MacArm64) != 192 + 192
			|| abi32.threadInfoExcStackOffset(2.0, Win32X86) != 168 + 64
			|| abi64.threadInfoBreakRipOffset(2.0, LinuxX64) != 192 + 200 + HlRuntimeAbi.EXC_MAX_STACK * 8)
			fail("HlRuntimeAbi.threadInfoExcStackOffset/breakRipOffset violated target-platform jmp_buf contract");
		return checked;
	}

	/** Std's declarations of each symbol take the same argument types and agree on `@:pure`. */
	static function agree(declarations:Array<Declaration>, target:String):Void {
		var first:Map<String, Declaration> = [];
		for (declaration in declarations) {
			var seen = first.get(declaration.symbol);
			if (seen == null)
				first.set(declaration.symbol, declaration);
			else if (seen.types != declaration.types)
				fail('$target: ${declaration.symbol} takes (${seen.types}) in ${seen.where}, (${declaration.types}) in '
					+ declaration.where);
			else if (seen.pure != declaration.pure)
				fail('$target: ${declaration.symbol} is ${seen.pure ? "" : "not "}@:pure in ${seen.where}, '
					+ '${declaration.pure ? "" : "not "}in ${declaration.where}');
		}
	}

	/** Std's `haxeon_runtime` externs, as `defines` read the standard library. */
	static function stdDeclarations(defineList:Array<String>):Array<Declaration> {
		var defines:Map<String, String> = [];
		for (define in defineList) {
			var assigned = define.splitOnce("=");
			if (assigned == null)
				defines.set(define, "1");
			else
				defines.set(assigned.before, assigned.after);
		}
		var result:Array<Declaration> = [];
		for (path in sources("stdlib")) {
			var file = new SourceFile(path, HostFiles.readText(path));
			if (ConditionalCompilation.stops(file, defines))
				continue;
			var conditional = ConditionalCompilation.process(file, defines),
				program = new Parser(new Lexer(file, conditional.text).tokenizeTable(),
					new compiler.core.EmbeddedText()).parseProgram();
			var functions = program.functions.copy();
			for (declaration in program.classes)
				for (method in declaration.methods)
					functions.push(method);
			for (fn in functions) {
				var symbol = runtimeSymbol(fn);
				if (symbol != null)
					result.push({
						symbol: symbol,
						argCount: fn.arguments.length,
						types: [for (argument in fn.arguments) ValueText.of(argument.type)].join(", "),
						pure: hasMetadata(fn, "pure"),
						where: '$path ${fn.name}'
					});
			}
		}
		return result;
	}

	/** The `haxeon_runtime` symbol `fn` binds with `@:hlNative`, or null. */
	static function runtimeSymbol(fn:AstFunction):Null<String> {
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == "hlNative" && entry.arguments.length == 2)
					switch [entry.arguments[0], entry.arguments[1]] {
						case [StringLiteral(library, _), StringLiteral(symbol, _)] if (library == LIBRARY):
							return symbol;
						default:
					}
		return null;
	}

	static function hasMetadata(fn:AstFunction, name:String):Bool {
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	/** The C sources of the `haxeon_runtime` library: the runtime and, when it is built with libffi, its dynamic C calls. */
	static function runtimeSources():Array<String>
		return [
			for (directory in ["native/runtime", "native/ffi"])
				for (name in HostFiles.readDirectory(directory))
				if (name.endsWith(".c"))
				Paths.join([directory, name])
		];

	static function sources(directory:String):Array<String> {
		var result:Array<String> = [];
		for (name in HostFiles.readDirectory(directory)) {
			var path = Paths.join([directory, name]);
			if (HostFiles.isDirectory(path))
				result = result.concat(sources(path));
			else if (name.endsWith(".hx"))
				result.push(path);
		}
		std.Comparison.sort(result);
		return result;
	}

	static function fail(message:String):Void {
		failures++;
		if (failures <= 40)
			println("  " + message);
	}
}
