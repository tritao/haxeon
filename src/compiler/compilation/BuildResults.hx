package compiler.compilation;

import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.modules.ModuleRecordCodec.ModuleRecordReader;
import compiler.modules.ModuleRecordCodec.ModuleRecordWriter;
import compiler.modules.ModuleRecordCodec.StaleRecord;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.WideDigest;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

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
			output:String):Void {
		var built = [for (name in moduleNames) name => true], modules:Array<BuiltModule> = [];
		var names = [for (name in state.modules.keys()) name];
		names.sort(Reflect.compare);
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null || !module.isSourceFile())
				continue;
			var suppressions = module.warningSuppressions;
			modules.push({
				name: name,
				source: module.source,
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
			modules: modules,
			outputs: [for (path in filesAt(output)) {path: path, digest: fileDigest(path)}]
		};
	}

	/**
	 * The result the store in `segments` (paths, newest first), a store of `identity`, keeps of building `entry` to `output` from
	 * the files `manifest` names, when it is the last build's and every module file, embedded text and output file that build read
	 * or wrote is as it was; null otherwise. Reads the newest segment that holds a result, not the store; a segment that cannot be
	 * read answers nothing, and the load after it discards the store.
	 */
	public static function answer(identity:String, segments:Array<String>, entry:String, manifest:Array<String>,
			output:String):Null<StoredBuild> {
		for (path in segments) {
			// Read without the store's lock: another process's compaction may have removed it since it was listed.
			var bytes:Null<haxe.io.Bytes> = try compiler.driver.QueryStoreFiles.segment(path)
				catch (_:haxe.Exception) null;
			if (bytes == null)
				return null;
			var result:Null<StoredBuild> = null;
			var done = false;
			try {
				var input = compiler.query.QueryDatabase.storedSection(identity, bytes, KIND);
				if (input == null)
					done = true;
				else if (input.flag()) {
					result = read(input, entry, manifestText(manifest), output);
					done = true;
				}
			} catch (_:compiler.query.QueryStore.StoreUnreadable) {
				done = true;
			}
			portable.StoreNatives.unmap(bytes);
			if (done)
				return result;
		}
		return null;
	}

	static function read(input:QueryStoreReader, entry:String, manifest:String, output:String):Null<StoredBuild> {
		if (input.text() != entry || input.text() != manifest || input.text() != output)
			return null;
		var files:Map<String, SourceFile> = [], warned:Array<String> = [];
		for (_ in 0...input.count()) {
			var name = input.text(),
				path = input.text(),
				physicalPath = input.text(),
				standardLibrary = input.flag(),
				hash = input.scalar(),
				second = input.scalar(),
				length = input.count();
			var text:Null<String> = try File.getContent(physicalPath) catch (_:haxe.Exception) null;
			if (text == null)
				return null;
			var file = new SourceFile(path, text, standardLibrary, physicalPath);
			if (file.contentHash() != hash || file.secondContentHash() != second || file.bytes.length != length)
				return null;
			files.set(path, file);
			for (_ in 0...input.count()) {
				var embedded = input.text();
				if (compiler.core.EmbeddedText.currentDigest(embedded) != input.text())
					return null;
			}
			if (input.flag())
				warned.push(name);
		}
		for (_ in 0...input.count()) {
			var path = input.text(), digest = [for (_ in 0...4) input.scalar()];
			var now = try (FileSystem.exists(path)
				&& !FileSystem.isDirectory(path) ? fileDigest(path) : null) catch (_:haxe.Exception) null;
			if (now == null || [for (index in 0...4) if (now[index] != digest[index]) index].length > 0)
				return null;
		}
		var reader = new ModuleRecordReader(input, path -> files.get(path)),
			warnings:Array<{module:String, diagnostic:Diagnostic}> = [];
		try {
			for (name in warned)
				for (diagnostic in reader.diagnostics() ?? [])
					warnings.push({module: name, diagnostic: diagnostic});
		} catch (_:StaleRecord) {
			return null;
		}
		return {moduleNames: warned, warnings: warnings};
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
			output.text(source.physicalPath);
			output.flag(source.isStandardLibrarySource);
			output.scalar(source.contentHash());
			output.scalar(source.secondContentHash());
			output.count(source.bytes.length);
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
		ordered.sort(Reflect.compare);
		return ordered.join("\n");
	}

	/** The files a build leaves at `output`: the output itself and those named after it (`<output>.<suffix>`). */
	static function filesAt(output:String):Array<String> {
		var directory = Path.directory(output), name = Path.withoutDirectory(output);
		var listed = try FileSystem.readDirectory(directory == "" ? "." : directory) catch (_:haxe.Exception)[];
		var result = [
			for (entry in listed)
				if (entry == name || StringTools.startsWith(entry, name + ".")) directory == "" ? entry : Path.join([
					directory,
					entry
				])
		];
		result.sort(Reflect.compare);
		return [for (path in result) if (!FileSystem.isDirectory(path)) path];
	}

	static function fileDigest(path:String):Array<Int> {
		var digest = new WideDigest();
		digest.bytes(File.getBytes(path));
		digest.finish();
		return [digest.first, digest.second, digest.third, digest.fourth];
	}
}

/** A build's result as a store gives it back: the modules it built and the warnings they gave, before the request's rules. */
typedef StoredBuild = {
	final moduleNames:Array<String>;
	final warnings:Array<{module:String, diagnostic:Diagnostic}>;
}

private typedef BuiltModule = {
	final name:String;
	final source:SourceFile;
	final embedded:Array<compiler.core.EmbeddedText.EmbeddedInput>;

	/** The warnings of a module the build built; null for one the session held that the build did not reach. */
	final warnings:Null<Array<Diagnostic>>;
}

private typedef BuildRecord = {
	final entry:String;
	final manifest:String;
	final output:String;
	final modules:Array<BuiltModule>;
	final outputs:Array<{path:String, digest:Array<Int>}>;
}
