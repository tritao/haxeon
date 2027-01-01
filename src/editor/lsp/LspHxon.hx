package editor.lsp;

import compiler.core.CancellationToken;
import compiler.core.DiskFiles;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.core.Source.SourceFile;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol.LspRequestError;
import editor.lsp.LspWire.FileEdit;
import editor.lsp.LspWire.LspCompletionItem;
import editor.lsp.LspWire.LspDiagnostic;
import editor.lsp.LspWire.LspJson;
import editor.lsp.LspWire.LspLocation;
import editor.lsp.LspWire.LspRange;
import project.PackageManifest;
import std.bytes.Bytes;
import std.collections.ReadonlyArray;
import std.document.Block;
import std.document.Document;
import std.document.Problem;
import std.document.SourceFile as HxonSource;
#if !wasm
import std.fs.FileStamp;
#end
import std.fs.Path;
import std.schema.HxonAssist;
import std.schema.HxonAssist.HxonCompletionKind;
import std.schema.HxonAssist.HxonDiagnosticSeverity;
import std.schema.HxonAssist.HxonScan;
import std.schema.HxonAssist.HxonScanPart;
import std.schema.Schema;
import workspace.FileUri;
import workspace.ProjectWorkspace;
import runtime.DynamicAccess;

/** A `.hxon` file as the editor sees it: an open document's text, else the disk's. */
private typedef HxonFile = {
	final path:String;
	final text:String;

	/** The version on disk the text was read at, null for an open document's. */
	final stamp:Null<Bytes>;

	/** The text with LSP's positions. */
	final source:SourceFile;

	/** Whether the text parses on its own. */
	final parses:Bool;

	/** The files it imports: those it last had when it does not parse, so that one mistyped key does not detach them. */
	final imports:Array<String>;

	/** The contract the file declares, null when it is not a sound schema. */
	final schema:Null<Schema>;

	/** Monotonic revision identifying this snapshot for `programCache` validation. */
	final revision:Int;

	/** Lazy token scan reused across completion requests while this snapshot stays current. */
	var ?scan:HxonScan;

	/**
	 * The file on its own, its imports only listed: parsed again for the first request that reads it (`documentOf`). Most
	 * files are only ever read as part of an importing program, which parses them itself.
	 */
	var ?document:Document;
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
 * diagnostics, and rename to `std.schema.HxonAssist`. It adds the actions that wrap a block and remove a wrapper.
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

	/** The open HXON documents' text. */
	final documents = new DocumentStore();

	/** The directories the editor opened. */
	var folders:Array<String> = [];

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

	function new() {}

	/** Follows the `initialize` request: the folders the editor opens. */
	function initialize(request:Dynamic):Array<String> {
		folders = ProjectWorkspace.workspaceRoots(LspWire.required(request, "params"));
		return [];
	}

	/** Follows a `workspace/didChangeWorkspaceFolders`. */
	function changeFolders(protocol:LspProtocol, request:Dynamic):Array<String> {
		var event = LspWire.required(LspWire.required(request, "params"), "event");
		folders = ProjectWorkspace.changedFolders(folders,
			LspProtocol.workspaceFolderUris(LspWire.required(event, "added")),
			LspProtocol.workspaceFolderUris(LspWire.required(event, "removed")));
		return workspaceChanged(protocol);
	}

	/** Whether `message` names an HXON document at `uri`, by its file or by the language it is opened with. */
	static function isHxon(uri:String, message:Dynamic):Bool
		return FileUri.toPath(uri).endsWith(EXTENSION)
			|| DynamicAccess.field(DynamicAccess.field(DynamicAccess.field(message, "params"), "textDocument"),
			"languageId") == "hxon";

	function document(request:Dynamic):LspDocument
		return documents.get(LspProtocol.documentUri(request));

	/** Whether `request` is about an HXON document, which the compiler's handlers must not see. */
	function handles(method:String, request:Dynamic):Bool {
		if (!method.startsWith("textDocument/"))
			return false;
		var uri = LspProtocol.namedDocument(request);
		return uri != null && (opened.exists(uri) || isHxon(uri, request));
	}

	function handle(protocol:LspProtocol, method:String, request:Dynamic, id:Dynamic):Array<String> {
		function answer(query:() -> Null<LspJson>):Array<String>
			return protocol.cancellable(id, (_:CancellationToken) -> query());
		return switch method {
			case "textDocument/didOpen": synchronize(protocol, request, true);
			case "textDocument/didChange": synchronize(protocol, request, false);
			case "textDocument/didClose": close(protocol, request);
			case "textDocument/diagnostic": answer(() -> pull(document(request)));
			case "textDocument/definition": answer(() -> definition(document(request), request));
			case "textDocument/prepareRename": answer(() -> prepareRename(document(request), request));
			case "textDocument/rename": answer(() -> rename(document(request), request));
			case "textDocument/hover": answer(() -> hover(document(request), request));
			case "textDocument/completion": answer(() -> completion(document(request), request));
			case "textDocument/codeAction": answer(() -> {
					var actions = codeActions(document(request), request);
					actions == null ? null : LspWire.list(actions);
				});
			case "textDocument/formatting": answer(() -> LspWire.list(formatting(document(request))));
			// The server offers these for Haxeon sources, and a client asks for every document it sends.
			default: id == null ? [] : answer(() -> null);
		}
	}

	function synchronize(protocol:LspProtocol, request:Dynamic, opening:Bool):Array<String> {
		var document = documents.synchronize(request, opening);
		if (document == null)
			return [];
		if (opening) {
			opened.set(document.uri, normalized(document.path));
			// A file the search of the workspace did not find is new, or outside it.
			var known = catalog;
			if (known != null && !known.paths.exists(Paths.key(document.path)))
				catalog = null;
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
			if (!DiskFiles.exists(path))
				catalog = null;
		}
		if (!opened.keys().hasNext())
			programCache.clear();
		return [LspProtocol.notification("textDocument/publishDiagnostics", LspWire.publishDiagnostics(uri, []))]
			.concat(changed(protocol));
	}

	/** Files changed on disk: a document, a schema, or a manifest that may name one. */
	function watchedFiles(protocol:LspProtocol, request:Dynamic):Array<String> {
		var raw = LspWire.required(LspWire.required(request, "params"), "changes"),
			changes:Null<Array<Dynamic>> = (raw is Array) ? raw : null,
			concerned = false;
		for (change in changes ?? []) {
			var path = ProjectWorkspace.pathFromUri(LspWire.requiredString(change, "uri"));
			if (path.endsWith(EXTENSION) || PackageManifest.isManifestName(Paths.withoutDirectory(path)))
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
		return Paths.isAbsolute(path) ? Paths.normalize(path) : path;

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
		#if wasm
		if (!DiskFiles.exists(path)) {
			files.remove(key);
			return null;
		}
		var stamp:Null<std.bytes.Bytes> = null;
		#else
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
		#end
		var text:Null<String> = try DiskFiles.readText(path) catch (_:Exception) null;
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
			parses: document != null,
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

	/** The file parsed on its own, null while it does not parse. */
	static function documentOf(entry:HxonFile):Null<Document> {
		if (entry.document == null && entry.parses)
			entry.document = switch Document.parse(entry.text) {
				case Ok(parsed): parsed;
				case Err(_): null;
			};
		return entry.document;
	}

	static function importedPath(importer:String, target:String):String
		return Paths.normalize(Paths.join([Paths.directory(importer), target]));

	/** The `.hxon` files of the workspace's folders, and of the projects or directories of open documents outside them. */
	function known():HxonCatalog {
		var current = catalog;
		if (current != null)
			return current;
		var found:HxonCatalog = {paths: [], declared: []},
			visited:Map<String, Bool> = [];
		for (folder in folders)
			search(folder, true, found, visited);
		for (path in opened) {
			found.paths.set(Paths.key(path), path);
			if (!Paths.isAbsolute(path)
				|| folders.exists(folder -> Paths.keyContains(Paths.key(folder), Paths.key(path))))
				continue;
			var root = projectRoot(path);
			if (root != null)
				search(root, true, found, visited);
			else {
				// Any directory at all, such as a home: only the file's own is read.
				search(Paths.directory(path), false, found, visited);
				search(Paths.join([Paths.directory(path), "schemas"]), false, found, visited);
			}
		}
		catalog = found;
		return found;
	}

	/** The nearest directory around `path` with a manifest. */
	static function projectRoot(path:String):Null<String> {
		for (ancestor in Path.of(path).ancestors().slice(1))
			if (DiskFiles.exists(ancestor.join("haxeon.toml")))
				return ancestor;
		return null;
	}

	static function search(root:String, deep:Bool, into:HxonCatalog, visited:Map<String, Bool>):Void {
		var queue = [root], next = 0;
		while (next < queue.length && next < DIRECTORY_LIMIT) {
			var directory = queue[next++],
				resolved = try Paths.resolvedKey(DiskFiles.fullPath(directory)) catch (_:Exception) continue;
			if (visited.exists(resolved))
				continue;
			visited.set(resolved, true);
			var names = try DiskFiles.readDirectory(directory) catch (_:Exception) continue;
			std.Comparison.sort(names);
			for (name in names) {
				var path = Paths.normalize(Paths.join([directory, name]));
				if (name.endsWith(EXTENSION))
					into.paths.set(Paths.key(path), path);
				else if (PackageManifest.isManifestName(name))
					declaredSchemas(path, into, visited);
				else if (deep && !name.startsWith(".") && name != "node_modules" && name != "build"
					&& name != "out"
					&& (try DiskFiles.isDirectory(path) catch (_:Exception) false))
					queue.push(path);
			}
		}
	}

	/** The schemas the manifest at `path` generates code from, plus generated shader `.schema.hxon` files. */
	static function declaredSchemas(path:String, into:HxonCatalog, visited:Map<String, Bool>):Void {
		try {
			var text = DiskFiles.readText(path);
			var hasGenerator = text.contains("hxon-schema");
			var hasOutputDir = text.contains("outputDir");
			var outputDir = PackageManifest.defaultOutputDir(path);
			if (hasGenerator || hasOutputDir) {
				var manifest = PackageManifest.parse(path, text);
				outputDir = manifest.outputDir;
				for (generator in manifest.generators)
					if (generator.kind == "hxon-schema") {
						var input = Paths.isAbsolute(generator.input) ? Paths.normalize(generator.input)
							: importedPath(path, generator.input);
						into.paths.set(Paths.key(input), input);
						into.declared.set(Paths.key(input), true);
					}
			}
			var buildRoot = Paths.isAbsolute(outputDir) ? Paths.normalize(outputDir) : importedPath(path, outputDir);
			var generatedShaders = Paths.normalize(Paths.join([buildRoot, "host", "generated", "shaders"]));
			if (DiskFiles.exists(generatedShaders) && DiskFiles.isDirectory(generatedShaders))
				search(generatedShaders, true, into, visited);
		} catch (_:Exception) {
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
		std.Comparison.sort(found);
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
			var alone = entry == null ? null : documentOf(entry);
			if (alone != null) {
				var fallback:HxonProgram = {main: path, document: alone, problem: null},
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

	function rangeJson(program:HxonProgram, targetPath:String, start:Int, end:Int):LspRange {
		var entry = file(targetPath),
			docSource = fileOf(program, targetPath),
			source = entry != null && (docSource == null || entry.text == docSource.text) ? entry.source
				: new SourceFile(targetPath, docSource == null ? "" : docSource.text);
		return LspProtocol.sourceRange(source, start, end);
	}

	/** Workspace-relative path for hover display. */
	function displayPath(path:String):String {
		for (folder in folders)
			if (path != folder && Paths.keyContains(Paths.key(folder), Paths.key(path))) {
				// By code points: `path` may spell the folder with other separators or, on Windows, in another case.
				var index = path.startIndex();
				for (_ in 0...folder.codePointCount() + (folder.endsWith("/") ? 0 : 1))
					index = path.indexAfter(index);
				return path.slice(index);
			}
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
		return path.endsWith(SCHEMA_EXTENSION) || known().declared.exists(Paths.key(path));

	/** The schemas of the workspace, the likeliest for `main` first: beside it, then in the nearest directory, then declared ones. */
	function schemas(main:String):Array<HxonFile> {
		var found = [for (path in known().paths) if (isSchema(path)) path], declared = known().declared;
		function distance(path:String):Int {
			var here = Paths.directory(main).split("/"), there = Paths.directory(path).split("/"), shared = 0;
			while (shared < here.length && shared < there.length && here[shared] == there[shared])
				shared++;
			return here.length + there.length - 2 * shared;
		}
		found.sort((left, right) -> {
			var nearer = distance(left) - distance(right);
			if (nearer != 0)
				return nearer;
			var leftDeclared = declared.exists(Paths.key(left));
			return leftDeclared == declared.exists(Paths.key(right))
				? std.Comparison.compare(left, right) : leftDeclared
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
			own = Paths.key(Paths.withoutExtension(main) + SCHEMA_EXTENSION);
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
		return entry == null ? null : documentOf(entry);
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

	function diagnosticsJson(entry:HxonFile, diagnostics:Array<LspHxonDiagnostic>):Array<LspDiagnostic> {
		var ordered = diagnostics.copy();
		ordered.sort((left, right) -> left.start - right.start);
		return [for (diagnostic in ordered)
			new LspDiagnostic(LspProtocol.sourceRange(entry.source, diagnostic.start, diagnostic.end),
			diagnostic.severity, SOURCE, diagnostic.message)];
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
		std.Comparison.sort(paths);
		for (path in paths) {
			var entry = file(path);
			if (entry == null)
				continue;
			var uri = documents.uri(path),
				open = documents.forPath(path),
				items = diagnosticsJson(entry, found.get(path) ?? []),
				fingerprint = LspWire.encode(LspWire.list(items));
			current.set(uri, true);
			if (published.get(uri) == fingerprint)
				continue;
			published.set(uri, fingerprint);
			var version:Null<Int> = open == null ? null : open.version;
			result.push(LspProtocol.notification("textDocument/publishDiagnostics",
				LspWire.publishDiagnostics(uri, items, version)));
		}
		for (uri in [for (uri in published.keys()) uri])
			if (!current.exists(uri)) {
				published.remove(uri);
				result.push(LspProtocol.notification("textDocument/publishDiagnostics",
					LspWire.publishDiagnostics(uri, [])));
			}
		if (PeakProbe.on())
			PeakProbe.mark("lsp-hxon-diagnose-done");
		return result;
	}

	function pull(document:LspDocument):LspJson {
		var path = normalized(document.path), found:Map<String, Array<LspHxonDiagnostic>> = [], entry = file(path);
		for (main in mains(path))
			diagnose(main, found);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-hxon-pull-done");
		var items = entry == null ? [] : diagnosticsJson(entry, found.get(path) ?? []);
		return LspWire.json(out -> {
			out.beginObject().name("kind").string("full");
			LspWire.writeList(out.name("items"), items);
			out.endObject();
		});
	}

	// ---- Navigation ----

	static function offsetOf(document:LspDocument, request:Dynamic):Int
		return LspWire.positionOffset(document, LspWire.position(request)).toInt();

	function definition(document:LspDocument, request:Dynamic):Null<LspJson> {
		var path = normalized(document.path), offset = offsetOf(document, request);
		var found = firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var def = HxonAssist.definitionInDocument(parsed, source, offset, program.main);
			return def == null ? null : LspWire.location({
				uri: documents.uri(def.file),
				range: rangeJson(program, def.file, def.start, def.end)
			});
		});
		if (found != null)
			return found;
		// The directive opens its file even while that file or this one does not parse.
		var entry = file(path);
		if (entry == null)
			return null;
		var imp = HxonAssist.importAtOffset(entry.text, offset, documentOf(entry), scanOf(entry), path);
		if (imp == null)
			return null;
		var target = importedPath(path, imp.target);
		if (file(target) == null)
			return null;
		var start = {line: 0, character: 0};
		return LspWire.location({uri: documents.uri(target), range: {start: start, end: start}});
	}

	function prepareRename(document:LspDocument, request:Dynamic):Null<LspJson> {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var target = HxonAssist.prepareRenameInDocument(parsed, source, offset);
			return target == null ? null : LspWire.renameTarget(LspProtocol.sourceRange(document.snapshot,
				target.range.start, target.range.end), target.id);
		});
	}

	/** Renames the ID under the cursor in every document that has its block, or in none. */
	function rename(document:LspDocument, request:Dynamic):LspJson {
		var path = normalized(document.path),
			offset = offsetOf(document, request),
			typed = LspWire.requiredString(LspWire.required(request, "params"), "newName"),
			name = typed.removePrefix("#"),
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
		var edits:Array<FileEdit> = [], seen:Map<String, Bool> = [];
		if (name == id)
			return LspWire.workspaceEdit(documents, []);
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
		return LspWire.workspaceEdit(documents, edits);
	}

	// ---- Hover ----

	function hover(document:LspDocument, request:Dynamic):Null<LspJson> {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var contract = contractOf(program),
				found = HxonAssist.hoverInDocument(parsed, source, offset, contract == null ? null : contract.schema,
					schemaDocOf(contract), displayPath, program.main);
			return found == null ? null : LspWire.hover(LspWire.markdown(found.doc),
				LspProtocol.sourceRange(document.snapshot, found.range.start, found.range.end));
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
	function completion(document:LspDocument, request:Dynamic):LspJson {
		var path = normalized(document.path),
			offset = offsetOf(document, request),
			current = file(path),
			scan = current != null ? scanOf(current) : HxonAssist.scan(document.source),
			needsDoc = scan.at(offset).place.match(ReferenceField(_)),
			items:Array<LspCompletionItem> = [],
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
				// Clients compare the filter text with what is typed, which has the quote or the "#".
				items.push(new LspCompletionItem(candidate.label,
					completionKindCode(candidate.kind),
					LspWire.textEdit(range, candidate.insertText),
					1,
					candidate.detail,
					'${items.length}'.padStart(4, "0"),
					candidate.insertText,
					candidate.doc));
			}
		}
		return LspWire.completionList(false, items);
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

	// ---- Code actions ----

	static final WRAPPERS:ReadonlyArray<String> = ["Row", "Column", "Box", "Padding"];

	/**
	 * Wraps the block at the cursor in a container, or replaces a container of one block by that block. A schema says where a
	 * container may stand; without one they are offered only in a document that already lays blocks out with them. No action
	 * is offered that would give the document a new diagnostic.
	 */
	function codeActions(document:LspDocument, request:Dynamic):Null<Array<LspJson>> {
		var path = normalized(document.path),
			params:Dynamic = LspWire.required(request, "params"),
			range:Dynamic = DynamicAccess.field(params, "range");
		if (range == null)
			return null;
		var offset = LspWire.positionOffset(document, LspWire.required(range, "start")).toInt(),
			current = file(path),
			result:Array<LspJson> = [];
		if (current == null || isSchema(path))
			return result;
		final entry = current, parsed = documentOf(current);
		if (parsed == null)
			return result;
		var blocks:Array<Block> = [],
			parents:Map<Block, Block> = [];
		function collect(block:Block, parent:Null<Block>):Void {
			// An imported block is its own file's to change.
			if (block.file != parsed.files[0])
				return;
			blocks.push(block);
			if (parent != null)
				parents.set(block, parent);
			for (child in block.children)
				collect(child, block);
		}
		for (root in parsed.roots)
			collect(root, null);
		var target:Null<Block> = null;
		for (block in blocks) {
			var span = block.range();
			// Blocks come outer first, so the last one holding the cursor is the innermost.
			if (offset >= span.start && offset < span.end)
				target = block;
		}
		if (target == null)
			return result;
		var found = contract(path, parsed.roots.length == 0 ? null : parsed.roots[0].kind),
			schema = found == null ? null : found.schema,
			parent = parents.get(target),
			span = target.range(),
			source = entry.source.slice(span.start, span.end),
			lineStart = span.start;
		while (lineStart > 0 && entry.source.slice(lineStart - 1, lineStart) != "\n")
			lineStart--;
		var before = entry.source.slice(lineStart, span.start),
			ownLine = before.trim() == "",
			newline = entry.text.contains("\r\n") ? "\r\n" : "\n",
			step = indentStep(entry.text),
			baseline = diagnosticCount(parsed, schema, path);
		function offer(title:String, replacement:String):Void {
			var text = entry.source.slice(0, span.start) + replacement
				+ entry.source.slice(span.end, entry.source.bytes.length);
			var changed = switch parsed.withSource(text) {
				case Ok(next): next;
				case Err(_): return;
			};
			if (diagnosticCount(changed, schema, path) > baseline)
				return;
			var edits:Array<FileEdit> = [
				{path: path, range: LspProtocol.sourceRange(entry.source, span.start, span.end), newText: replacement}
			];
			result.push(LspWire.codeAction(title, "refactor.rewrite", LspWire.workspaceEdit(documents, edits)));
		}

		for (wrapper in WRAPPERS) {
			var kind = wrapper.toLowerCase(), labels = "";
			if (schema == null) {
				if (!blocks.exists(block -> isWrapper(block.kind)))
					break;
				if (blocks.exists(block -> WRAPPERS.indexOf(block.kind) >= 0))
					kind = wrapper;
			} else {
				var declared = schema.kinds().find(candidate -> candidate.toLowerCase() == kind);
				if (declared == null || parent == null)
					continue;
				var outer = schema.rule(parent.kind), rule = schema.rule(declared);
				if (outer == null || rule == null || !outer.children.contains(declared)
					|| !rule.children.contains(target.kind))
					continue;
				kind = declared;
				for (_ in 0...(rule.labels ?? 0))
					labels += ' "$declared"';
			}
			if (ownLine) {
				var lines = source.split("\n");
				for (index in 1...lines.length)
					if (lines[index].trim() != "")
						lines[index] = step + lines[index];
				offer('Wrap with $wrapper', '$kind$labels {$newline$before$step${lines.join("\n")}$newline$before}');
			} else
				offer('Wrap with $wrapper', '$kind$labels { $source }');
		}

		var child = target.children.length == 1 ? target.children[0] : null;
		if (child == null || child.file != target.file || target.defaults.length > 0
			|| !(isWrapper(target.kind) || target.kind.toLowerCase() == "center"))
			return result;
		if (schema != null) {
			var outer = parent == null ? null : schema.rule(parent.kind);
			if (parent == null ? child.kind != schema.root : outer == null || !outer.children.contains(child.kind))
				return result;
		}
		var inner = child.range(),
			around = entry.source.slice(span.start, inner.start) + entry.source.slice(inner.end, span.end);
		// A comment of the wrapper's would go with it.
		if (around.contains("//") || around.contains("/*"))
			return result;
		var childStart = inner.start;
		while (childStart > 0 && entry.source.slice(childStart - 1, childStart) != "\n")
			childStart--;
		var childIndent = entry.source.slice(childStart, inner.start),
			lines = entry.source.slice(inner.start, inner.end).split("\n");
		if (ownLine && childIndent.trim() == "" && childIndent.startsWith(before))
			for (index in 1...lines.length)
				if (lines[index].startsWith(childIndent))
					lines[index] = before + lines[index].removePrefix(childIndent);
		offer("Remove wrapper", lines.join("\n"));
		return result;
	}

	static function isWrapper(kind:String):Bool {
		var lower = kind.toLowerCase();
		return WRAPPERS.exists(wrapper -> wrapper.toLowerCase() == lower);
	}

	/** The indentation of the first indented line, two spaces in a document with none. */
	static function indentStep(text:String):String {
		for (line in text.split("\n")) {
			var content = line.trim();
			if (content != "" && !line.startsWith(content))
				return line.startsWith("\t") ? "\t" : line.startsWith("    ") ? "    " : "  ";
		}
		return "  ";
	}

	static function diagnosticCount(document:Document, schema:Null<Schema>, path:String):Int {
		var count = 0;
		for (_ in HxonAssist.diagnoseDocument(document, schema, null, false, path))
			count++;
		return count;
	}

	// ---- Formatting ----

	/** The canonical layout, as an edit of the lines that change. A document that does not parse stays: its diagnostic says why. */
	function formatting(document:LspDocument):Array<LspJson> {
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
		var edit = LspWire.textEdit(LspProtocol.sourceRange(document.snapshot, from, to), text);
		return [LspWire.json(out -> LspWire.writeTextEdit(out, edit))];
	}

	/** The UTF-8 bytes of the first `count` lines, each but the last of all with its end. */
	static function byteLength(lines:Array<String>, count:Int):Int {
		var length = 0;
		for (index in 0...count)
			length += Bytes.ofString(lines[index]).length + (index + 1 < lines.length ? 1 : 0);
		return length;
	}
}
