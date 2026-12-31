package build.native;

import compiler.core.Paths;
import platform.HostFiles;
import std.text.StringBuilder;

/**
 * Shared Ninja build-file writer and escaping/formatting utilities used by `NativeHxonNinja`,
 * `AotNinjaBuilder`, and future Ninja emitters.
 */
class NinjaWriter {
	final out = new StringBuilder();

	public function new() {}

	/** Writes the file comment, minimum Ninja version, and MSVC include-prefix header when `msvc` is true. */
	public function header(comment:String, msvc:Bool = false):Void {
		out.append("# " + comment + "\n");
		out.append("ninja_required_version = 1.5\n");
		if (msvc)
			out.append("msvc_deps_prefix = Note: including file:\n");
	}

	/** Writes a top-level Ninja variable assignment (`name = value`). */
	public function variable(name:String, value:String):Void
		out.append('$name = $value\n');

	/** Writes a blank separator line. */
	public function blank():Void
		out.append("\n");

	/** Writes a Ninja `rule` block with optional metadata fields. */
	public function rule(name:String, command:String, ?description:String, ?deps:String, ?depfile:String,
			?rspfile:String, ?rspfileContent:String):Void {
		out.append('rule $name\n');
		out.append('  command = $command\n');
		if (depfile != null)
			out.append('  depfile = $depfile\n');
		if (deps != null)
			out.append('  deps = $deps\n');
		if (rspfile != null)
			out.append('  rspfile = $rspfile\n');
		if (rspfileContent != null)
			out.append('  rspfile_content = $rspfileContent\n');
		if (description != null)
			out.append('  description = $description\n');
		out.append("\n");
	}

	/** Writes a Ninja `build` edge with optional implicit dependencies and per-edge variable bindings. */
	public function build(outputs:Array<String>, ruleName:String, inputs:Array<String>,
			?implicitDeps:Array<String>, ?bindings:Array<{name:String, value:String}>,
			trailingBlank:Bool = false):Void {
		out.append("build");
		for (output in outputs)
			out.append(" " + escapePath(output));
		out.append(': $ruleName');
		for (input in inputs)
			out.append(" " + escapePath(input));
		if (implicitDeps != null && implicitDeps.length > 0) {
			out.append(" |");
			for (dep in implicitDeps)
				out.append(" " + escapePath(dep));
		}
		out.append("\n");
		if (bindings != null)
			for (binding in bindings)
				if (binding.value != "")
					out.append('  ${binding.name} = ${binding.value}\n');
		if (trailingBlank)
			out.append("\n");
	}

	/** Writes the `default` targets line when `outputs` is non-empty. */
	public function defaultTargets(outputs:Array<String>):Void {
		if (outputs.length == 0)
			return;
		out.append("default");
		for (output in outputs)
			out.append(" " + escapePath(output));
		out.append("\n");
	}

	public function toString():String
		return out.toString();

	/** Escapes `$` for Ninja variable/flag strings. */
	public static function escapeDollar(text:String):String
		return text.replace("$", "$$");

	/** Escapes `$`, spaces, and colons for Ninja build-edge paths. */
	public static function escapePath(path:String):String
		return path.replace("$", "$$").replace(" ", "$ ").replace(":", "$:");

	/** Escapes and shell-quotes `text` for inclusion in a Ninja command variable. */
	public static function shellArg(text:String, windows:Bool):String {
		var escaped = escapeDollar(text);
		if (!escaped.contains(" ") && !escaped.contains("\t") && !escaped.contains("(") && !escaped.contains(")"))
			return escaped;
		return windows ? '"' + escaped.replace('"', '\\"') + '"' : "'" + escaped.replace("'", "'\\''") + "'";
	}

	/** Formats platform-neutral system library names (`m`, `pthread`, `advapi32`, `framework:CoreServices`) into linker arguments. */
	public static function formatSysLibs(libs:Array<String>, msvc:Bool):Array<String> {
		var out:Array<String> = [];
		for (lib in libs) {
			if (msvc)
				out.push(lib.endsWith(".lib") ? lib : lib + ".lib");
			else if (lib == "pthread")
				out.push("-pthread");
			else if (lib.startsWith("framework:")) {
				out.push("-framework");
				out.push(lib.removePrefix("framework:"));
			} else
				out.push("-l" + lib);
		}
		return out;
	}

	/** Writes `content` to `path` only when missing or different, avoiding redundant Ninja timestamp invalidations. */
	public static function writeIfChanged(path:String, content:String):Bool {
		if (HostFiles.exists(path) && HostFiles.readText(path) == content)
			return false;
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, content);
		return true;
	}
}
