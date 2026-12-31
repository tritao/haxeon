package compiler.compilation;

import compiler.core.Diagnostic;
import compiler.core.DiskFiles;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.WideDigest;
import compiler.modules.ModuleRecordCodec.ModuleRecordReader;
import compiler.modules.ModuleRecordCodec.ModuleRecordWriter;
import compiler.modules.ModuleRecordCodec.StaleRecord;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.QueryStore.SegmentChecksum;

/**
 * The root result of the last build a query store's session wrote its output from (ADR 0025, F3 d, `build-result`): what it
 * read (the manifest of source files it named, every module file the session held, and the embedded texts their parses read),
 * what it wrote (the files at its output, by digest) and the warnings its modules gave, before the request's rules level them.
 * The rest of what a build reads (options, target, defines, roots, interfaces) is the store's identity, which leaves the
 * manifest out: a store outlives a file added or removed, but a result answers only a build of the same files. A later process answers a build of the same entry and output
 * with it before it loads the store, writing and typing nothing, while every one of those still holds (`answer`).
 */
class BuildResults extends compiler.query.QueryKind.QueryKindBase {
	public static inline final KIND = "build-result";

	/** The result the next save writes, and the one it last wrote. */
	var recorded:Null<BuildRecord> = null;

	var written:Null<BuildRecord> = null;

	public function new() {
		super(KIND);
		keyIdentity = compiler.query.QueryStore.QueryKeyIdentity.unnamed();
	}

	/**
	 * Records the build of `entry` that wrote the files at `output` from the source files `manifest` names: the modules `state`
	 * holds that have a file (`ModuleState.isSourceFile`), the warnings of those it built as the sources give them (a suppression is
	 * the source's, the levels are the request's).
	 */
	public function record(state:SessionState, entry:String, manifest:Array<String>, moduleNames:Array<String>,
			output:String, ?projections:Map<String, Bool>):Void {
		var built = [for (name in moduleNames) name => true], modules:Array<BuiltModule> = [];
		var names = [for (name in state.modules.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null || (!module.isSourceFile()
				&& (projections == null || name != compiler.modules.SharedHelperModule.NAME)))
				continue;
			var suppressions = module.warningSuppressions;
			modules.push({
				name: name,
				source: module.source,
				projected: name == compiler.modules.SharedHelperModule.NAME || (projections != null
					&& projections.exists(module.source.path) && module.source.path == module.source.physicalPath),
				embedded: [for (input in module.embeddedInputs) input],
				warnings: !built.exists(name) ? null : [
					for (diagnostic in module.diagnostics)
						if (diagnostic.severity.match(Warning)
						&& (suppressions == null || !suppressions.suppresses(diagnostic.code, diagnostic.span.start)))
						diagnostic
				]
			});
		}
		recorded = {
			entry: entry,
			manifest: manifestText(manifest),
			output: output,
			check: projections != null,
			modules: modules,
			outputs: projections != null ? [] : [for (path in filesAt(output)) {path: path, digest: fileDigest(path)}]
		};
	}

	/**
	 * The result the store in `segments` (paths, newest first), a store of `identity`, keeps of building `entry` to `output` from
	 * the files `manifest` names, when it is the last build's and every module file, embedded text and output file that build read
	 * or wrote is as it was; null otherwise. Reads the newest segment that holds a result, not the store; a segment that cannot be
	 * read answers nothing, and the load after it discards the store.
	 */
	public static function answer(identity:String, segments:Array<String>, entry:String, manifest:Array<String>,
			output:String, check:Bool = false):Null<StoredBuild> {
		try {
			for (path in segments) {
				var answered:Null<{done:Bool,
					value:Null<StoredBuild>}> = compiler.driver.QueryStoreFiles.withSegment(path,
					bytes -> {
						var input = compiler.query.QueryDatabase.storedSection(identity, bytes, KIND);
						if (input == null)
							return {done: true, value: null};
						if (input.flag())
							return {done: true, value: read(input, entry, manifestText(manifest), output, check)};
						return {done: false, value: null};
					});
				if (answered == null)
					return null;
				if (answered.done)
					return answered.value;
			}
		} catch (_:compiler.query.QueryStore.StoreUnreadable) {}
		return null;
	}

	static function read(input:QueryStoreReader, entry:String, manifest:String, output:String,
			check:Bool):Null<StoredBuild> {
		if (input.text() != entry || input.text() != manifest || input.text() != output)
			return null;
		var files:Map<String, SourceFile> = [],
			warned:Array<String> = [],
			checked:Map<String, CheckedSource> = [],
			sources:Map<String, {physical:String, text:String, standard:Bool}> = [];
		for (_ in 0...input.count()) {
			var name = input.text(),
				path = input.text(),
				physicalPath = input.text(),
				standardLibrary = input.flag(),
				hash = input.scalar(),
				second = input.scalar(),
				length = input.count();
			// FFI projections have no physical file. Their inputs are part of the verified store identity.
			var text:Null<String> = check && physicalPath == ""
				? input.text() : try DiskFiles.readText(physicalPath) catch (_:Exception) null;
			if (text == null)
				return null;
			if (text.byteLength() != length)
				return null;
			if (check) {
				var checksum = SegmentChecksum.of(std.bytes.Bytes.overString(text), 0);
				if (checksum.first != hash || checksum.second != second)
					return null;
				sources.set(path, {
					physical: physicalPath == "" ? path : physicalPath,
					text: text,
					standard: standardLibrary
				});
			} else {
				var file = new SourceFile(path, text, standardLibrary, physicalPath);
				if (file.contentHash() != hash || file.secondContentHash() != second)
					return null;
				files.set(path, file);
			}
			for (_ in 0...input.count()) {
				var embedded = input.text();
				if (compiler.core.EmbeddedText.currentDigest(embedded) != input.text())
					return null;
			}
			if (input.flag()) {
				warned.push(name);
				if (check && Paths.isAbsolute(physicalPath))
					checked.set(Paths.key(physicalPath), {name: name, path: path, text: text, physical: physicalPath});
			}
		}
		for (_ in 0...input.count()) {
			var path = input.text(), digest = [for (_ in 0...4) input.scalar()];
			var now = try ((DiskFiles.exists(path)
				&& !DiskFiles.isDirectory(path)) ? fileDigest(path) : null) catch (_:Exception) null;
			if (now == null || [for (index in 0...4) if (now[index] != digest[index]) index].length > 0)
				return null;
		}
		// Only a warning needs a line table. Keep the exact bytes just validated for its spans.
		var reader = new ModuleRecordReader(input, path -> {
			var file = files.get(path), source = sources.get(path);
			if (file == null && source != null) {
				file = new SourceFile(path, source.text, source.standard, source.physical);
				files.set(path, file);
			}
			return file;
		}),
			warnings:Array<{module:String, diagnostic:Diagnostic}> = [];
		try {
			for (name in warned)
				for (diagnostic in reader.diagnostics() ?? [])
					warnings.push({module: name, diagnostic: diagnostic});
		} catch (_:StaleRecord) {
			return null;
		}
		return {moduleNames: warned, warnings: warnings, checked: checked};
	}

	override function changedSince(since:Int):Bool
		return recorded != written;

	override function save(output:QueryStoreWriter, since:Int):Void {
		var result = recorded;
		output.flag(result != null && (since == 0 || result != written));
		if (result == null || (since != 0 && result == written))
			return;
		output.text(result.entry);
		output.text(result.manifest);
		output.text(result.output);
		output.count(result.modules.length);
		for (module in result.modules) {
			var source = module.source;
			output.text(module.name);
			output.text(source.path);
			output.text(module.projected ? "" : source.physicalPath);
			output.flag(source.isStandardLibrarySource);
			if (result.check) {
				var checksum = SegmentChecksum.of(source.bytes, 0);
				output.scalar(checksum.first);
				output.scalar(checksum.second);
			} else {
				// One-shot builds can release source bytes before recording the result.
				output.scalar(source.contentHash());
				output.scalar(source.secondContentHash());
			}
			output.count(source.byteLength);
			if (module.projected)
				output.text(source.text);
			output.count(module.embedded.length);
			for (embedded in module.embedded) {
				output.text(embedded.path);
				output.text(embedded.digest);
			}
			output.flag(module.warnings != null);
		}
		output.count(result.outputs.length);
		for (file in result.outputs) {
			output.text(file.path);
			for (part in file.digest)
				output.scalar(part);
		}
		var sources:Map<String, SourceFile> = [for (module in result.modules) module.source.path => module.source],
			writer = new ModuleRecordWriter(output, path -> sources.get(path));
		for (module in result.modules) {
			var warnings = module.warnings;
			if (warnings != null)
				writer.diagnostics(warnings);
		}
		written = result;
	}

	// A result is read on its own, before a load (`answer`): a load takes nothing from it.
	override function loadKeys(input:QueryStoreReader):Void {}

	override function loadMemos(input:QueryStoreReader, load:compiler.query.QueryStore.QueryStoreLoad):Void {}

	/** The manifest as a result compares it: its files in order, whatever order the request gave them in (`SourceManifestLoader`). */
	static function manifestText(manifest:Array<String>):String {
		var ordered = manifest.copy();
		std.Comparison.sort(ordered);
		return ordered.join("\n");
	}

	/** The files a build leaves at `output`: the output itself and those named after it (`<output>.<suffix>`). */
	static function filesAt(output:String):Array<String> {
		var directory = Paths.directory(output), name = Paths.withoutDirectory(output);
		var listed = try DiskFiles.readDirectory(directory == "" ? "." : directory) catch (_:Exception) [];
		var result = [
			for (entry in listed)
				if (entry == name || entry.startsWith(name + ".")) directory == "" ? entry : Paths.join([
					directory,
					entry
				])
		];
		std.Comparison.sort(result);
		return [for (path in result) if (!DiskFiles.isDirectory(path)) path];
	}

	static function fileDigest(path:String):Array<Int> {
		var digest = new WideDigest();
		digest.bytes(DiskFiles.readBytes(path));
		digest.finish();
		return [digest.first, digest.second, digest.third, digest.fourth];
	}
}

/** A build's result as a store gives it back: the modules it built and the warnings they gave, before the request's rules. */
typedef CheckedSource = {
	final name:String;
	final path:String;
	final physical:String;
	final text:String;
}

typedef StoredBuild = {
	final checked:Map<String, CheckedSource>;
	final moduleNames:Array<String>;
	final warnings:Array<{module:String, diagnostic:Diagnostic}>;
}

private typedef BuiltModule = {
	final name:String;
	final source:SourceFile;
	final projected:Bool;
	final embedded:Array<compiler.core.EmbeddedText.EmbeddedInput>;

	/** The warnings of a module the build built; null for one the session held that the build did not reach. */
	final warnings:Null<Array<Diagnostic>>;
}

private typedef BuildRecord = {
	final entry:String;
	final manifest:String;
	final output:String;
	final check:Bool;
	final modules:Array<BuiltModule>;
	final outputs:Array<{path:String, digest:Array<Int>}>;
}
