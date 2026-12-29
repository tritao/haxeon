package compiler.ffi.clang;

import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.ffi.ProcessOutputCapture;
import haxe.Json;
import sys.FileSystem;
import sys.io.File;

typedef ClangInvocationOptions = {
	final header:String;
	final target:String;
	final language:String;
	final standard:String;
	final includes:Array<String>;
	final defines:Array<String>;
	final clang:String;
	final compileCommands:Null<String>;
	final useHostTarget:Bool;
}

/** Builds the stable, diagnostic-friendly command line shared by C and C++. */
class ClangInvocation {
	final options:ClangInvocationOptions;

	@:processWide("each clang executable's own target triple, which does not change while the process runs")
	static final hostTargets:Map<String, String> = [];

	/** Returns the target triple selected by the compiler executable itself. */
	public static function hostTarget(clang:String = "clang++"):String {
		var cached = hostTargets.get(clang);
		if (cached != null)
			return cached;
		var process = ProcessOutputCapture.capture(clang, ["-dumpmachine"],
			ProcessOutputCapture.defaultDiagnosticLimit),
			output = StringTools.trim(process.stdout);
		if (process.exitCode != 0 || output.isEmpty())
			throw new InternalError('Clang "$clang" could not report its host target${output.isEmpty() ? "" : ":\n$output"}');
		var target = StringTools.trim(output.split("\n")[0]);
		hostTargets.set(clang, target);
		return target;
	}

	/** Returns whether a requested triple describes this compiler's native ABI. */
	public static function isHostTarget(target:String, clang:String = "clang++"):Bool {
		return targetKey(target) == targetKey(hostTarget(clang));
	}

	public function new(options:ClangInvocationOptions) {
		if (options.language != "c" && options.language != "c++")
			throw new InternalError('Unsupported Clang language "${options.language}"');
		if (options.standard.isEmpty())
			throw new InternalError("Clang language standard cannot be empty");
		this.options = options;
	}

	public function arguments():Array<String> {
		var result = ["-x", options.language, '-std=${options.standard}'];
		if (!options.useHostTarget)
			result = result.concat(["-target", options.target]);
		result = result.concat(["-w", "-ferror-limit=1", "-fno-caret-diagnostics"]);
		// C++ headers commonly depend on the hosted standard library. Keeping
		// -ffreestanding for C preserves the existing C ABI import behavior, but
		// passing it to clang++ makes headers such as <vector> unusable.
		if (options.language == "c")
			result.insert(3, "-ffreestanding");
		var compileFlags = options.compileCommands == null ? [] : compileDatabaseFlags(options.compileCommands,
			options.header);
		for (flag in compileFlags)
			result.push(flag);
		for (include in options.includes)
			result.push('-I$include');
		for (define in options.defines)
			result.push('-D$define');
		return result;
	}

	function compileDatabaseFlags(path:String, header:String):Array<String> {
		if (!FileSystem.exists(path))
			throw new InternalError('Compilation database "$path" does not exist');
		var parsed:Dynamic;
		try {
			parsed = Json.parse(File.getContent(path));
		} catch (error:Exception)
			throw new InternalError('Could not parse compilation database "$path": $error');
		var entries:Null<Array<Dynamic>> = parsed;
		if (entries == null)
			throw new InternalError('Compilation database "$path" must contain an array');
		var headerPath = FileSystem.fullPath(header), selected:Dynamic = null;
		for (entry in entries) {
			var file:Null<String> = ClangAstTools.stringField(entry, "file"),
				directory:Null<String> = ClangAstTools.stringField(entry, "directory");
			if (file == null)
				continue;
			var candidate = isAbsolute(file) || directory == null ? file : Paths.join([directory, file]),
				resolved = FileSystem.fullPath(candidate);
			if (resolved == headerPath) {
				selected = entry;
				break;
			}
			if (selected == null)
				selected = entry;
		}
		if (selected == null)
			throw new InternalError('Compilation database "$path" contains no commands');
		var directory:Null<String> = ClangAstTools.stringField(selected, "directory"),
			arguments:Null<Array<String>> = Reflect.field(selected, "arguments");
		if (arguments == null) {
			var command:Null<String> = ClangAstTools.stringField(selected, "command");
			if (command == null)
				throw new InternalError('Compilation database entry in "$path" has neither arguments nor command');
			arguments = splitCommand(command);
		}
		var result:Array<String> = [], index = 1;
		while (index < arguments.length) {
			var argument = arguments[index];
			if (argument == "-c" || argument == "-fsyntax-only") {
				index++;
				continue;
			}
			if (argument == "-o" || argument == "-MF" || argument == "-MT" || argument == "-MQ"
				|| argument == "-include-pch") {
				index += 2;
				continue;
			}
			if (StringTools.startsWith(argument, "-std=")
				|| argument == "-std"
				|| StringTools.startsWith(argument, "-target=")
				|| argument == "-target"
				|| StringTools.startsWith(argument, "--target=")
				|| argument == "--target"
				|| argument == "-x"
				|| argument == "-Winvalid-pch") {
				index += (argument == "-std" || argument == "-target" || argument == "--target"
					|| argument == "-x") ? 2 : 1;
				continue;
			}
			if (!StringTools.startsWith(argument, "-") && isSourcePath(argument)) {
				index++;
				continue;
			}
			result.push(argument);
			index++;
		}
		if (directory != null)
			result = ["-working-directory", (directory:String)].concat(result);
		return result;
	}

	static function isSourcePath(path:String):Bool {
		var lower = path.toLowerCase();
		return StringTools.endsWith(lower, ".c") || StringTools.endsWith(lower, ".cc")
			|| StringTools.endsWith(lower, ".cpp")
			|| StringTools.endsWith(lower, ".cxx") || StringTools.endsWith(lower, ".m")
			|| StringTools.endsWith(lower, ".mm")
			|| StringTools.endsWith(lower, ".h") || StringTools.endsWith(lower, ".hh")
			|| StringTools.endsWith(lower, ".hpp")
			|| StringTools.endsWith(lower, ".hxx");
	}

	static function isAbsolute(path:String):Bool {
		var bytes = path.utf8Bytes();
		return StringTools.startsWith(path, "/")
			|| (bytes.length > 2 && bytes.get(1) == ":".code
			&& (bytes.get(2) == "/".code || bytes.get(2) == "\\".code));
	}

	static function targetKey(target:String):String {
		var value = target.toLowerCase(),
			parts = value.split("-"),
			architecture = parts.length == 0 ? value : parts[0];
		architecture = switch architecture {
			case "amd64" | "x64": "x86_64";
			case "arm64": "aarch64";
			default: architecture;
		};
		if (value.contains("windows") || value.contains("mingw") || value.contains("msvc")) {
			var abi = value.contains("msvc") ? "msvc" : (value.contains("mingw") || value.contains("gnu"))
				? "gnu" : "windows";
			return '$architecture-windows-$abi';
		}
		if (value.contains("darwin") || value.contains("apple"))
			return '$architecture-darwin';
		if (value.contains("linux"))
			return '$architecture-linux';
		return value;
	}

	static function splitCommand(command:String):Array<String> {
		// `quote` is the code point of the quote that is open, or 0.
		var result:Array<String> = [], current = new StringBuilder(), quote = 0;
		for (character in command.codePoints()) {
			if (quote != 0) {
				if (character == quote)
					quote = 0;
				else
					current.appendChar(character);
			} else if (character == "'".code || character == '"'.code)
				quote = character;
			else if (character == " ".code || character == "\t".code || character == "\r".code
				|| character == "\n".code) {
				if (current.utf16Length() > 0) {
					result.push(current.toString());
					current = new StringBuilder();
				}
			} else
				current.appendChar(character);
		}
		if (current.utf16Length() > 0)
			result.push(current.toString());
		return result;
	}
}
