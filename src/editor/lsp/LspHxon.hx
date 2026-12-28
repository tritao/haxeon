package editor.lsp;

import workspace.ProjectWorkspace;
#if haxeon
import compiler.core.CancellationToken;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.core.Source.SourceFile;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol.LspRequestError;
import haxe.io.Bytes;
import haxe.io.Path;
import portable.FileStamp;
import project.PackageManifest;
import std.document.Document;
import std.document.Problem;
import std.document.SourceFile as HxonSource;
import std.schema.HxonAssist;
import std.schema.HxonAssist.HxonCompletionKind;
import std.schema.HxonAssist.HxonDiagnosticSeverity;
import std.schema.HxonAssist.HxonScan;
import std.schema.HxonAssist.HxonScanPart;
import std.schema.Schema;
import sys.FileSystem;
import sys.io.File;
import workspace.FileUri;

/** A `.hxon` file as the editor sees it: an open document's text, else the disk's. */
private typedef HxonFile = {
	final path:String;
	final text:String;

	/** The version on disk the text was read at, null for an open document's. */
	final stamp:Null<Bytes>;

	/** The text with LSP's positions. */
	final source:SourceFile;

	/** The file on its own, its imports only listed; null while it does not parse. */
	final document:Null<Document>;

	/** The files it imports: those it last had when it does not parse, so that one mistyped key does not detach them. */
	final imports:Array<String>;

	/** The contract the file declares, null when it is not a sound schema. */
	final schema:Null<Schema>;

	/** Monotonic revision identifying this snapshot for `programCache` validation. */
	final revision:Int;

	/** Lazy token scan reused across completion requests while this snapshot stays current. */
	var ?scan:HxonScan;
}

private typedef CachedProgram = {
	final program:HxonProgram;
	final inputs:Array<{path:String, revision:Int}>;
}

/** The `.hxon` files of the workspace, and those a manifest's `[[generate]]` names as a schema, by `Paths.key`. */
private typedef HxonCatalog = {
	final paths:Map<String, String>;
	final declared:Map<String, Bool>;
}

/** A document nothing imports, with all it imports. */
private typedef HxonProgram = {
	final main:String;

	/** Null when it, or a file it imports, does not parse, for `problem`. */
	final document:Null<Document>;

	final problem:Null<Problem>;
}

private typedef HxonContract = {
	final schema:Schema;

	/** The schema's file, null for the contract of schemas themselves. */
	final path:Null<String>;

	/** Whether the document is one of the schema's, not a part whose kinds the schema only knows. */
	final whole:Bool;
}

private typedef LspHxonDiagnostic = {
	final start:Int;
	final end:Int;
	final severity:Int;
	final message:String;
}

/**
 * Thin LSP adapter over `std.schema.HxonAssist`.
 *
 * Manages open buffers, workspace `.hxon` / `.schema.hxon` discovery, cross-root program caching,
 * and JSON-RPC protocol translation while delegating scanning, completion, hover, go-to-definition,
 * diagnostics, and rename to `std.schema.HxonAssist`.
 */
@:allow(editor.lsp)
class LspHxon {
	static inline final EXTENSION = ".hxon";
	static inline final SCHEMA_EXTENSION = ".schema.hxon";

	/** Directories a workspace is searched through before giving up on the rest of it. */
	static inline final DIRECTORY_LIMIT = 20000;

	/** What the client is told of a document that is wrong. */
	static inline final SOURCE = "hxon";

	// CompletionItemKind's Field, Class, Reference and EnumMember.
	static inline final FIELD_ITEM = 5;
	static inline final BLOCK_ITEM = 7;
	static inline final REFERENCE_ITEM = 18;
	static inline final VALUE_ITEM = 20;

	final documents:DocumentStore;
	final project:ProjectWorkspace;

	/** The open HXON documents, path by URI. One without a file is known by the language it was opened with. */
	final opened:Map<String, String> = [];

	final files:Map<String, HxonFile> = [];
	final programCache:Map<String, CachedProgram> = [];
	final published:Map<String, String> = [];
	var fileRevision = 0;
	var catalog:Null<HxonCatalog> = null;
	var bootstrap:Null<Schema> = null;

	/** Whether a change has not been diagnosed yet. */
	var pending = false;

	function new(documents:DocumentStore, project:ProjectWorkspace) {
		this.documents = documents;
		this.project = project;
	}

	/** Whether `request` is about an HXON document, which the compiler's handlers must not see. */
	function handles(method:String, request:Dynamic):Bool {
		if (!StringTools.startsWith(method, "textDocument/"))
			return false;
		var params:Dynamic = Reflect.field(request, "params"),
			textDocument:Dynamic = params == null ? null : Reflect.field(params, "textDocument"),
			uri:Dynamic = textDocument == null ? null : Reflect.field(textDocument, "uri");
		if (!(uri is String))
			return false;
		return opened.exists(uri) || StringTools.endsWith(FileUri.toPath(uri), EXTENSION)
			|| Reflect.field(textDocument, "languageId") == "hxon";
	}

	function handle(protocol:LspProtocol, method:String, request:Dynamic, id:Dynamic):Array<String> {
		function answer(query:() -> Dynamic):Array<String>
			return protocol.cancellable(id, (_:CancellationToken) -> query());
		return switch method {
			case "textDocument/didOpen": synchronize(protocol, request, true);
			case "textDocument/didChange": synchronize(protocol, request, false);
			case "textDocument/didClose": close(protocol, request);
			case "textDocument/diagnostic": answer(() -> pull(protocol.document(request)));
			case "textDocument/definition": answer(() -> definition(protocol.document(request), request));
			case "textDocument/prepareRename": answer(() -> prepareRename(protocol.document(request), request));
			case "textDocument/rename": answer(() -> rename(protocol, protocol.document(request), request));
			case "textDocument/hover": answer(() -> hover(protocol.document(request), request));
			case "textDocument/completion": answer(() -> completion(protocol.document(request), request));
			case "textDocument/formatting": answer(() -> formatting(protocol.document(request)));
			// The server offers these for Haxeon sources, and a client asks for every document it sends.
			default: id == null ? [] : answer(() -> null);
		}
	}

	function synchronize(protocol:LspProtocol, request:Dynamic, opening:Bool):Array<String> {
		var params = LspProtocol.required(request, "params"),
			textDocument = LspProtocol.required(params, "textDocument"),
			uri = LspProtocol.requiredString(textDocument, "uri"),
			version = LspProtocol.requiredInt(textDocument, "version");
		if (opening) {
			var document = documents.open(uri, version, LspProtocol.requiredString(textDocument, "text"));
			opened.set(uri, normalized(document.path));
			// A file the search of the workspace did not find is new, or outside it.
			var known = catalog;
			if (known != null && !known.paths.exists(Paths.key(document.path)))
				catalog = null;
		} else {
			var raw = LspProtocol.required(params, "contentChanges"),
				changes:Null<Array<Dynamic>> = (raw is Array) ? raw : null;
			if (changes == null)
				throw new LspRequestError(-32602, 'Field "contentChanges" must be an array');
			if (documents.applyChanges(uri, version, changes) == null)
				return [];
		}
		return changed(protocol);
	}

	function close(protocol:LspProtocol, request:Dynamic):Array<String> {
		var uri = LspProtocol.documentUri(request), path = opened.get(uri);
		documents.close(uri);
		opened.remove(uri);
		published.remove(uri);
		if (path != null) {
			var key = Paths.key(path);
			files.remove(key);
			programCache.remove(key);
			if (!FileSystem.exists(path))
				catalog = null;
		}
		if (!opened.keys().hasNext())
			programCache.clear();
		return [LspProtocol.notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []})]
			.concat(changed(protocol));
	}

	/** Files changed on disk: a document, a schema, or a manifest that may name one. */
	function watchedFiles(protocol:LspProtocol, request:Dynamic):Array<String> {
		var raw = LspProtocol.required(LspProtocol.required(request, "params"), "changes"),
			changes:Null<Array<Dynamic>> = (raw is Array) ? raw : null,
			concerned = false;
		for (change in changes ?? []) {
			var path = ProjectWorkspace.pathFromUri(LspProtocol.requiredString(change, "uri"));
			if (StringTools.endsWith(path, EXTENSION) || PackageManifest.isManifestName(Path.withoutDirectory(path)))
				concerned = true;
		}
		return concerned ? workspaceChanged(protocol) : [];
	}

	function workspaceChanged(protocol:LspProtocol):Array<String> {
		catalog = null;
		programCache.clear();
		return changed(protocol);
	}

	function changed(protocol:LspProtocol):Array<String> {
		if (!opened.keys().hasNext() && !published.keys().hasNext())
			return [];
		pending = true;
		return protocol.documentSync.deferDiagnostics ? [] : diagnosePending();
	}

	// ---- Files ----

	/** The path a document's URI names, as `project` spells paths; one without a file keeps its name. */
	static function normalized(path:String):String
		return Path.isAbsolute(path) ? Paths.normalize(path) : path;

	/** The file at `path`, null when there is none. */
	function file(path:String):Null<HxonFile> {
		var key = Paths.key(path),
			known = files.get(key),
			open = documents.forPath(path);
		if (open != null) {
			if (known != null && known.stamp == null && known.text == open.source)
				return known;
			return remember(key, path, open.source, null, open.snapshot, known);
		}
		var stamp = FileStamp.read(path);
		if (stamp == null) {
			files.remove(key);
			return null;
		}
		if (known != null) {
			var read = known.stamp;
			if (read != null && read.compare(stamp) == 0)
				return known;
		}
		var text:Null<String> = try File.getContent(path) catch (_:haxe.Exception) null;
		return text == null ? null : remember(key, path, text, stamp, new SourceFile(path, text), known);
	}

	function remember(key:String, path:String, text:String, stamp:Null<Bytes>, source:SourceFile,
			previous:Null<HxonFile>):HxonFile {
		var document = switch Document.parse(text) {
			case Ok(parsed): parsed;
			case Err(_): null;
		}
		var scan:Null<HxonScan> = null;
		var imports = if (document != null) {
			[for (directive in document.imports) importedPath(path, directive.target)];
		} else {
			scan = HxonAssist.scan(text);
			var scanned = [for (directive in scan.imports) importedPath(path, directive.target)];
			scanned.length > 0 || previous == null ? scanned : previous.imports;
		};
		var schema = document == null || !document.roots.exists(root -> root.kind == "schema") ? null
			: switch Schema.ofDocument(document) {
				case Ok(contract): contract;
				case Err(_): null;
			};
		var entry:HxonFile = {
			path: path,
			text: text,
			stamp: stamp,
			source: source,
			document: document,
			imports: imports,
			schema: schema,
			revision: ++fileRevision,
			scan: scan
		};
		files.set(key, entry);
		return entry;
	}

	static function scanOf(entry:HxonFile):HxonScan {
		var cached = entry.scan;
		if (cached == null)
			entry.scan = cached = HxonAssist.scan(entry.text);
		return cached;
	}

	static function importedPath(importer:String, target:String):String
		return Paths.normalize(Path.join([Path.directory(importer), target]));

	/** The `.hxon` files of the workspace's folders, and of the projects or directories of open documents outside them. */
	function known():HxonCatalog {
		var current = catalog;
		if (current != null)
			return current;
		var found:HxonCatalog = {paths: [], declared: []},
			folders = [for (folder in project.folders()) folder],
			visited:Map<String, Bool> = [];
		for (folder in folders)
			search(folder, true, found, visited);
		for (path in opened) {
			found.paths.set(Paths.key(path), path);
			if (!Path.isAbsolute(path)
				|| folders.exists(folder -> Paths.keyContains(Paths.key(folder), Paths.key(path))))
				continue;
			var root = projectRoot(path);
			if (root != null)
				search(root, true, found, visited);
			else {
				// Any directory at all, such as a home: only the file's own is read.
				search(Path.directory(path), false, found, visited);
				search(Path.join([Path.directory(path), "schemas"]), false, found, visited);
			}
		}
		catalog = found;
		return found;
	}

	/** The nearest directory around `path` with a manifest. */
	static function projectRoot(path:String):Null<String> {
		var directory = Path.directory(path);
		while (directory != "") {
			if (FileSystem.exists(Path.join([directory, "haxeon.toml"])))
				return directory;
			var parent = Path.directory(directory);
			if (parent == directory)
				break;
			directory = parent;
		}
		return null;
	}

	static function search(root:String, deep:Bool, into:HxonCatalog, visited:Map<String, Bool>):Void {
		var queue = [root], next = 0;
		while (next < queue.length && next < DIRECTORY_LIMIT) {
			var directory = queue[next++],
				resolved = try Paths.resolvedKey(FileSystem.fullPath(directory)) catch (_:haxe.Exception) continue;
			if (visited.exists(resolved))
				continue;
			visited.set(resolved, true);
			var names = try FileSystem.readDirectory(directory) catch (_:haxe.Exception) continue;
			names.sort(Reflect.compare);
			for (name in names) {
				var path = Paths.normalize(Path.join([directory, name]));
				if (StringTools.endsWith(name, EXTENSION))
					into.paths.set(Paths.key(path), path);
				else if (PackageManifest.isManifestName(name))
					declaredSchemas(path, into, visited);
				else if (deep && !StringTools.startsWith(name, ".") && name != "node_modules" && name != "build"
					&& name != "out"
					&& (try FileSystem.isDirectory(path) catch (_:haxe.Exception) false))
					queue.push(path);
			}
		}
	}

	/** The schemas the manifest at `path` generates code from, plus generated shader `.schema.hxon` files. */
	static function declaredSchemas(path:String, into:HxonCatalog, visited:Map<String, Bool>):Void {
		try {
			var text = File.getContent(path);
			var hasGenerator = text.indexOf("hxon-schema") >= 0;
			var hasOutputDir = text.indexOf("outputDir") >= 0;
			var outputDir = PackageManifest.defaultOutputDir(path);
			if (hasGenerator || hasOutputDir) {
				var manifest = PackageManifest.parse(path, text);
				outputDir = manifest.outputDir;
				for (generator in manifest.generators)
					if (generator.kind == "hxon-schema") {
						var input = Path.isAbsolute(generator.input) ? Paths.normalize(generator.input)
							: importedPath(path, generator.input);
						into.paths.set(Paths.key(input), input);
						into.declared.set(Paths.key(input), true);
					}
			}
			var buildRoot = Path.isAbsolute(outputDir) ? Paths.normalize(outputDir) : importedPath(path, outputDir);
			var generatedShaders = Paths.normalize(Path.join([buildRoot, "host", "generated", "shaders"]));
			if (FileSystem.exists(generatedShaders) && FileSystem.isDirectory(generatedShaders))
				search(generatedShaders, true, into, visited);
		} catch (_:haxe.Exception) {
			// The project's own configuration reports a manifest that does not parse.
		}
	}

	// ---- Documents ----

	/** The documents `path` is part of: those that import it and nothing imports, or itself. */
	function mains(path:String):Array<String> {
		var importers:Map<String, Array<String>> = [], paths = [for (other in known().paths) other];
		for (open in opened)
			if (!paths.contains(open))
				paths.push(open);
		for (other in paths) {
			var entry = file(other);
			if (entry == null)
				continue;
			for (target in entry.imports) {
				var key = Paths.key(target), all = importers.get(key);
				if (all == null)
					importers.set(key, [other]);
				else
					all.push(other);
			}
		}
		var found:Array<String> = [], seen:Map<String, Bool> = [Paths.key(path) => true], queue = [path], next = 0;
		while (next < queue.length) {
			var current = queue[next++], above = importers.get(Paths.key(current));
			if (above == null)
				found.push(current);
			else
				for (importer in above)
					if (!seen.exists(Paths.key(importer))) {
						seen.set(Paths.key(importer), true);
						queue.push(importer);
					}
		}
		// A cycle has no end; the parser reports it in any file of it.
		if (found.length == 0)
			found.push(path);
		found.sort(Reflect.compare);
		return found;
	}

	function program(main:String):HxonProgram {
		var key = Paths.key(main), cached = programCache.get(key);
		if (cached != null) {
			var fresh = true;
			for (input in cached.inputs) {
				var current = file(input.path), rev = current == null ? -1 : current.revision;
				if (rev != input.revision) {
					fresh = false;
					break;
				}
			}
			if (fresh)
				return cached.program;
		}
		var entry = file(main);
		if (entry == null) {
			programCache.remove(key);
			return {main: main, document: null, problem: null};
		}
		var inputs:Array<{path:String, revision:Int}> = [{path: main, revision: entry.revision}];
		var result:HxonProgram = switch Document.parseWithImports(entry.text, path -> {
			var imported = file(path);
			inputs.push({path: path, revision: imported == null ? -1 : imported.revision});
			return imported == null ? Err("no such file") : Ok(imported.text);
		}, main) {
			case Ok(document): {main: main, document: document, problem: null};
			case Err(problem): {main: main, document: null, problem: problem};
		}
		programCache.set(key, {program: result, inputs: inputs});
		return result;
	}

	/**
	 * Visits parsed documents `path` is part of lazily, returning the first non-null answer from `visit`. Falls back to the
	 * file parsed alone when no importing program parses.
	 */
	function firstProgram<T>(path:String, visit:(HxonProgram, HxonSource) -> Null<T>):Null<T> {
		var any = false;
		for (main in mains(path)) {
			var found = program(main), source = fileOf(found, path);
			if (source == null)
				continue;
			any = true;
			var answer = visit(found, source);
			if (answer != null)
				return answer;
		}
		if (!any) {
			var entry = file(path);
			if (entry != null && entry.document != null) {
				var fallback:HxonProgram = {main: path, document: entry.document, problem: null},
					source = fileOf(fallback, path);
				if (source != null)
					return visit(fallback, source);
			}
		}
		return null;
	}

	/** Where a parsed file is. The main file of a document parsed on its own has no path. */
	static inline function pathOf(program:HxonProgram, source:HxonSource):String
		return source.path == "" ? program.main : source.path;

	static function fileOf(program:HxonProgram, path:String):Null<HxonSource> {
		var document = program.document;
		return document == null ? null
			: document.files.find(source -> Paths.equals(pathOf(program, source), path));
	}

	function rangeJson(program:HxonProgram, targetPath:String, start:Int, end:Int):Dynamic {
		var entry = file(targetPath),
			docSource = fileOf(program, targetPath),
			source = entry != null && (docSource == null || entry.text == docSource.text) ? entry.source
				: new SourceFile(targetPath, docSource == null ? "" : docSource.text);
		return LspProtocol.sourceRange(source, start, end);
	}

	/** Workspace-relative path for hover display. */
	function displayPath(path:String):String {
		for (folder in project.folders())
			if (path != folder && Paths.keyContains(Paths.key(folder), Paths.key(path)))
				return path.substr(StringTools.endsWith(folder, "/") ? folder.length : folder.length + 1);
		return path;
	}

	// ---- Schemas ----

	function schemaOfSchemas():Schema {
		var contract = bootstrap;
		if (contract == null)
			bootstrap = contract = Schema.bootstrap().unwrap();
		return contract;
	}

	function isSchema(path:String):Bool
		return StringTools.endsWith(path, SCHEMA_EXTENSION) || known().declared.exists(Paths.key(path));

	/** The schemas of the workspace, the likeliest for `main` first: beside it, then in the nearest directory, then declared ones. */
	function schemas(main:String):Array<HxonFile> {
		var found = [for (path in known().paths) if (isSchema(path)) path], declared = known().declared;
		function distance(path:String):Int {
			var here = Path.directory(main).split("/"), there = Path.directory(path).split("/"), shared = 0;
			while (shared < here.length && shared < there.length && here[shared] == there[shared])
				shared++;
			return here.length + there.length - 2 * shared;
		}
		found.sort((left, right) -> {
			var nearer = distance(left) - distance(right);
			if (nearer != 0)
				return nearer;
			var leftDeclared = declared.exists(Paths.key(left));
			return leftDeclared == declared.exists(Paths.key(right)) ? Reflect.compare(left, right) : leftDeclared
				? -1 : 1;
		});
		var result:Array<HxonFile> = [];
		for (path in found) {
			var entry = file(path);
			if (entry != null && entry.schema != null)
				result.push(entry);
		}
		return result;
	}

	/**
	 * The contract of the document `main`, whose first block is a `kind`: `house.schema.hxon` beside `house.hxon` whatever its root,
	 * else the nearest schema with that root, else, for a part no document here imports, the nearest that knows the kind.
	 */
	function contract(main:String, kind:Null<String>):Null<HxonContract> {
		if (isSchema(main))
			return {schema: schemaOfSchemas(), path: null, whole: true};
		var candidates = schemas(main),
			partial:Null<HxonContract> = null,
			own = Paths.key(Path.withoutExtension(main) + SCHEMA_EXTENSION);
		for (entry in candidates) {
			var schema = entry.schema;
			if (schema != null && Paths.key(entry.path) == own)
				return {schema: schema, path: entry.path, whole: true};
		}
		for (entry in candidates) {
			var schema = entry.schema;
			if (schema == null || kind == null)
				continue;
			if (schema.root == kind)
				return {schema: schema, path: entry.path, whole: true};
			if (partial == null && schema.rule(kind) != null)
				partial = {schema: schema, path: entry.path, whole: false};
		}
		return partial;
	}

	function contractOf(program:HxonProgram):Null<HxonContract> {
		var document = program.document;
		return contract(program.main, document == null || document.roots.length == 0 ? null : document.roots[0].kind);
	}

	function schemaDocOf(contract:Null<HxonContract>):Null<Document> {
		var path = contract == null ? null : contract.path,
			entry = path == null ? null : file(path);
		return entry == null ? null : entry.document;
	}

	// ---- Diagnostics ----

	static inline function severityCode(severity:HxonDiagnosticSeverity):Int
		return switch severity {
			case Error: 1;
			case Warning: 2;
		}

	/** What is wrong with the document `main`, by the file it is in. */
	function diagnose(main:String, into:Map<String, Array<LspHxonDiagnostic>>):Void {
		var program = program(main), document = program.document;
		function add(path:String, start:Int, end:Int, severity:Int, message:String):Void {
			var all = into.get(path);
			if (all == null)
				into.set(path, all = []);
			// A file two documents share has its own mistakes once.
			if (!all.exists(other -> other.start == start && other.message == message))
				all.push({start: start, end: end, severity: severity, message: message});
		}
		if (program.problem != null) {
			var diag = HxonAssist.problemToDiagnostic(program.problem, "", Error, main);
			add(diag.file, diag.start, diag.end, severityCode(diag.severity), diag.message);
		}
		if (document == null)
			return;
		var contract = contractOf(program),
			whole = contract != null && contract.whole,
			isSchemaDoc = whole && contract != null && contract.path == null,
			schema = whole && !isSchemaDoc && contract != null ? contract.schema : null;
		for (diag in HxonAssist.diagnoseDocument(document, schema, null, isSchemaDoc, main))
			add(diag.file, diag.start, diag.end, severityCode(diag.severity), diag.message);
	}

	function diagnosticsJson(entry:HxonFile, diagnostics:Array<LspHxonDiagnostic>):Array<Dynamic> {
		var ordered = diagnostics.copy();
		ordered.sort((left, right) -> left.start - right.start);
		return [for (diagnostic in ordered)
			({
				range: LspProtocol.sourceRange(entry.source, diagnostic.start, diagnostic.end),
				severity: diagnostic.severity,
				source: SOURCE,
				message: diagnostic.message
			}:Dynamic)];
	}

	/**
	 * Diagnoses every open document again, since one may import or be checked against another, and gives the files whose
	 * diagnostics changed: the open ones and the ones they import.
	 */
	function diagnosePending():Array<String> {
		if (!pending)
			return [];
		pending = false;
		var found:Map<String, Array<LspHxonDiagnostic>> = [],
			done:Map<String, Bool> = [],
			result:Array<String> = [],
			current:Map<String, Bool> = [];
		for (path in opened) {
			for (main in mains(path))
				if (!done.exists(main)) {
					done.set(main, true);
					diagnose(main, found);
				}
			if (!found.exists(path))
				found.set(path, []);
		}
		var paths = [for (path in found.keys()) path];
		paths.sort(Reflect.compare);
		for (path in paths) {
			var entry = file(path);
			if (entry == null)
				continue;
			var uri = documents.uri(path),
				open = documents.forPath(path),
				items = diagnosticsJson(entry, found.get(path) ?? []),
				fingerprint = haxe.Json.stringify(items);
			current.set(uri, true);
			if (published.get(uri) == fingerprint)
				continue;
			published.set(uri, fingerprint);
			var params:Dynamic = {uri: uri, diagnostics: items};
			if (open != null)
				Reflect.setField(params, "version", open.version);
			result.push(LspProtocol.notification("textDocument/publishDiagnostics", params));
		}
		for (uri in [for (uri in published.keys()) uri])
			if (!current.exists(uri)) {
				published.remove(uri);
				result.push(LspProtocol.notification("textDocument/publishDiagnostics", {uri: uri, diagnostics: []}));
			}
		if (PeakProbe.on())
			PeakProbe.mark("lsp-hxon-diagnose-done");
		return result;
	}

	function pull(document:LspDocument):Dynamic {
		var path = normalized(document.path), found:Map<String, Array<LspHxonDiagnostic>> = [], entry = file(path);
		for (main in mains(path))
			diagnose(main, found);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-hxon-pull-done");
		return {kind: "full", items: entry == null ? [] : diagnosticsJson(entry, found.get(path) ?? [])};
	}

	// ---- Navigation ----

	static function offsetOf(document:LspDocument, request:Dynamic):Int
		return LspProtocol.positionOffset(document, LspProtocol.position(request)).toInt();

	function definition(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		var found = firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var def = HxonAssist.definitionInDocument(parsed, source, offset, program.main);
			return def == null ? null : ({
				uri: documents.uri(def.file),
				range: rangeJson(program, def.file, def.start, def.end)
			}:Dynamic);
		});
		if (found != null)
			return found;
		// The directive opens its file even while that file or this one does not parse.
		var entry = file(path);
		if (entry == null)
			return null;
		var imp = HxonAssist.importAtOffset(entry.text, offset, entry.document, scanOf(entry), path);
		if (imp == null)
			return null;
		var target = importedPath(path, imp.target);
		if (file(target) == null)
			return null;
		var start = {line: 0, character: 0};
		return {uri: documents.uri(target), range: {start: start, end: start}};
	}

	function prepareRename(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var target = HxonAssist.prepareRenameInDocument(parsed, source, offset);
			return target == null ? null : ({
				range: LspProtocol.sourceRange(document.snapshot, target.range.start, target.range.end),
				placeholder: target.id
			}:Dynamic);
		});
	}

	/** Renames the ID under the cursor in every document that has its block, or in none. */
	function rename(protocol:LspProtocol, document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path),
			offset = offsetOf(document, request),
			typed = LspProtocol.requiredString(LspProtocol.required(request, "params"), "newName"),
			name = StringTools.startsWith(typed, "#") ? typed.substr(1) : typed,
			located = firstProgram(path, (program, source) -> {
				var parsed = program.document;
				if (parsed == null)
					return null;
				var identity = HxonAssist.identityAt(parsed, source, offset),
					target = identity == null ? null : parsed.byId(identity.id);
				return identity != null && target != null ? {id: identity.id,
					home: pathOf(program, target.file)} : null;
			}),
				id = located == null ? null : located.id,
				home = located == null ? null : located.home;
		if (id == null || home == null)
			throw new LspRequestError(-32803, "There is no block ID to rename here");
		var edits = [], seen:Map<String, Bool> = [];
		if (name == id)
			return protocol.features.workspaceEditJson(protocol, []);
		// The block's file may be in documents that this one is not in.
		for (main in mains(home)) {
			var program = program(main), parsed = program.document;
			if (parsed == null) {
				var problem = program.problem, entry = file(main);
				throw new LspRequestError(-32803, 'Cannot rename #$id while a document that uses it has an error: '
					+ (problem == null || entry == null ? main : problem.describe(entry.text)));
			}
			var fileEdits = switch HxonAssist.renameInDocument(parsed, id, name, main) {
				case Ok(list): list;
				case Err(message): throw new LspRequestError(-32803, message);
			};
			for (edit in fileEdits) {
				var key = Paths.key(edit.file) + ":" + edit.start;
				if (seen.exists(key))
					continue;
				seen.set(key, true);
				edits.push({
					path: edit.file,
					range: rangeJson(program, edit.file, edit.start, edit.end),
					newText: edit.newText
				});
			}
		}
		return protocol.features.workspaceEditJson(protocol, edits);
	}

	// ---- Hover ----

	function hover(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var contract = contractOf(program),
				found = HxonAssist.hoverInDocument(parsed, source, offset, contract == null ? null : contract.schema,
					schemaDocOf(contract), displayPath, program.main);
			return found == null ? null : ({
				contents: {kind: "markdown", value: found.doc},
				range: LspProtocol.sourceRange(document.snapshot, found.range.start, found.range.end)
			}:Dynamic);
		});
	}

	// ---- Completion ----

	static inline function completionKindCode(kind:HxonCompletionKind):Int
		return switch kind {
			case Block: BLOCK_ITEM;
			case Field: FIELD_ITEM;
			case Value: VALUE_ITEM;
			case Reference: REFERENCE_ITEM;
		}

	/** Offers what the schema allows at the cursor. The document need not parse, as it seldom does while one is typed. */
	function completion(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path),
			offset = offsetOf(document, request),
			current = file(path),
			scan = current != null ? scanOf(current) : HxonAssist.scan(document.source),
			needsDoc = scan.at(offset).place.match(ReferenceField(_)),
			items:Array<Dynamic> = [],
			offered:Map<String, Bool> = [],
			roots = mains(path);
		for (main in roots) {
			var entry = file(main),
				kinds = entry == null ? [] : scanOf(entry).roots,
				contract = contract(main, kinds.length == 0 ? null : kinds[0]),
				schema = contract == null ? null : contract.schema,
				rootKinds:Array<String> = if (isSchema(main)) ["schema"]
					else if (!Paths.equals(main, path)) schema == null ? [] : schema.kinds()
					else [for (candidate in schemas(main)) if (candidate.schema != null) candidate.schema.root],
				scanParts:Array<HxonScanPart> = [for (member in parts(main)) {path: member.path, scan: scanOf(member)}],
				parsed = needsDoc ? program(main).document : null;
			for (candidate in HxonAssist.completeScanned(scan, offset, schema, scanParts, parsed, rootKinds,
				schemaDocOf(contract))) {
				if (offered.exists(candidate.label))
					continue;
				offered.set(candidate.label, true);
				var range = LspProtocol.sourceRange(document.snapshot, candidate.replaceStart, candidate.replaceEnd);
				var item:Dynamic = {
					label: candidate.label,
					kind: completionKindCode(candidate.kind),
					// Clients compare with what is typed, which has the quote or the "#".
					filterText: candidate.insertText,
					sortText: StringTools.lpad(Std.string(items.length), "0", 4),
					insertTextFormat: 1,
					textEdit: {range: range, newText: candidate.insertText}
				};
				if (candidate.detail != null)
					Reflect.setField(item, "detail", candidate.detail);
				if (candidate.doc != null)
					Reflect.setField(item, "documentation", {kind: "markdown", value: candidate.doc});
				items.push(item);
			}
		}
		return {isIncomplete: false, items: items};
	}

	/** The files of the document `main`, itself first, whether or not they parse. */
	function parts(main:String):Array<HxonFile> {
		var queue = [main], seen:Map<String, Bool> = [Paths.key(main) => true], result:Array<HxonFile> = [], next = 0;
		while (next < queue.length) {
			var entry = file(queue[next++]);
			if (entry == null)
				continue;
			result.push(entry);
			for (target in entry.imports)
				if (!seen.exists(Paths.key(target))) {
					seen.set(Paths.key(target), true);
					queue.push(target);
				}
		}
		return result;
	}

	// ---- Formatting ----

	/** The canonical layout, as an edit of the lines that change. A document that does not parse stays: its diagnostic says why. */
	function formatting(document:LspDocument):Array<Dynamic> {
		var formatted = switch Document.parse(document.source).andThen(parsed -> parsed.format()) {
			case Ok(next): next.source;
			case Err(_): return [];
		};
		if (formatted == document.source)
			return [];
		var before = document.source.split("\n"), after = formatted.split("\n"), head = 0, tail = 0;
		while (head < before.length && head < after.length && before[head] == after[head])
			head++;
		while (tail < before.length - head && tail < after.length - head
			&& before[before.length - tail - 1] == after[after.length - tail - 1])
			tail++;
		// Whole lines with their ends, but for the last one, which has none.
		var from = byteLength(before, head),
			to = byteLength(before, before.length - tail),
			text = [for (index in head...after.length - tail) after[index]
				+ (index + 1 < after.length ? "\n" : "")].join("");
		return [{range: LspProtocol.sourceRange(document.snapshot, from, to), newText: text}];
	}

	/** The UTF-8 bytes of the first `count` lines, each but the last of all with its end. */
	static function byteLength(lines:Array<String>, count:Int):Int {
		var length = 0;
		for (index in 0...count)
			length += Bytes.ofString(lines[index]).length + (index + 1 < lines.length ? 1 : 0);
		return length;
	}
}
#else

/**
 * Stock Haxe, which only type-checks the server (tests/integration/test-type-check-all.sh), does not see HXON's packages
 * (`build.CompilerSources.PACKAGES`): there no document is one of HXON.
 */
@:allow(editor.lsp)
class LspHxon {
	final pending = false;

	function new(documents:DocumentStore, project:ProjectWorkspace) {}

	function handles(method:String, request:Dynamic):Bool
		return false;

	function handle(protocol:LspProtocol, method:String, request:Dynamic, id:Dynamic):Array<String>
		return [];

	function watchedFiles(protocol:LspProtocol, request:Dynamic):Array<String>
		return [];

	function workspaceChanged(protocol:LspProtocol):Array<String>
		return [];

	function diagnosePending():Array<String>
		return [];
}
#end
