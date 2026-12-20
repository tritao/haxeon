import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic.CompileError;

class CastContextMain {
	static final source = 'import std.bytes.Bytes; @:hlNative("haxeon_runtime") class Native { '
		+ 'public static function call_managed_bytes(module:runtime.NativeHandle<"hx_module">, index:Int):runtime.NativeHandle<"hx_bytes"> return null; } '
		+ 'class Host { static function invoke<T>(module:runtime.NativeHandle<"hx_module">, index:Int, shape:Int, operation:runtime.NativeHandle<"hx_module">->T):T return operation(module); '
		+ 'public static function convert(module:runtime.NativeHandle<"hx_module">, index:Int):Bytes return cast invoke(module, index, 7, function(handle) return Native.call_managed_bytes(handle, index)); '
		+ 'public static function roundTrip(bytes:Bytes):Bytes { var pointer:runtime.NativeHandle<"hx_bytes"> = cast bytes; return cast invoke(null, 0, 7, function(handle) return pointer); } } '
		+ 'function main():Int { var bytes = Host.roundTrip(Bytes.ofString("ok")); var rejected = false; try { var wrong:runtime.NativeHandle<"wrong_bytes"> = cast bytes; } catch (error:Dynamic) rejected = true; if (!rejected) return 99; return bytes.length; }';

	static function main():Void {
		var result = new Compiler("stdlib");
		result.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		result.update("Main.hx", source);
		if (GeneratedProgramRunner.exitCode(result.compile("Main")) != 2)
			throw "cast context fixture execution failed";
		var invalid = StringTools.replace(source, "return cast invoke", "return invoke");
		result.update("Main.hx", invalid);
		var rejected = false;
		try
			result.compile("Main")
		catch (error:CompileError) {
			if (error.diagnostic.code != "E1003")
				throw error;
			rejected = true;
		}
		if (!rejected)
			throw "opaque handle implicitly converted to managed bytes";
		var cold = new Compiler("stdlib");
		cold.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		cold.update("Main.hx", invalid);
		rejected = false;
		try
			cold.compile("Main")
		catch (error:CompileError) {
			if (error.diagnostic.code != "E1003")
				throw error;
			rejected = true;
		}
		if (!rejected)
			throw "cold compile accepted an implicit opaque handle conversion";
		result.update("Main.hx", source);
		if (GeneratedProgramRunner.exitCode(result.compile("Main")) != 2)
			throw "restored cast fixture failed";
		Sys.println("PASS: explicit cast separates generic operand inference from destination");
	}
}
