package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.EmbeddedText.EmbeddedInput;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.driver.SourceManifestLoader.SourcePlaces;
import compiler.modules.ModuleState;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/** A module's rows of the report, in UTF-8, and what they were made from. */
private class ModuleRows {
	public final path:String;
	public final digest:String;
	public final embedded:Array<EmbeddedInput>;
	public final bytes:Bytes;

	public function new(path:String, digest:String, embedded:Array<EmbeddedInput>, bytes:Bytes) {
		this.path = path;
		this.digest = digest;
		this.embedded = embedded;
		this.bytes = bytes;
	}
}

/**
 * The inputs report (`--inputs-output`): the modules a compile read, one line each, sorted by module: name, path and SHA-256 of
 * the module's text (for the generated identity table, of its file), separated by tabs; each is followed by a line per text its
 * parse embedded. A session writes it after every build and an edit seldom changes it, so each module's lines are kept with what
 * they were made from.
 */
class InputsReport {
	final modules:Map<String, ModuleRows> = [];

	public function new() {}

	/** The report, in UTF-8, on the modules `names` of `compiler`, which `request` loaded from the files `places` placed. */
	public function of(compiler:compiler.Compiler, names:Array<String>, request:CompilerRequest,
			places:SourcePlaces):Bytes {
		var sorted = names.copy();
		std.Comparison.sort(sorted);
		// The rows of a module that left the program are not kept.
		for (name in [for (name in modules.keys()) if (!compiler.modules.exists(name)) name])
			modules.remove(name);
		var report = new BytesBuffer();
		for (name in sorted) {
			var state = compiler.modules.get(name);
			if (state == null)
				throw new InternalError("Compiled module has no source: " + name);
			var digest = state.loadedDigest(), kept = modules.get(name);
			if (kept == null || kept.path != state.source.path || kept.digest != digest
				|| !sameEmbedded(kept.embedded, state.embeddedInputs)) {
				kept = new ModuleRows(state.source.path, digest, state.embeddedInputs,
					Bytes.ofString(rows(name, state, request, places)));
				modules.set(name, kept);
			}
			report.add(kept.bytes);
		}
		return report.getBytes();
	}

	/**
	 * One line of the report. Of its fields only a path can hold a tab or a line break, which a file name may on POSIX: they are
	 * written as `%` escapes (and so is `%`), which leaves the back slashes of a Windows path as they are.
	 */
	public static function line(name:String, path:String, digest:String):String {
		var escaped = path.replace("%", "%25").replace("\t", "%09").replace("\n", "%0A").replace("\r", "%0D");
		return '$name\t$escaped\t$digest\n';
	}

	/** The path `line` wrote as `field`. */
	public static function unescapePath(field:String):String
		return field.replace("%09", "\t").replace("%0A", "\n").replace("%0D", "\r").replace("%25", "%");

	/** The module's lines. */
	static function rows(name:String, state:ModuleState, request:CompilerRequest, places:SourcePlaces):String {
		// Explicit manifests use root-relative diagnostic paths; reports must name the physical input files.
		var file = places.file(state.source.path), path = file == null ? state.source.path : DiskFiles.fullPath(file);
		if (file == null && !Paths.isAbsolute(path)) {
			var standard = Paths.join([request.stdlib, path]);
			if (DiskFiles.exists(standard))
				path = DiskFiles.fullPath(standard);
		}
		// The identity table's text is generated from every other module during the compile; its file is the input.
		var lines = line(name, path, state.loadedDigest()), embedded = state.embeddedInputs.copy();
		embedded.sort((left, right) -> std.Comparison.compare(left.path, right.path));
		for (input in embedded)
			lines += line(name + ":embed", input.path, input.digest);
		return lines;
	}

	static function sameEmbedded(left:Array<EmbeddedInput>, right:Array<EmbeddedInput>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].path != right[index].path || left[index].digest != right[index].digest)
				return false;
		return true;
	}
}
