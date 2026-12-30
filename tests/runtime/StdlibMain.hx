using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import sys.io.File;

/** Compiles a program against the selectively vendored Haxe standard library, which the Haxe compatibility option enables. */
class StdlibMain {
	/** Kept, never called: each source binding the test expects reaches the module only from code the program keeps. */
	static final BINDINGS =
		" @:keep function bindings():Void { Sys.setCwd('.'); Sys.putEnv('HAXEON_UNUSED', ''); Sys.command('true'); "
		+ "Sys.sleep(0); Sys.getChar(false); Sys.print(''); File.getContent('x'); File.getBytes('x'); File.saveContent('x', ''); "
		+ "FileSystem.createDirectory('x'); FileSystem.deleteFile('x'); FileSystem.deleteDirectory('x'); FileSystem.rename('x', 'y'); "
		+ "Date.now().getTime(); Reflect.compare(1, 2); Bytes.ofString('x'); }";

	static function main():Void {
		var output = Sys.args()[0];
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.update("Main.hx",
			"import Date; import std.Math; import Reflect; import haxe.io.Bytes; import haxe.io.BytesInput; import haxe.io.BytesOutput; import sys.FileSystem; import sys.io.File; "
			+ "import haxe.ds.ArraySort; import haxe.ds.Option; import haxe.ds.Either; function compare(left:Int, right:Int):Int return left - right; function optionValue():Option<Int> return Some(20); function eitherValue():Either<Int,String> return Left(22); function readOption(value:Option<Int>):Int return switch value { case Some(number): number; case None: 0; }; function readEither(value:Either<Int,String>):Int return switch value { case Left(number): number; case Right(_): 0; }; function stdlibWorks():Bool { var buffer = new std.text.StringBuilder(); buffer.append(\"A\"); buffer.append(\"1\"); buffer.appendChar(66); buffer.append(\"cdef\".utf8Bytes().drop(1)); buffer.append(\"XYZ\".utf8Bytes().slice(1, 2)); var floatBytes = Bytes.alloc(4); floatBytes.setFloat(0, 1.5); var random = Std.random(10); var cwd = Sys.getCwd(); var environment = Sys.getEnv(\"PATH\"); return floatBytes.getInt32(0) == 1069547520 && buffer.byteLength() == 7 && buffer.toString() == \"A1BdefY\" && StringTools.contains(\"abc\", \"b\") && StringTools.startsWith(\"abc\", \"ab\") && StringTools.endsWith(\"abc\", \"bc\") && StringTools.replace(\"a-b-a\", \"a\", \"x\") == \"x-b-x\" && StringTools.ltrim(\"  x\") == \"x\" && StringTools.rtrim(\"x \\t\") == \"x\" && StringTools.rtrim(\" \\n\") == \"\" && StringTools.trim(\" x \") == \"x\" && StringTools.lpad(\"x\", \"0\", 3) == \"00x\" && StringTools.lpad(\"x\", \"ab\", 4) == \"ababx\" && StringTools.lpad(\"abc\", \"0\", 2) == \"abc\" && StringTools.lpad(\"x\", \"\", 3) == \"x\" && StringTools.rpad(\"x\", \"0\", 3) == \"x00\" && StringTools.rpad(\"x\", \"ab\", 4) == \"xabab\" && StringTools.rpad(\"abc\", \"0\", 2) == \"abc\" && StringTools.rpad(\"x\", \"\", 3) == \"x\" && StringTools.hex(0) == \"0\" && StringTools.hex(42) == \"2A\" && StringTools.hex(42, 4) == \"002A\" && StringTools.hex(-1) == \"FFFFFFFF\" && StringTools.isSpace(\" x\", 0) && !StringTools.isSpace(\"\", 0) && !StringTools.isSpace(\"x\", -1) && !StringTools.isSpace(\"x\", 1) && Std.parseInt(\"42\") == 42 && Std.parseInt(\"-7\") == -7 && Std.parseInt(\"0x2A\") == 42 && Std.parseInt(\"12tail\") == 12 && Std.parseInt(\"bad\") == null && Std.parseFloat(\"3.5\") == 3.5 && Std.parseFloat(\"-2.25\") == -2.25 && Math.isNaN(Std.parseFloat(\"bad\")) && Math.isNaN(Std.parseFloat(\"\")) && Math.isNaN(Std.parseFloat(\"   \")) && Std.int(3.9) == 3 && Std.int(-3.9) == -3 && Std.int(7) == 7 && Std.string(42) == \"42\" && Math.pow(2.0, 3.0) == 8.0 && Math.round(Math.PI) == 3 && 5.5 % 2.0 == 1.5 && Std.random(0) == 0 && Std.random(1) == 0 && random >= 0 && random < 10 && cwd.byteLength() > 0 && Sys.time() >= 0.0 && Sys.cpuTime() >= 0.0 && Sys.threadCpuTime() >= 0.0 && Sys.processMemory() >= 0.0 && Sys.fullPath(\".\").byteLength() > 0 && Sys.executablePath().byteLength() > 0 && (environment == null || environment.byteLength() >= 0) && FileSystem.exists(cwd) && FileSystem.isDirectory(cwd) && FileSystem.readDirectory(cwd).length >= 0 && Sys.getPid() > 0 && Sys.args().length >= 0; } function main():Int { var values = [30, 10, 20, 20]; ArraySort.sort(values, compare); return stdlibWorks() ? values[0] + values[1] + values[2] - values[3] + readOption(optionValue()) + readEither(eitherValue()) - 20 : 0; }" + BINDINGS);
		if (compiler.modules.exists("haxe.ds.ArraySort"))
			throw "stdlib modules were loaded eagerly";
		var result = compiler.compile("Main");
		var sourceOwnedNatives = [
			"Std.parseInt",
			"Std.parseFloat",
			"Std.random",
			"Std.string",
			"Sys.time",
			"Sys.cpuTime",
			"Sys.threadCpuTime",
			"Sys.processMemory",
			"Sys.getCwd",
			"Sys.fullPath",
			"Sys.executablePath",
			"Sys.getEnv",
			"Sys.setCwd",
			"Sys.putEnv",
			"Sys.command",
			"Sys.sleep",
			"Sys.getPid",
			"Sys.getChar",
			"Sys.args",
			"Sys.println",
			"sys.io.File.getContent",
			"sys.io.File.getBytes",
			"sys.io.File.saveContent",
			"sys.io.File.saveBytes",
			"sys.FileSystem.exists",
			"sys.FileSystem.isDirectory",
			"sys.FileSystem.fullPath",
			"sys.FileSystem.absolutePath",
			"sys.FileSystem.readDirectory",
			"sys.FileSystem.createDirectory",
			"sys.FileSystem.deleteFile",
			"sys.FileSystem.deleteDirectory",
			"sys.FileSystem.rename",
			"Math.isNaN",
			"Math.pow",
			"Math.round",
			"Reflect.compare",
			"haxe.io.Bytes.alloc",
			"haxe.io.Bytes.ofString",
			"haxe.io.BytesInput.new",
			"haxe.io.BytesOutput.new",
			"Date.now",
			"__date_get_time"
		];
		for (native in compiler.nativeConfiguration())
			if (sourceOwnedNatives.indexOf(native.name) >= 0)
				throw 'source-owned native "${native.name}" remained in the host registry';
		// The prelude's names the compiler binds itself (ADR 0007 section 2) are the only ones without the intrinsic prefix.
		var preludeNatives = ["trace", "print", "println"];
		for (native in compiler.nativeConfiguration())
			if (preludeNatives.indexOf(native.name) < 0 && !StringTools.startsWith(native.name, "__"))
				throw 'ordinary API native "${native.name}" remained in the compiler intrinsic registry';
		for (module in [
			"Std",
			"StringTools",
			"Sys",
			"Date",
			"std.Math",
			"Reflect",
			"haxe.io.Bytes",
			"haxe.io.BytesInput",
			"haxe.io.BytesOutput",
			"sys.FileSystem",
			"sys.io.File",
			"haxe.ds.ArraySort",
			"haxe.ds.Option",
			"haxe.ds.Either"
		])
			if (!compiler.modules.exists(module))
				throw 'stdlib module "$module" was not discovered';
		if (compiler.compile("Main").retyped.length != 0)
			throw "unchanged stdlib modules were not cached";
		var stringToolsSymbols:Map<String, Bool> = [
			"__string_starts_with" => true,
			"__string_ends_with" => true,
			"__string_replace" => true,
			"__string_ltrim" => true,
			"__string_trim" => true,
			"__string_is_space" => true
		];
		var stdSymbols:Map<String, Bool> = [
			"__std_parse_float" => true,
			"__std_random" => true,
			"__std_string" => true
		];
		var sysSymbols:Map<String, Bool> = [
			"sys_time" => true,
			"sys_cpu_time" => true,
			"sys_thread_cpu_time" => true,
			"sys_process_memory" => true,
			"__sys_get_cwd" => true,
			"__fs_absolute" => true,
			"__sys_exe_path" => true,
			"__sys_get_env" => true,
			"sys_getpid" => true,
			"__sys_args" => true,
			"__sys_set_cwd" => true,
			"__sys_put_env" => true,
			"__sys_command" => true,
			"sys_sleep" => true,
			"sys_get_char" => true,
			"__sys_print" => true
		];
		var fileSymbols:Map<String, Bool> = [
			"__fs_read_text" => true,
			"__fs_read" => true,
			"__fs_write" => true
		];
		var fileSystemSymbols:Map<String, Bool> = [
			"__fs_kind" => true,
			"__fs_absolute" => true,
			"__fs_list" => true,
			"__fs_create_directory" => true,
			"__fs_delete_file" => true,
			"__fs_delete_directory" => true,
			"__fs_rename" => true
		];
		var dateSymbols:Map<String, Bool> = ["__date_now" => true, "__date_get_time" => true];
		var coreSymbols:Map<String, Bool> = ["__math_is_nan" => true, "__math_pow" => true,
			"__reflect_compare" => true];
		var bytesSymbols:Map<String, Bool> = ["__bytes_alloc" => true, "__bytes_of_string" => true];
		for (native in result.artifact.hashLink().module.natives) {
			var symbol = result.artifact.hashLink().module.strings[native.name];
			stringToolsSymbols.remove(symbol);
			stdSymbols.remove(symbol);
			sysSymbols.remove(symbol);
			fileSymbols.remove(symbol);
			fileSystemSymbols.remove(symbol);
			dateSymbols.remove(symbol);
			coreSymbols.remove(symbol);
			bytesSymbols.remove(symbol);
		}
		for (symbol in stringToolsSymbols.keys())
			throw 'StringTools source binding "$symbol" was not emitted';
		for (symbol in stdSymbols.keys())
			throw 'Std source binding "$symbol" was not emitted';
		for (symbol in sysSymbols.keys())
			throw 'Sys source binding "$symbol" was not emitted';
		for (symbol in fileSymbols.keys())
			throw 'sys.io.File source binding "$symbol" was not emitted';
		for (symbol in fileSystemSymbols.keys())
			throw 'sys.FileSystem source binding "$symbol" was not emitted';
		for (symbol in dateSymbols.keys())
			throw 'Date source binding "$symbol" was not emitted';
		for (symbol in coreSymbols.keys())
			throw 'core source binding "$symbol" was not emitted';
		for (symbol in bytesSymbols.keys())
			throw 'haxe.io.Bytes source binding "$symbol" was not emitted';
		File.saveBytes(output, result.artifact.hashLink().hashLinkBytes().toBytes());

		var invalid = new Compiler("stdlib");
		invalid.options = new CompileOptions({compatHaxe: true});
		invalid.update("Main.hx",
			'import haxe.ds.Option; function main():Int { var value:Option<Int> = Some("bad"); return 0; }');
		try {
			invalid.compile("Main");
			throw "generic enum accepted an invalid payload";
		} catch (_:CompileError) {}

		var missing = new Compiler("stdlib");
		missing.options = new CompileOptions({compatHaxe: true});
		missing.update("Main.hx", "import haxe.ds.Missing; function main():Int return 0;");
		try {
			missing.compile("Main");
			throw "missing stdlib import compiled";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E2001")
				throw error;
		}
	}
}
