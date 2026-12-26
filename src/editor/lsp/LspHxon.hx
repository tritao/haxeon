package editor.lsp;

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
import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.Problem;
import std.document.SourceFile as HxonSource;
import std.document.SourceRange;
import std.document.StructureEdit;
import std.expression.Context;
import std.schema.FieldProvenance;
import std.schema.HxonPath;
import std.schema.Schema;
import std.schema.StructSchema;
import sys.FileSystem;
import sys.io.File;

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

private typedef HxonDiagnostic = {
	final start:Int;
	final end:Int;
	final severity:Int;
	final message:String;
}

/** The `#id` under the cursor, as a value or in a block's header. */
private typedef HxonIdentity = {
	final id:String;
	final range:SourceRange;
}

/** The `#id.field` path under the cursor when the cursor is on the field segment(s) after `#id.`. */
private typedef HxonReferencePath = {
	final id:String;
	final field:String;
	final fieldRange:SourceRange;
	final fullRange:SourceRange;
}

/**
 * HXON documents in the language server. Nothing here asks a compiler: a `.hxon` file is parsed with the files it imports, open
 * ones as the editor holds them, and checked against the schema whose root is the document's.
 *
 * The files of a workspace import one another, so a file is read as part of each document it belongs to (`programs`): a catalog on
 * its own has neither the references to its blocks nor a root to check.
 */
@:allow(editor.lsp)
class LspHxon {
	static inline final EXTENSION = ".hxon";
	static inline final SCHEMA_EXTENSION = ".schema.hxon";

	/** Directories a workspace is searched through before giving up on the rest of it. */
	static inline final DIRECTORY_LIMIT = 20000;

	/** Fields a hover on a reference shows of its block. */
	static inline final SUMMARY_FIELDS = 8;

	/** What the client is told of a document that is wrong. */
	static inline final SOURCE = "hxon";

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
			scan = new HxonScan(source.bytes);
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
			entry.scan = cached = new HxonScan(entry.source.bytes);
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
					declaredSchemas(path, into);
				else if (deep && !StringTools.startsWith(name, ".") && name != "node_modules" && name != "build"
					&& name != "out"
					&& (try FileSystem.isDirectory(path) catch (_:haxe.Exception) false))
					queue.push(path);
			}
		}
	}

	/** The schemas the manifest at `path` generates code from, wherever they are. */
	static function declaredSchemas(path:String, into:HxonCatalog):Void {
		try {
			var text = File.getContent(path);
			if (text.indexOf("hxon-schema") < 0)
				return;
			for (generator in PackageManifest.parse(path, text).generators)
				if (generator.kind == "hxon-schema") {
					var input = Path.isAbsolute(generator.input) ? Paths.normalize(generator.input)
						: importedPath(path, generator.input);
					into.paths.set(Paths.key(input), input);
					into.declared.set(Paths.key(input), true);
				}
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

	static function blocks(document:Document):Array<Block> {
		var all = document.roots.copy(), next = 0;
		while (next < all.length)
			for (child in all[next++].children)
				all.push(child);
		return all;
	}

	/** Every `defaults KIND { }` of `document`. */
	static function defaultBlocks(document:Document):Array<Block> {
		var all:Array<Block> = [];
		for (source in document.files)
			for (rule in source.defaultBlocks())
				all.push(rule);
		for (block in blocks(document))
			for (rule in block.defaults)
				all.push(rule);
		return all;
	}

	function rangeJson(program:HxonProgram, range:SourceRange):Dynamic {
		var path = pathOf(program, range.file), entry = file(path);
		return LspProtocol.sourceRange(entry != null && entry.text == range.file.text ? entry.source
			: new SourceFile(path, range.file.text), range.start, range.end);
	}

	/** `path:line:column` for a person, below the workspace folder that holds it. */
	function place(program:HxonProgram, range:SourceRange):String {
		var path = pathOf(program, range.file), at = range.from();
		for (folder in project.folders())
			if (path != folder && Paths.keyContains(Paths.key(folder), Paths.key(path))) {
				path = path.substr(StringTools.endsWith(folder, "/") ? folder.length : folder.length + 1);
				break;
			}
		return '$path:${at.line}:${at.column}';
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

	/** The default a schema gives a field, as it is written there. */
	function defaultText(contract:HxonContract, kind:String, name:String):Null<String> {
		var path = contract.path,
			entry = path == null ? null : file(path),
			document = entry == null ? null : entry.document;
		if (document != null)
			for (rule in document.roots[0].children)
				if (rule.labels.contains(kind))
					for (field in rule.children)
						if (field.labels.contains(name)) {
							var value = field.field("default");
							if (value != null)
								return value.text();
						}
		var fallback = contract.schema.fieldRule(kind, name)?.fallback;
		return fallback == null ? null : StructSchema.formatExpression(fallback);
	}

	static function fieldBounds(rule:Schema.FieldRule):{
		min:Null<Float>,
		max:Null<Float>,
		minUnit:Null<String>,
		maxUnit:Null<String>
	} {
		var range = rule.range;
		return {
			min: range != null ? range.min : rule.min,
			max: range != null ? range.max : rule.max,
			minUnit: range != null ? range.canonicalUnit : rule.minUnit,
			maxUnit: range != null ? range.canonicalUnit : rule.maxUnit
		};
	}

	static function formatBound(n:Float, unit:Null<String>):String {
		var text = n == 0.0 ? "0" : (Math.floor(n) == n && n >= -2147483648.0 && n <= 2147483647.0
			? Std.string(Std.int(n)) : Std.string(n));
		return unit == null || unit == "" ? text : text + unit;
	}

	static function fieldDetail(field:Schema.FieldRule):String {
		var detail = field.type,
			bounds = fieldBounds(field),
			min = bounds.min,
			max = bounds.max;
		if (min != null && max != null)
			detail += ' [${formatBound(min, bounds.minUnit)}..${formatBound(max, bounds.maxUnit)}]';
		else if (min != null)
			detail += ' [>= ${formatBound(min, bounds.minUnit)}]';
		else if (max != null)
			detail += ' [<= ${formatBound(max, bounds.maxUnit)}]';
		if (field.required)
			detail += ", required";
		return detail;
	}

	/** What `contract` says of a field: its type, values, bounds, default and description, as Markdown. */
	function ruleText(contract:Null<HxonContract>, kind:String, name:String):Null<String> {
		var rule = contract == null ? null : contract.schema.fieldRule(kind, name);
		if (contract == null || rule == null)
			return null;
		var line = '`${rule.type}`',
			values = rule.values,
			bounds = fieldBounds(rule),
			min = bounds.min,
			max = bounds.max,
			value = defaultText(contract, kind, name);
		if (rule.required)
			line += ", required";
		if (values != null)
			line += ", one of " + [for (value in values) '`${haxe.Json.stringify(value)}`'].join(", ");
		if (min != null)
			line += ', min `${formatBound(min, bounds.minUnit)}`';
		if (max != null)
			line += ', max `${formatBound(max, bounds.maxUnit)}`';
		if (value != null)
			line += ', default `${oneLine(value)}`';
		return rule.description == null ? line : line + "\n\n" + rule.description;
	}

	// ---- Diagnostics ----

	/** What is wrong with the document `main`, by the file it is in. */
	function diagnose(main:String, into:Map<String, Array<HxonDiagnostic>>):Void {
		var program = program(main), document = program.document;
		function report(problem:Problem, severity:Int):Void {
			var path = problem.file == null ? main : pathOf(program, problem.file), all = into.get(path);
			if (all == null)
				into.set(path, all = []);
			// A file two documents share has its own mistakes once.
			if (!all.exists(other -> other.start == problem.offset && other.message == problem.message))
				all.push({
					start: problem.offset,
					end: problem.offset + problem.length,
					severity: severity,
					message: problem.message
				});
		}
		if (program.problem != null)
			report(program.problem, 1);
		if (document == null)
			return;
		var contract = contractOf(program);
		if (contract != null && contract.whole) {
			var problems = contract.path == null ? Schema.diagnoseSchema(document)
				: contract.schema.diagnose(document, new Context(), HxonPath.blockPath);
			for (problem in problems)
				report(problem, 1);
			return;
		}
		// Without a contract a document may be a part of one outside the workspace, which has the block.
		for (reference in document.references)
			if (document.byId(reference.id) == null)
				report(new Problem(reference.start, 'No block has the ID #${reference.id}',
					length: reference.end - reference.start, file: reference.file), 2);
	}

	function diagnosticsJson(entry:HxonFile, diagnostics:Array<HxonDiagnostic>):Array<Dynamic> {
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
		var found:Map<String, Array<HxonDiagnostic>> = [],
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
		var path = normalized(document.path), found:Map<String, Array<HxonDiagnostic>> = [], entry = file(path);
		for (main in mains(path))
			diagnose(main, found);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-hxon-pull-done");
		return {kind: "full", items: entry == null ? [] : diagnosticsJson(entry, found.get(path) ?? [])};
	}

	// ---- Navigation ----

	static function offsetOf(document:LspDocument, request:Dynamic):Int
		return LspProtocol.positionOffset(document, LspProtocol.position(request)).toInt();

	/** Whether the cursor is on or right after what `start` to `end` holds, as an editor counts it. */
	static inline function touches(offset:Int, start:Int, end:Int):Bool
		return start <= offset && offset <= end;

	static function identityAt(document:Document, source:HxonSource, offset:Int):Null<HxonIdentity> {
		var used = document.references.find(reference -> reference.file == source
			&& touches(offset, reference.start, reference.end));
		if (used != null)
			return {id: used.id, range: new SourceRange(source, used.start, used.end)};
		for (block in blocks(document)) {
			var id = block.id, range = block.idRange();
			if (id != null && range != null && block.file == source && touches(offset, range.start, range.end))
				return {id: id, range: range};
		}
		return null;
	}

	static function referencePathAt(document:Document, source:HxonSource, offset:Int):Null<HxonReferencePath> {
		if (document.references.length == 0)
			return null;
		var bytes = Bytes.ofString(source.text), length = bytes.length;
		for (reference in document.references) {
			if (reference.file != source)
				continue;
			var at = reference.end;
			while (at < length && bytes.get(at) <= 32)
				at++;
			if (at >= length || bytes.get(at) != ".".code)
				continue;
			at++;
			while (at < length && bytes.get(at) <= 32)
				at++;
			var fieldStart = at;
			while (at < length && HxonScan.wordCharacter(bytes.get(at)))
				at++;
			if (at == fieldStart)
				continue;
			var fieldEnd = at;
			var pathEnd = fieldEnd;
			while (true) {
				var next = pathEnd;
				while (next < length && bytes.get(next) <= 32)
					next++;
				if (next >= length || bytes.get(next) != ".".code)
					break;
				next++;
				while (next < length && bytes.get(next) <= 32)
					next++;
				var segStart = next;
				while (next < length && HxonScan.wordCharacter(bytes.get(next)))
					next++;
				if (next == segStart)
					break;
				pathEnd = next;
			}
			if (touches(offset, fieldStart, pathEnd))
				return {
					id: reference.id,
					field: bytes.getString(fieldStart, fieldEnd - fieldStart),
					fieldRange: new SourceRange(source, fieldStart, fieldEnd),
					fullRange: new SourceRange(source, reference.start, pathEnd)
				};
		}
		return null;
	}

	function definition(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		var found = firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var identity = identityAt(parsed, source, offset),
				target = identity == null ? null : parsed.byId(identity.id),
				range = target == null ? null : target.idRange();
			if (range != null)
				return ({
					uri: documents.uri(pathOf(program, range.file)),
					range: rangeJson(program, range)
				}:Dynamic);
			var refPath = referencePathAt(parsed, source, offset);
			if (refPath == null)
				return null;
			var owner = parsed.byId(refPath.id);
			if (owner == null)
				return null;
			var ownField = owner.field(refPath.field),
				sharedField = ownField == null ? owner.inherited(refPath.field) : null,
				targetRange:Null<SourceRange> = ownField != null ? ownField.range()
					: (sharedField != null ? sharedField.range() : owner.idRange());
			return targetRange == null ? null : ({
				uri: documents.uri(pathOf(program, targetRange.file)),
				range: rangeJson(program, targetRange)
			}:Dynamic);
		});
		if (found != null)
			return found;
		// The directive opens its file even while that file or this one does not parse.
		var entry = file(path);
		if (entry == null)
			return null;
		var own = entry.document;
		if (own != null) {
			for (directive in own.imports)
				if (touches(offset, directive.start, directive.end)) {
					var target = importedPath(path, directive.target);
					if (file(target) == null)
						return null;
					var start = {line: 0, character: 0};
					return {uri: documents.uri(target), range: {start: start, end: start}};
				}
		} else {
			for (directive in scanOf(entry).imports)
				if (touches(offset, directive.start, directive.end)) {
					var target = importedPath(path, directive.target);
					if (file(target) == null)
						return null;
					var start = {line: 0, character: 0};
					return {uri: documents.uri(target), range: {start: start, end: start}};
				}
		}
		return null;
	}

	function prepareRename(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var identity = identityAt(parsed, source, offset);
			return identity != null && parsed.byId(identity.id) != null ? ({
				range: LspProtocol.sourceRange(document.snapshot, identity.range.start + 1, identity.range.end),
				placeholder: identity.id
			}:Dynamic) : null;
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
				var identity = identityAt(parsed, source, offset),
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
			var target = parsed.byId(id);
			if (target == null)
				continue;
			var renamed = switch parsed.restructure([StructureEdit.Identify(target, name)], HxonPath.blockPath) {
				case Ok(next): next;
				case Err(problem): throw new LspRequestError(-32803,
					'Cannot rename #$id to #$name: ${problem.message}');
			};
			for (index in 0...parsed.files.length) {
				var before = parsed.files[index], beforePath = pathOf(program, before);
				for (edit in wordEdits(before.text, renamed.files[index].text)) {
					var key = Paths.key(beforePath) + ":" + edit.start;
					if (seen.exists(key))
						continue;
					seen.set(key, true);
					edits.push({
						path: beforePath,
						range: rangeJson(program, new SourceRange(before, edit.start, edit.end)),
						newText: edit.text
					});
				}
			}
		}
		return protocol.features.workspaceEditJson(protocol, edits);
	}

	/** The words of `before` that `after`, the same text but for some of its words, has others for. */
	static function wordEdits(before:String, after:String):Array<{start:Int, end:Int, text:String}> {
		var old = Bytes.ofString(before), next = Bytes.ofString(after), result = [], left = 0, right = 0;
		while (left < old.length || right < next.length) {
			if (left < old.length && right < next.length && old.get(left) == next.get(right)) {
				left++;
				right++;
				continue;
			}
			var shared = 0;
			while (shared < left && HxonScan.idCharacter(old.get(left - shared - 1)))
				shared++;
			var start = left - shared, from = right - shared;
			while (left < old.length && HxonScan.idCharacter(old.get(left)))
				left++;
			while (right < next.length && HxonScan.idCharacter(next.get(right)))
				right++;
			result.push({start: start, end: left, text: next.getString(from, right - from)});
		}
		return result;
	}

	// ---- Hover ----

	function hover(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path), offset = offsetOf(document, request);
		return firstProgram(path, (program, source) -> {
			var parsed = program.document;
			if (parsed == null)
				return null;
			var identity = identityAt(parsed, source, offset);
			if (identity != null) {
				var target = parsed.byId(identity.id);
				if (target != null)
					return hoverJson(program, identity.range, summary(program, target));
				return null;
			}
			var contract = contractOf(program);
			var refPath = referencePathAt(parsed, source, offset);
			if (refPath != null) {
				var target = parsed.byId(refPath.id);
				if (target == null)
					return null;
				var own = target.field(refPath.field);
				if (own != null)
					return hoverJson(program, refPath.fullRange, fieldText(contract, target.kind, own) + "\n\n"
						+ origin(program, contract, target, own));
				var shared = target.inherited(refPath.field);
				if (shared != null) {
					var rule = ruleText(contract, target.kind, refPath.field);
					return hoverJson(program, refPath.fullRange, code('${refPath.field} = ${oneLine(shared.text())}')
						+ (rule == null ? "" : "\n\n" + rule)
						+ '\n\nInherited from `defaults ${target.kind}` at ${place(program, shared.range())}.');
				}
				var rule = ruleText(contract, target.kind, refPath.field);
				if (rule != null)
					return hoverJson(program, refPath.fullRange,
						code('#${refPath.id}.${refPath.field}') + "\n\n" + rule
						+ '\n\nFrom `${header(target)}` at ${place(program, target.range())}.');
				return null;
			}
			for (rule in defaultBlocks(parsed)) {
				var field = rule.file == source ? fieldAt(rule, offset) : null;
				if (field != null)
					return hoverJson(program, field.range(), fieldText(contract, rule.kind, field)
						+ '\n\nThe default of every `${rule.kind}` around it that does not set its own.');
			}
			for (block in blocks(parsed)) {
				if (block.file != source)
					continue;
				var field = fieldAt(block, offset);
				if (field != null)
					return hoverJson(program, field.range(), fieldText(contract, block.kind, field) + "\n\n"
						+ origin(program, contract, block, field));
				var kindEnd = block.start + block.kind.length;
				if (touches(offset, block.start, kindEnd))
					return hoverJson(program, new SourceRange(source, block.start, kindEnd),
						effective(program, contract, block));
			}
			return null;
		});
	}

	function hoverJson(program:HxonProgram, range:SourceRange, text:String):Dynamic
		return {contents: {kind: "markdown", value: text}, range: rangeJson(program, range)};

	static function fieldAt(block:Block, offset:Int):Null<Field>
		return block.fields.find(field -> {
			var range = field.range();
			return touches(offset, range.start, range.end);
		});

	static function oneLine(text:String):String {
		var flat = ~/\s+/g.replace(text, " ");
		return flat.length > 80 ? flat.substr(0, 79) + "…" : flat;
	}

	static function code(text:String):String
		return "```hxon\n" + text + "\n```";

	static function header(block:Block):String
		return block.kind + [for (label in block.labels) " " + haxe.Json.stringify(label)].join("")
			+ (block.id == null ? "" : ' #${block.id}');

	/** A block a reference names: its header and first fields, and where it is. */
	function summary(program:HxonProgram, block:Block):String {
		var lines = [for (field in block.fields.slice(0, SUMMARY_FIELDS)) '  ${field.name} = ${oneLine(field.text())}'];
		if (block.fields.length > SUMMARY_FIELDS)
			lines.push("  …");
		return code(lines.length == 0 ? header(block) + " { }" : header(block) + " {\n" + lines.join("\n") + "\n}")
			+ "\n\n" + place(program, block.range());
	}

	function fieldText(contract:Null<HxonContract>, kind:String, field:Field):String {
		var rule = ruleText(contract, kind, field.name);
		return code('${field.name} = ${oneLine(field.text())}') + (rule == null ? "" : "\n\n" + rule);
	}

	/** Where a field a block sets has its value from, and what it would be without it. */
	function origin(program:HxonProgram, contract:Null<HxonContract>, block:Block, field:Field):String {
		var text = "Set at " + place(program, field.range()),
			shared = block.inherited(field.name),
			fallback = contract == null ? null : defaultText(contract, block.kind, field.name);
		if (shared != null)
			text += ', over `${oneLine(shared.text())}` from `defaults ${block.kind}` at ' + place(program,
				shared.range());
		else if (fallback != null)
			text += ', over the schema default `${oneLine(fallback)}`';
		return text + ".";
	}

	/** Every field a block has under its contract, with where each value comes from. */
	function effective(program:HxonProgram, contract:Null<HxonContract>, block:Block):String {
		var lines:Array<String> = [],
			rule = contract == null ? null : contract.schema.rule(block.kind),
			names = rule == null ? [for (field in block.fields) field.name] : [for (name in rule.fields.keys()) name];
		for (name in names) {
			var own = block.field(name),
				found:Null<FieldProvenance> = contract == null
					? (own == null ? null : Explicit(own)) : contract.schema.fieldProvenance(block, name);
			switch found {
				case Explicit(field):
					lines.push('- `$name = ${oneLine(field.text())}`, set at ${place(program, field.range())}');
				case Inherited(field, scope):
					lines.push('- `$name = ${oneLine(field.text())}`, `defaults ${scope.kind}` at '
						+ place(program, field.range()));
				case Contextual(_) | SchemaDefault(_):
					var value = contract == null ? null : defaultText(contract, block.kind, name);
					lines.push(value == null
						? '- `$name`, schema default' : '- `$name = ${oneLine(value)}`, schema default');
				case null:
					if (contract != null && contract.schema.fieldRule(block.kind, name)?.required == true)
						lines.push('- `$name` is missing');
			}
		}
		return code(header(block)) + (lines.length == 0 ? "" : "\n\n" + lines.join("\n"));
	}

	// ---- Completion ----

	/** Offers what the schema allows at the cursor. The document need not parse, as it seldom does while one is typed. */
	function completion(document:LspDocument, request:Dynamic):Dynamic {
		var path = normalized(document.path),
			offset = offsetOf(document, request),
			current = file(path),
			scan = current != null ? scanOf(current) : new HxonScan(document.snapshot.bytes),
			cursor = scan.at(offset),
			token = cursor.token,
			start = token == null ? offset : token.start,
			range = LspProtocol.sourceRange(document.snapshot, start, token == null ? offset : token.end),
			items:Array<Dynamic> = [],
			offered:Map<String, Bool> = [],
			roots = mains(path);
		function offer(label:String, kind:Int, text:String, ?detail:String, ?documentation:String):Void {
			if (offered.exists(label))
				return;
			offered.set(label, true);
			var item:Dynamic = {
				label: label,
				kind: kind,
				// Clients compare with what is typed, which has the quote or the "#".
				filterText: text,
				sortText: StringTools.lpad(Std.string(items.length), "0", 4),
				insertTextFormat: 1,
				textEdit: {range: range, newText: text}
			};
			if (detail != null)
				Reflect.setField(item, "detail", detail);
			if (documentation != null)
				Reflect.setField(item, "documentation", {kind: "markdown", value: documentation});
			items.push(item);
		}
		for (main in roots) {
			var entry = file(main),
				kinds = entry == null ? [] : scanOf(entry).roots,
				contract = contract(main, kinds.length == 0 ? null : kinds[0]),
				schema = contract == null ? null : contract.schema;
			switch cursor.place {
				case Item(frame) if (frame.kind == null):
					if (isSchema(main))
						offer("schema", BLOCK_ITEM, "schema");
					else if (!Paths.equals(main, path)) {
						if (schema != null)
							for (kind in schema.kinds())
								offer(kind, BLOCK_ITEM, kind);
					} else
						for (candidate in schemas(main)) {
							var declared = candidate.schema;
							if (declared != null)
								offer(declared.root, BLOCK_ITEM, declared.root);
						}
				case Item(frame):
					var kind = frame.kind, rule = schema == null || kind == null ? null : schema.rule(kind);
					if (rule == null || kind == null)
						continue;
					for (name => field in rule.fields)
						if (!frame.fields.contains(name))
							offer(name, FIELD_ITEM, cursor.assigned ? name : name + " = ", fieldDetail(field),
								ruleText(contract, kind, name));
					if (!frame.defaults)
						for (child in rule.children)
							offer(child, BLOCK_ITEM, child);
				case Defaults:
					if (schema != null)
						for (kind in schema.kinds())
							offer(kind, BLOCK_ITEM, kind);
				case Value(kind, name):
					var rule = schema == null || kind == null || name == null ? null : schema.fieldRule(kind, name),
						target = rule == null ? null : Schema.referenceKind(rule.type),
						values = rule == null ? null : rule.values;
					var quoted = token != null && token.type == Text;
					if (values != null)
						for (value in values)
							offer(value, VALUE_ITEM, haxe.Json.stringify(value));
					else if (rule != null && Schema.elementType(rule.type) == "Bool" && !quoted) {
						offer("true", VALUE_ITEM, "true");
						offer("false", VALUE_ITEM, "false");
					}
					if (!quoted && (target != null || token != null && token.type == Identity))
						for (member in parts(main))
							for (block in scanOf(member).headers)
								if (block.id != null && (target == null || target == "" || block.kind == target))
									offer("#" + block.id, REFERENCE_ITEM, "#" + block.id,
										block.label == null ? block.kind : block.kind + " " + block.label,
										Path.withoutDirectory(member.path));
				case ReferenceField(id):
					var kind:Null<String> = null, members = parts(main);
					for (member in members) {
						for (block in scanOf(member).headers)
							if (block.id == id) {
								kind = block.kind;
								break;
							}
						if (kind != null)
							break;
					}
					if (kind != null && schema != null) {
						var rule = schema.rule(kind);
						if (rule != null)
							for (name => field in rule.fields)
								offer(name, FIELD_ITEM, name, fieldDetail(field), ruleText(contract, kind, name));
					}
					var parsed = program(main).document,
						target = parsed == null ? null : parsed.byId(id);
					if (target != null)
						for (field in target.fields)
							offer(field.name, FIELD_ITEM, field.name, null,
								ruleText(contract, target.kind, field.name));
					else
						for (member in members) {
							var authored = scanOf(member).blockFields.get(id);
							if (authored == null)
								continue;
							for (name in authored)
								offer(name, FIELD_ITEM, name, null,
									kind == null ? null : ruleText(contract, kind, name));
						}
				case Nowhere:
			}
		}
		return {isIncomplete: false, items: items};
	}

	// CompletionItemKind's Field, Class, Reference and EnumMember.
	static inline final FIELD_ITEM = 5;
	static inline final BLOCK_ITEM = 7;
	static inline final REFERENCE_ITEM = 18;
	static inline final VALUE_ITEM = 20;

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

private enum HxonTokenType {
	Word;
	Number;
	Text;
	Identity;
	Mark;
}

private typedef HxonToken = {
	final type:HxonTokenType;
	final start:Int;
	final end:Int;
	final text:String;
}

/** A block, record or bracket open at a place in a document. */
private class HxonFrame {
	/** The block's kind, null for the file itself, a record or a bracket. */
	public final kind:Null<String>;
	public final id:Null<String>;
	public final defaults:Bool;

	/** What opened a record or bracket, empty for a block or the file. */
	public final bracket:String;

	/** The fields the whole block sets, before and after the cursor. */
	public final fields:Array<String> = [];

	/** The field whose value was read last. */
	public var field:Null<String> = null;

	/** Whether the kind of a nested block was read, but not its braces. */
	public var header = false;

	public function new(kind:Null<String>, defaults:Bool, bracket:String, ?id:Null<String>) {
		this.kind = kind;
		this.id = id;
		this.defaults = defaults;
		this.bracket = bracket;
	}
}

private enum HxonPlace {
	/** Where a field or block of `frame` starts. */
	Item(frame:HxonFrame);
	/** After `defaults`. */
	Defaults;
	/** Where a value starts, of the field `name` of a `kind` when it is that field's own or an element of its list. */
	Value(kind:Null<String>, name:Null<String>);
	/** After `#id.` in an expression, completing fields of the referenced block. */
	ReferenceField(id:String);
	Nowhere;
}

private typedef HxonCursor = {
	final place:HxonPlace;

	/** The word, string or ID being typed, which a completion replaces. */
	final token:Null<HxonToken>;

	/** Whether a "=" follows. */
	final assigned:Bool;
}

/**
 * The tokens of a text that need not be a document: what is being typed seldom is one. It finds the blocks and where a cursor is
 * among them, and judges nothing: `std.document` does.
 */
private class HxonScan {
	final bytes:Bytes;
	final tokens:Array<HxonToken> = [];
	final comments:Array<{start:Int, end:Int}> = [];

	/** The kinds of the blocks at the top level. */
	public final roots:Array<String> = [];

	public final headers:Array<{kind:String, label:Null<String>, id:Null<String>}> = [];

	/** `import "..."` directives scanned directly from tokens, even while the file does not parse. */
	public final imports:Array<{target:String, start:Int, end:Int}> = [];

	/** Field names authored inside blocks with an `#id`, keyed by block ID. */
	public final blockFields:Map<String, Array<String>> = [];

	public function new(bytes:Bytes) {
		this.bytes = bytes;
		tokenize();
		walk(-1);
	}

	/** Whether `code` may be in an ID, and so in any word. */
	public static function idCharacter(code:Int):Bool
		return wordCharacter(code) || code == "-".code;

	public static function wordCharacter(code:Int):Bool
		return code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code || digit(code)
			|| code == "_".code;

	static function digit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	function tokenize():Void {
		var at = 0, length = bytes.length;
		function peek(offset:Int):Int
			return offset < length ? bytes.get(offset) : -1;
		while (at < length) {
			var start = at, code = bytes.get(at++), type = Mark;
			if (code <= 32)
				continue;
			if (code == "/".code && peek(at) == "/".code) {
				while (at < length && bytes.get(at) != "\n".code)
					at++;
				comments.push({start: start, end: at});
				continue;
			}
			if (code == "/".code && peek(at) == "*".code) {
				at++;
				while (at < length && !(bytes.get(at) == "*".code && peek(at + 1) == "/".code))
					at++;
				var closed = at < length;
				at = closed ? at + 2 : length;
				// The cursor after the "*/" is outside, but at the end of an open comment still in it.
				comments.push({start: start, end: closed ? at - 1 : at});
				continue;
			}
			if (code == "\"".code) {
				type = Text;
				// An open string ends with its line, so that it does not swallow the rest of the document.
				while (at < length && bytes.get(at) != "\n".code && bytes.get(at) != "\r".code) {
					var next = bytes.get(at++);
					if (next == "\\".code && at < length && bytes.get(at) != "\n".code)
						at++;
					else if (next == "\"".code)
						break;
				}
			} else if (code == "#".code) {
				type = Identity;
				while (at < length && idCharacter(bytes.get(at)))
					at++;
			} else if (wordCharacter(code)) {
				type = digit(code) ? Number : Word;
				while (at < length && wordCharacter(bytes.get(at)))
					at++;
			} else if (peek(at) == "=".code
				&& (code == "=".code || code == "!".code || code == "<".code || code == ">".code)
				|| (code == "&".code || code == "|".code) && peek(at) == code)
				at++;
			tokens.push({type: type, start: start, end: at, text: bytes.getString(start, at - start)});
		}
	}

	function mark(index:Int, text:String):Bool
		return index >= 0 && index < tokens.length && tokens[index].type == Mark && tokens[index].text == text;

	/** Whether the token before `index` needs a value after it. */
	function operand(index:Int):Bool {
		if (index == 0)
			return false;
		var before = tokens[index - 1];
		return before.type == Word ? before.text == "else" : before.type == Mark && switch before.text {
			case "{" | "}" | ")" | "]": false;
			default: true;
		}
	}

	/** Where the cursor at `offset` is. */
	public function at(offset:Int):HxonCursor {
		var index = 0;
		while (index < tokens.length && tokens[index].end < offset)
			index++;
		var under = index < tokens.length ? tokens[index] : null,
			token = under != null && under.start < offset && under.type != Mark ? under : null;
		if (token == null && under != null && under.start < offset)
			index++;
		var cursor:HxonPlace = Nowhere;
		// Right after a whole string, a number or in a comment there is nothing to complete.
		var idle = comments.exists(comment -> comment.start < offset && offset <= comment.end)
			|| token != null
			&& (token.type == Number || token.type == Text && token.end == offset && token.end - token.start > 1
			&& StringTools.endsWith(token.text, "\""));
		if (!idle)
			cursor = place(index, walk(index), token);
		return {place: cursor, token: idle ? null : token, assigned: mark(token == null ? index : index + 1, "=")};
	}

	function place(index:Int, stack:Array<HxonFrame>, token:Null<HxonToken>):HxonPlace {
		var top = stack[stack.length - 1], value = operand(index), typed = token == null ? null : token.type;
		if (!top.header && typed != Text && typed != Identity && mark(index - 1, ".") && index >= 2
			&& tokens[index - 2].type == Identity)
			return ReferenceField(tokens[index - 2].text.substr(1));
		if (top.bracket != "") {
			if (!value && !mark(index - 1, "[") && !mark(index - 1, "("))
				return Nowhere;
			// In a list of lists still the field's; in a call, condition or record not.
			var depth = stack.length - 1;
			while (stack[depth].bracket == "[")
				depth--;
			var owner = stack[depth];
			if (top.bracket == "{" && mark(index - 1, ","))
				return Nowhere;
			return owner.bracket == "" ? Value(owner.kind, owner.field) : Value(null, null);
		}
		if (value) {
			var own = mark(index - 1, "=") || index > 0 && tokens[index - 1].text == "else";
			return own ? Value(top.kind, top.field) : Value(null, null);
		}
		if (top.header)
			return index > 0 && tokens[index - 1].text == "defaults" && typed != Text
				&& typed != Identity ? Defaults : Nowhere;
		return typed == Text || typed == Identity ? Nowhere : Item(top);
	}

	static function decodeString(literal:String):Null<String> {
		if (literal.length < 2 || !StringTools.startsWith(literal, "\"") || !StringTools.endsWith(literal, "\""))
			return null;
		var parsed:Dynamic = try haxe.Json.parse(literal) catch (_:haxe.Exception) null;
		return (parsed is String) ? cast parsed : null;
	}

	/** Reads every token and returns what was open before the one at `stop`. The first walk (`stop` -1) also finds the blocks. */
	function walk(stop:Int):Array<HxonFrame> {
		var stack = [new HxonFrame(null, false, "")], found = stack;
		for (index in 0...tokens.length) {
			if (index == stop)
				found = stack.copy();
			// The names of fields after the cursor belong to frames that `found` shares, but not whether one is in a header.
			var token = tokens[index], top = stack[stack.length - 1], after = stop >= 0 && index >= stop;
			switch token.type {
				case Word if (top.bracket == "" && !after):
					if (stop < 0 && token.text == "import" && !operand(index) && index + 1 < tokens.length
						&& tokens[index + 1].type == Text) {
						var nextToken = index + 2 < tokens.length ? tokens[index + 2] : null;
						if (nextToken == null || (nextToken.type != Text && nextToken.type != Identity
							&& !(nextToken.type == Mark && nextToken.text == "{"))) {
							var target = decodeString(tokens[index + 1].text);
							if (target != null && target != "")
								imports.push({target: target, start: token.start, end: tokens[index + 1].end});
						}
					}
					top.header = token.text != "else" && !operand(index);
				case Mark:
					switch token.text {
						case "{":
							var block = opened(index, top);
							if (!after)
								top.header = false;
							if (block != null && stop < 0) {
								headers.push({kind: block.kind, label: block.label, id: block.id});
								if (stack.length == 1)
									roots.push(block.kind);
							}
							stack.push(block == null ? new HxonFrame(null, false, "{")
								: new HxonFrame(block.kind, block.defaults, "", block.id));
						case "[" | "(":
							stack.push(new HxonFrame(null, false, token.text));
						case "]" | ")":
							if (top.bracket == "[" || top.bracket == "(")
								stack.pop();
						case "}":
							while (stack.length > 1
								&& (stack[stack.length - 1].bracket == "[" || stack[stack.length - 1].bracket == "("))
								stack.pop();
							if (stack.length > 1)
								stack.pop();
						case "=" if (top.bracket == "" && index > 0 && tokens[index - 1].type == Word):
							var name = tokens[index - 1].text;
							top.fields.push(name);
							if (stop < 0 && top.id != null) {
								var list = blockFields.get(top.id);
								if (list == null)
									blockFields.set(top.id, list = []);
								if (!list.contains(name))
									list.push(name);
							}
							if (!after) {
								top.field = name;
								top.header = false;
							}
						default:
					}
				default:
			}
		}
		if (stop >= tokens.length)
			found = stack;
		return found;
	}

	/** The block whose brace is at `index`, null when it opens a record. */
	function opened(index:Int, top:HxonFrame):Null<{kind:String, label:Null<String>, id:Null<String>, defaults:Bool}> {
		if (top.bracket != "")
			return null;
		var at = index - 1, id:Null<String> = null, label:Null<String> = null;
		if (at >= 0 && tokens[at].type == Identity)
			id = tokens[at--].text.substr(1);
		while (at >= 0 && tokens[at].type == Text)
			label = tokens[at--].text;
		if (at < 0 || tokens[at].type != Word || tokens[at].text == "else" || operand(at))
			return null;
		return {
			kind: tokens[at].text,
			label: label,
			id: id,
			defaults: at == index - 1 && at > 0 && tokens[at - 1].text == "defaults" && !operand(at - 1)
		};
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
