import LspTestSupport.request;
import LspTestSupport.watchedFileMessage;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import editor.lsp.DesktopLspHostExtensions;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.DynamicAccess;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.thread.Mutex;
import std.time.Clock;
import workspace.FileUri;

/**
 * HXON documents in the language server: diagnostics, definitions, renames, hovers, completion and formatting, in a workspace of a
 * house that imports a catalog, its schema, and a second house with the same catalog. A place in a text is written `|`.
 */
class LspHxonMain {
	static final HOUSE = 'import "catalog/walls.hxon"\n\nBuilding "Casa é" {\n  defaults space { height = 2600mm }\n'
		+ '  pipe "Main" #main { system = "power" through = #north-wall }\n  space "Hall" #hall { walls = [#north-wall, #south] }\n'
		+ '  space "Attic" { height = 2m }\n}\n';
	static final OTHER = 'import "catalog/walls.hxon"\n\nBuilding "Hut" {\n  pipe "In" { through = #north-wall }\n}\n';
	static final CATALOG = 'wall "North" #north-wall { material = "oak" }\nwall "South" #south { }\n';
	static final SCHEMA =
		'schema "Building" {\n  block "Building" { labels = 1 children = ["wall", "pipe", "space"] }\n'
		+ '  block "wall" { labels = 1 field "material" { type = "String" default = "brick" } }\n  block "pipe" {\n    labels = 1\n'
		+ '    field "system" { type = "String" values = ["power", "water", "drainage"] default = "power" description = "What it carries." }\n'
		+ '    field "through" { type = "reference:wall" required = false }\n    field "hidden" { type = "Bool" required = false }\n  }\n'
		+ '  block "space" {\n    labels = 1\n    field "height" { type = "quantity:length" default = 2400mm }\n'
		+ '    field "walls" { type = "List<reference:wall>" required = false }\n  }\n}\n';

	static var root = "";
	static var sequence = 100;

	static function main():Void {
		root = Paths.join([HostFiles.absolutePath("out"), "lsp-hxon-" + SystemRandom.next(0x7fffffff)]);
		diagnostics();
		schemaDiscovery();
		definitions();
		renames();
		hovers();
		completions();
		brokenCompletions();
		crossFileImportsAndInMemoryEdits();
		schemaCompletionAndRangeHover();
		formatting();
		otherRequests();
		deferred();
		FileTree.removeAll(root).unwrap();
		println("PASS: HXON documents have diagnostics, definitions, renames, hovers, completion and formatting");
	}

	// ---- Support ----

	static function write(path:String, text:String):Void {
		var file = Paths.join([root, path]);
		HostFiles.createDirectory(Paths.directory(file));
		HostFiles.writeText(file, text);
	}

	static function uri(path:String):String
		return FileUri.fromPath(Paths.join([root, path]));

	/** A server over the workspace, written afresh. */
	static function workspace():LspProtocol {
		if (HostFiles.exists(root))
			FileTree.removeAll(root).unwrap();
		write("plans/house.hxon", HOUSE);
		write("plans/other.hxon", OTHER);
		write("plans/catalog/walls.hxon", CATALOG);
		write("schemas/building.schema.hxon", SCHEMA);
		return serve();
	}

	static function serve():LspProtocol {
		var protocol = new LspProtocol("stdlib", () -> throw "an HXON request asked for a compiler", false,
			new DesktopLspHostExtensions());
		request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(root)}
		}));
		return protocol;
	}

	static function openMessage(path:String, text:String):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri(path), languageId: "hxon", version: 1, text: text}}
		});

	/** The diagnostics each file was published with, as `severity line:character-line:character message`, by path. */
	static function publications(messages:Array<String>):Map<String, Array<String>> {
		var result:Map<String, Array<String>> = [];
		for (message in messages) {
			var parsed:Dynamic = DynamicJson.parse(message);
			if (parsed.method != "textDocument/publishDiagnostics")
				throw 'Unexpected message $message';
			var target:String = parsed.params.uri,
				prefix = uri("") + "/",
				items:Array<Dynamic> = parsed.params.diagnostics;
			if (!target.startsWith(prefix))
				prefix = uri("");
			result.set(target.removePrefix(prefix), [for (item in items) described(item)]);
		}
		return result;
	}

	static function described(item:Dynamic):String {
		if (item.source != "hxon")
			throw "HXON diagnostics name their source";
		return '${item.severity} ${range(item.range)} ${item.message}';
	}

	static function range(value:Dynamic):String
		return '${value.start.line}:${value.start.character}-${value.end.line}:${value.end.character}';

	static function open(protocol:LspProtocol, path:String, text:String):Map<String, Array<String>>
		return publications(protocol.handle(openMessage(path, text)));

	static function change(protocol:LspProtocol, path:String, version:Int, text:String):Map<String, Array<String>>
		return publications(protocol.handle(LspTestSupport.documentChangeMessage(uri(path), version, text)));

	/** The range of the first `needle` after `after` in `text`, as LSP counts. */
	static function where(text:String, needle:String, after:String = ""):Dynamic {
		var anchor = text.find(after),
			from = text.find(needle, anchor == null ? text.startIndex() : anchor);
		if (from == null)
			throw 'No "$needle"';
		var file = new SourceFile("", text),
			start = text.slice(text.startIndex(), from).byteLength();
		return {start: file.lspPosition(start), end: file.lspPosition(start + needle.byteLength())};
	}

	static function ask(protocol:LspProtocol, method:String, path:String, ?position:Dynamic, ?newName:String):Dynamic {
		var params:Dynamic = {textDocument: {uri: uri(path)}};
		if (position != null)
			params.position = position;
		if (newName != null)
			params.newName = newName;
		return request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: sequence++,
			method: "textDocument/" + method,
			params: params
		})).result;
	}

	static function refusal(protocol:LspProtocol, path:String, position:Dynamic, newName:String):String {
		var answer:Dynamic = DynamicJson.parse(protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: sequence++,
			method: "textDocument/rename",
			params: {textDocument: {uri: uri(path)}, position: position, newName: newName}
		}))[0]);
		if (answer.error == null)
			throw 'Renaming to "$newName" was not refused';
		return answer.error.message;
	}

	static function edited(text:String, edit:Dynamic):String
		return LspTestSupport.applyLspEdit(new LspDocument("", "", 1, text), edit);

	/** `value` as JSON with the keys of each object in order. */
	static function ordered(value:Dynamic):String {
		if (value is Array)
			return "[" + [for (item in (value:Array<Dynamic>)) ordered(item)].join(",") + "]";
		if (value == null || value is String || !DynamicAccess.isObject(value))
			return DynamicJson.stringify(value);
		var names = DynamicAccess.fields(value);
		std.Comparison.sort(names);
		return "{" + [for (name in names) name + ":" + ordered(DynamicAccess.field(value, name))].join(",") + "}";
	}

	static function same(actual:Dynamic, expected:Dynamic, what:String):Void {
		var got = ordered(actual), wanted = ordered(expected);
		if (got != wanted)
			throw '$what:\n  got      $got\n  expected $wanted';
	}

	static function contains(text:String, part:String, what:String):Void
		if (!text.contains(part))
			throw '$what: no "$part" in:\n$text';

	// ---- Cases ----

	static function diagnostics():Void {
		var protocol = workspace(), found = open(protocol, "plans/house.hxon", HOUSE);
		same(found.get("plans/house.hxon"), [], "a sound document");
		same([for (path in found.keys()) path].length, 1, "sound imports are not published");
		found = change(protocol, "plans/house.hxon", 2, HOUSE.replace('"power"', '"watr"'));
		same(found.get("plans/house.hxon"), [
			'1 4:31-4:37 Wrong value of pipe.main.system: "watr" is not allowed, expected one of "power", "water", "drainage"'
		], "a value that is not listed");
		found = change(protocol, "plans/house.hxon", 3, HOUSE.replace("= #north-wall", "= #hall"));
		contains((found.get("plans/house.hxon") ?? [])[0], "#hall is a space, expected wall",
			"a reference to another kind");
		found = change(protocol, "plans/house.hxon", 4,
			HOUSE.replace("height = 2m", "heigth = 2m wide = 1"));
		same((found.get("plans/house.hxon") ?? []).length, 2, "every unknown field");
		found = change(protocol, "plans/house.hxon", 5, HOUSE.replace("[#north-wall", "[north-"));
		same((found.get("plans/house.hxon") ?? []).length, 1, "a syntax error");
		found = change(protocol, "plans/house.hxon", 6, HOUSE.replace("walls.hxon", "gone.hxon"));
		same(found.get("plans/house.hxon"),
			['1 0:7-0:26 Cannot import "${Paths.join([root, "plans/catalog/gone.hxon"])}": no such file'],
			"an import of nothing");
		same(change(protocol, "plans/house.hxon", 7, HOUSE).get("plans/house.hxon"), [], "a mended document");
		same(change(protocol, "plans/house.hxon", 7, "nothing").keys().hasNext(), false, "a stale version is dropped");

		// An open catalog is what the house imports, and a mistake in it is reported there.
		var broken = CATALOG.replace('= "oak"', '= 3 colour = 1');
		found = open(protocol, "plans/catalog/walls.hxon", broken);
		same((found.get("plans/catalog/walls.hxon") ?? []).length, 2, "mistakes in a catalog, once for both houses");
		same(found.exists("plans/house.hxon"), false, "the house itself did not change");
		found = change(protocol, "plans/catalog/walls.hxon", 2, 'wall "South" #south { }\n');
		contains((found.get("plans/house.hxon") ?? []).join("\n"), "No block has the ID #north-wall",
			"a block gone from the catalog");
		contains((found.get("plans/other.hxon") ?? []).join("\n"), "No block has the ID #north-wall",
			"a closed document that uses it");
		found = change(protocol, "plans/catalog/walls.hxon", 3, CATALOG + "}");
		same(found.get("plans/catalog/walls.hxon"), ['1 2:0-2:1 Unmatched "}": no block is open here'],
			"a syntax error in a catalog");
		var closed = publications(protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: uri("plans/catalog/walls.hxon")}}
		})));
		same(closed.get("plans/catalog/walls.hxon"), [], "a closed catalog is the disk's again");

		// The disk's: a file another program writes, which the watcher names.
		write("plans/catalog/walls.hxon", 'wall "North" #north-wall { }\n');
		found = publications(protocol.handle(watchedFileMessage(uri("plans/catalog/walls.hxon"), 2)));
		contains((found.get("plans/house.hxon") ?? []).join("\n"), "#south", "a catalog changed on disk");
		same(protocol.handle(watchedFileMessage(uri("plans/notes.txt"), 2)).length, 0, "another file changed on disk");

		var pulled:Dynamic = ask(protocol, "diagnostic", "plans/house.hxon");
		same(pulled.kind, "full", "a pull");
		contains(described(pulled.items[0]), "No block has the ID #south", "a pull");
	}

	static function schemaDiscovery():Void {
		// Beside the document by name, whatever root it has.
		var protocol = workspace();
		write("shed/shed.schema.hxon", 'schema "Shed" { block "Shed" { field "door" { type = "Bool" } } }');
		protocol = serve();
		contains((open(protocol, "shed/shed.hxon", "Hut { door = true }").get("shed/shed.hxon") ?? [])[0],
			"Expected one Shed root",
			"the schema beside a document");
		same(open(protocol, "elsewhere/any.hxon", "Shed { door = 1 }").get("elsewhere/any.hxon"),
			["1 0:14-0:15 Expected Bool for Shed.shed.door"],
			"a schema anywhere, by its root");
		// A schema an open buffer changes.
		var found = open(protocol, "shed/shed.schema.hxon",
			'schema "Shed" { block "Shed" { field "door" { type = "Int" } } }');
		same(found.get("elsewhere/any.hxon"), [], "a schema edited in the editor");
		found = change(protocol, "shed/shed.schema.hxon", 2,
			'schema "Shed" { block "Shed" { field "door" { type = "Nope" } } }');
		contains((found.get("shed/shed.schema.hxon") ?? [])[0], "Unknown type Nope", "a mistake in a schema");

		// One a manifest generates code from may have any name and place.
		write("outside.hxon", 'schema "Rig" { block "Rig" { field "axes" { type = "Int" } } }');
		write("app/haxeon.toml", 'version = 1\n[package]\nname = "app"\n[[generate]]\nkind = "hxon-schema"\n'
			+ 'input = "../outside.hxon"\npackage = "app"\nname = "RigGen"\n');
		var app = new LspProtocol("stdlib", () -> throw "an HXON request asked for a compiler", false,
			new DesktopLspHostExtensions());
		same((open(app, "app/rigs/one.hxon", 'Rig { axes = "x" }').get("app/rigs/one.hxon") ?? []).length, 1,
			"a schema of the manifest around a document no folder holds");

		// Without a schema only what the document says of itself, and a block may be in a file not seen here.
		same(open(protocol, "elsewhere/free.hxon", "Thing { to = #a } ").get("elsewhere/free.hxon"),
			["2 0:13-0:15 No block has the ID #a"], "a document of no schema");
	}

	static function definitions():Void {
		var protocol = workspace();
		open(protocol, "plans/house.hxon", HOUSE);
		var north = {uri: uri("plans/catalog/walls.hxon"), range: where(CATALOG, "#north-wall")};
		for (after in ["through", "walls = ["]) {
			var at = where(HOUSE, "#north-wall", after);
			same(ask(protocol, "definition", "plans/house.hxon", at.start), north, "a reference into a catalog");
			same(ask(protocol, "definition", "plans/house.hxon", at.end), north, "the end of a reference");
		}
		var start = {line: 0, character: 0};
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "catalog").start),
			{uri: uri("plans/catalog/walls.hxon"), range: {start: start, end: start}}, "an import");
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "system").start), null, "a field");
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "#main").start),
			{uri: uri("plans/house.hxon"), range: where(HOUSE, "#main")}, "a block's own ID");
		// A buffer moves the block, and one that does not parse still leads the import to its file.
		var moved = "// The walls.\n" + CATALOG;
		open(protocol, "plans/catalog/walls.hxon", moved);
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "#north-wall").start).range,
			where(moved, "#north-wall"),
			"a reference into an open buffer");
		change(protocol, "plans/catalog/walls.hxon", 2, "wall {");
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "catalog").start).uri,
			uri("plans/catalog/walls.hxon"),
			"an import of a broken file");
		same(ask(protocol, "definition", "plans/house.hxon", where(HOUSE, "#main").start).range, where(HOUSE, "#main"),
			"a document whose import is broken");

		// `#id.field` go-to-definition: `#id` jumps to the block, `.field` jumps to the referenced field (explicit, inherited, or fallback block).
		var withRefPath = HOUSE + "";
		withRefPath = withRefPath.replace("height = 2m", "height = #hall.height");
		withRefPath = withRefPath.replace('system = "power"', 'system = #north-wall.material');
		change(protocol, "plans/catalog/walls.hxon", 3, CATALOG);
		change(protocol, "plans/house.hxon", 2, withRefPath);
		same(ask(protocol, "definition", "plans/house.hxon", where(withRefPath, "material", "#north-wall.").start),
			{uri: uri("plans/catalog/walls.hxon"), range: where(CATALOG, 'material = "oak"')},
			"#id.field jumps to explicit field in catalog");
		same(ask(protocol, "definition", "plans/house.hxon", where(withRefPath, "#north-wall", "system = ").start),
			{uri: uri("plans/catalog/walls.hxon"), range: where(CATALOG, "#north-wall")},
			"#id part of #id.field jumps to block ID");
		same(ask(protocol, "definition", "plans/house.hxon", where(withRefPath, "height", "#hall.").start),
			{uri: uri("plans/house.hxon"), range: where(withRefPath, "height = 2600mm")},
			"#id.field jumps to inherited defaults field");
	}

	/** The text of each file after a rename's edits, those of open and closed files alike. */
	static function applied(protocol:LspProtocol, edit:Dynamic):Map<String, String> {
		var result:Map<String, String> = [], changes:Array<Dynamic> = edit.documentChanges;
		for (item in changes) {
			var path = FileUri.toPath(item.textDocument.uri),
				text = HostFiles.readText(path),
				edits:Array<Dynamic> = item.edits,
				source = new SourceFile(path, text),
				ordered = edits.copy();
			ordered.sort((left, right) -> left.range.start.line == right.range.start.line
				? right.range.start.character - left.range.start.character : right.range.start.line
				- left.range.start.line);
			for (change in ordered) {
				var from = source.byteOffsetAt(change.range.start.line, change.range.start.character),
					to = source.byteOffsetAt(change.range.end.line, change.range.end.character);
				source = new SourceFile(path,
					source.slice(0, from) + change.newText + source.slice(to, source.byteLength));
			}
			result.set(path.removePrefix(root + "/"), source.text);
		}
		return result;
	}

	static function renames():Void {
		var protocol = workspace();
		open(protocol, "plans/house.hxon", HOUSE);
		var used = where(HOUSE, "#north-wall", "through"),
			prepared:Dynamic = ask(protocol, "prepareRename", "plans/house.hxon", used.start);
		same(prepared, {range: where(HOUSE, "north-wall", "through"), placeholder: "north-wall"},
			"a rename's range leaves the # out");
		same(ask(protocol, "prepareRename", "plans/house.hxon", where(HOUSE, "Attic").start), null, "a label");
		function expect(path:String, position:Dynamic, name:String):Void {
			var edit:Dynamic = ask(protocol, "rename", path, position, name), files = applied(protocol, edit);
			same(files.get("plans/house.hxon"), HOUSE.replace("#north-wall", "#n1"),
				"references in the document");
			same(files.get("plans/other.hxon"), OTHER.replace("#north-wall", "#n1"),
				"references in another document");
			same(files.get("plans/catalog/walls.hxon"), CATALOG.replace("#north-wall", "#n1"),
				"the block in its catalog");
			for (item in (edit.documentChanges:Array<Dynamic>))
				same(item.textDocument.version, item.textDocument.uri == uri("plans/house.hxon") ? 1 : null,
					"versions of open files");
		}
		expect("plans/house.hxon", used.start, "n1");
		expect("plans/house.hxon", used.end, "#n1");
		open(protocol, "plans/catalog/walls.hxon", CATALOG);
		same(applied(protocol,
			ask(protocol, "rename", "plans/catalog/walls.hxon", where(CATALOG, "#north-wall").start, "north"))
			.get("plans/other.hxon"), OTHER.replace("#north-wall", "#north"),
			"from the block's own header");
		contains(refusal(protocol, "plans/house.hxon", used.start, "south"), "Duplicate block ID",
			"an ID that is taken");
		contains(refusal(protocol, "plans/house.hxon", used.start, "a b"), "Invalid block ID", "an ID that is none");
		contains(refusal(protocol, "plans/house.hxon", where(HOUSE, "system").start, "x"), "no block ID",
			"something else");
		// Half a rename would break the document that cannot be read.
		write("plans/other.hxon", OTHER + "}");
		contains(refusal(protocol, "plans/house.hxon", used.start, "n1"), "other.hxon",
			"a document that does not parse");
		// Formulas name a block without labels by its ID, and `#id.field` renames the `#id` prefix cleanly.
		var formula = 'Thing { part #a1 { w = 1 } part #b { w = 2 * part.a1.w - 1 } part #c { w = #a1.w + 1 } }';
		write("free.hxon", formula);
		open(protocol, "free.hxon", formula);
		same(applied(protocol,
			ask(protocol, "rename", "free.hxon", where(formula, "#a1", "part #c").start, "a12")).get("free.hxon"),
			formula.replace("a1", "a12"), "paths and #id.field references in formulas");
	}

	static function hoverText(protocol:LspProtocol, path:String, position:Dynamic):String {
		var hover:Dynamic = ask(protocol, "hover", path, position);
		return hover == null ? "" : hover.contents.value;
	}

	static function hovers():Void {
		var protocol = workspace();
		open(protocol, "plans/house.hxon", HOUSE);
		var text = hoverText(protocol, "plans/house.hxon", where(HOUSE, "#north-wall").start);
		contains(text, 'wall "North" #north-wall {\n  material = "oak"\n}', "a reference's block");
		contains(text, "plans/catalog/walls.hxon:1:1", "a reference's place");
		text = hoverText(protocol, "plans/house.hxon", where(HOUSE, "system").start);
		for (part in [
			'`String`',
			'`"water"`',
			'default `"power"`',
			"What it carries.",
			"Set at plans/house.hxon:5:23",
			'over the schema default `"power"`'
		])
			contains(text, part, "a field");
		text = hoverText(protocol, "plans/house.hxon", where(HOUSE, "height = 2m").start);
		contains(text, "over `2600mm` from `defaults space` at plans/house.hxon:4:20", "a field over a default");
		text = hoverText(protocol, "plans/house.hxon", where(HOUSE, "height = 2600mm").start);
		contains(text, "The default of every `space`", "a field of a defaults block");
		text = hoverText(protocol, "plans/house.hxon", where(HOUSE, "space \"Hall\"").start);
		contains(text, "`height = 2600mm`, `defaults space` at plans/house.hxon:4:20", "a block's inherited value");
		contains(text, "`walls = [#north-wall, #south]`, set at plans/house.hxon:6:24", "a block's own value");
		// The catalog alone has no root: it is read as part of the house.
		open(protocol, "plans/catalog/walls.hxon", CATALOG);
		text = hoverText(protocol, "plans/catalog/walls.hxon", where(CATALOG, "wall \"South\"").start);
		contains(text, '`material = "brick"`, schema default', "a block's schema default, in a catalog");
		same(hoverText(protocol, "plans/house.hxon", {line: 1, character: 0}), "", "an empty line");

		// `#id.field` hover: explicit field in catalog, inherited field from defaults, and schema-default field.
		var refHover = HOUSE.replace("height = 2m", "height = #hall.height");
		refHover = refHover.replace('system = "power"', 'system = #north-wall.material');
		change(protocol, "plans/house.hxon", 2, refHover);
		text = hoverText(protocol, "plans/house.hxon", where(refHover, "material", "#north-wall.").start);
		contains(text, 'material = "oak"', "hover on #id.field shows explicit value");
		contains(text, "plans/catalog/walls.hxon:1:28", "hover on #id.field shows catalog location");
		text = hoverText(protocol, "plans/house.hxon", where(refHover, "height", "#hall.").start);
		contains(text, "height = 2600mm", "hover on #id.field shows inherited value");
		contains(text, "Inherited from `defaults space`", "hover on #id.field shows defaults provenance");
		var refDefault = HOUSE.replace('system = "power"', 'system = #south.material');
		change(protocol, "plans/house.hxon", 3, refDefault);
		text = hoverText(protocol, "plans/house.hxon", where(refDefault, "material", "#south.").start);
		contains(text, "#south.material", "hover on unset #id.field shows path");
		contains(text, 'default `"brick"`', "hover on unset #id.field shows schema default");
	}

	/** What is offered at the `|` of `text`, and the text a choice of `pick` makes. */
	static function complete(protocol:LspProtocol, path:String, text:String, ?pick:String):{
		labels:Array<String>,
		text:String
	} {
		var marked = text.splitOnce("|");
		if (marked == null)
			throw 'No cursor mark in $text';
		var source = marked.before + marked.after,
			version = 2 + sequence;
		change(protocol, path, version, source);
		var position = new SourceFile("", source).lspPosition(marked.before.byteLength()),
			items:Array<Dynamic> = ask(protocol, "completion", path, position).items,
			chosen = "";
		for (item in items)
			if (item.label == pick)
				chosen = edited(source, item.textEdit);
		return {labels: [for (item in items) item.label], text: chosen};
	}

	static function completions():Void {
		var protocol = workspace(), house = "plans/house.hxon";
		open(protocol, house, HOUSE);
		function expect(text:String, labels:Array<String>, what:String, ?pick:String, ?result:String):Void {
			var found = complete(protocol, house, text, pick);
			same(found.labels, labels, what);
			if (result != null)
				same(found.text, result, what);
		}
		var head = 'import "catalog/walls.hxon"\nBuilding "é" {\n', all = ["power", "water", "drainage"];
		expect(head + '  pipe "a" { | }\n}', ["system", "through", "hidden"], "the fields of a block", "system",
			head + '  pipe "a" { system =  }\n}');
		expect(head + '  pipe "a" { sy| hidden = true }\n}', ["system", "through"], "the fields a block does not have",
			"system",
			head + '  pipe "a" { system =  hidden = true }\n}');
		expect(head + '  | \n}', ["wall", "pipe", "space"], "the blocks of a block");
		expect(head + '  pipe "a" { }\n  w|\n}', ["wall", "pipe", "space"], "a block after another");
		expect(head + '  defaults |\n}', ["Building", "wall", "pipe", "space"], "the kind of a defaults block");
		expect(head + '  defaults pipe { system = "water" | }\n}', ["through", "hidden"], "a defaults block");
		expect(head + '  pipe "a" { system = | }\n}', all, "values", "water",
			head + '  pipe "a" { system = "water" }\n}');
		expect(head + '  pipe "a" { system = "|" }\n}', all, "values in quotes", "water",
			head + '  pipe "a" { system = "water" }\n}');
		expect(head + '  pipe "a" { system = "pow|er" }\n}', all, "values in a string", "drainage",
			head + '  pipe "a" { system = "drainage" }\n}');
		expect(head + '  pipe "a" { system = if (1 < 2) "power" else | }\n}', all, "values of a branch");
		expect(head + '  pipe "a" { hidden = | }\n}', ["true", "false"], "booleans");
		var walls = ["#north-wall", "#south"];
		expect(head + '  space "b" #room { }\n  pipe "a" { through = | }\n}', walls, "references of the schema's kind",
			"#south",
			head + '  space "b" #room { }\n  pipe "a" { through = #south }\n}');
		expect(head + '  pipe "a" { through = #no| }\n}', walls, "a reference being typed", "#north-wall",
			head + '  pipe "a" { through = #north-wall }\n}');
		expect(head + '  space "a" { walls = [#south, |] }\n}', walls, "references in a list");
		expect(head + '  space "a" #room { height = #| }\n}', ["#room", "#north-wall", "#south"],
			"references where the kind is open");
		expect(head + '  pipe "a" { system = #north-wall.| }\n}', ["material"],
			"#id.field completion for referenced catalog block", "material",
			head + '  pipe "a" { system = #north-wall.material }\n}');
		expect(head + '  space "a" #room { height = 2m }\n  space "b" { height = #room.h| + 1m }\n}',
			["height", "walls"], "#id.field completion mid-word inside formula", "height",
			head + '  space "a" #room { height = 2m }\n  space "b" { height = #room.height + 1m }\n}');
		for (nothing in [
			'pipe "|" { }',
			'pipe | { }',
			'pipe "a" { /* | */ }',
			'pipe "a" { } // |',
			'space "a" { height = 24|mm }',
			'pipe "a" { system = "power"| }',
			'pipe "a" #x| { }'
		])
			expect(head + "  " + nothing + "\n}", [], 'nothing in $nothing');
		expect('|', ["Building"], "the root of a schema");
		open(protocol, "schemas/building.schema.hxon", SCHEMA);
		same(complete(protocol, "schemas/building.schema.hxon",
			'schema "x" { block "x" { field "f" { type = "String" | } } }').labels, [
				"required",
				"default",
				"values",
				"min",
				"max",
				"description"
			],
			"a schema's own fields");
	}

	/** Text that is being typed seldom parses, and the rest of the document must not matter. */
	static function brokenCompletions():Void {
		var protocol = workspace(), house = "plans/house.hxon";
		open(protocol, house, HOUSE);
		var head = 'import "catalog/walls.hxon"\nBuilding "x" {\n';
		same(complete(protocol, house, head + '  pipe "a" { system = "|\n  }\n  wall "w" #w { }\n}').labels, [
			"power",
			"water",
			"drainage"
		],
			"an open string");
		same(complete(protocol, house, head + '  wall "w" #w { }\n  pipe "a" { through = #|').labels, [
			"#w",
			"#north-wall",
			"#south"
		],
			"a document cut short");
		same(complete(protocol, house, head + '  space "s" { walls = [ }\n  pipe "a" { |').labels, [
			"system",
			"through",
			"hidden"
		],
			"after an open list");
		same(complete(protocol, house, head + '  space "s" #s1 { height = 2m }\n  space "t" { height = #s1.|').labels, [
			"height",
			"walls"
		],
			"#id.field completion on an incomplete document");
	}

	static function completionItem(protocol:LspProtocol, path:String, text:String, label:String):Null<Dynamic> {
		var marked = text.splitOnce("|");
		if (marked == null)
			throw 'No cursor mark in $text';
		var source = marked.before + marked.after,
			version = 2 + sequence;
		change(protocol, path, version, source);
		var position = new SourceFile("", source).lspPosition(marked.before.byteLength()),
			items:Array<Dynamic> = ask(protocol, "completion", path, position).items;
		for (item in items)
			if (item.label == label)
				return item;
		return null;
	}

	/** Recursive imports, cycle safety, and unsaved in-memory edits in imported files across definition, hover, and completion. */
	static function crossFileImportsAndInMemoryEdits():Void {
		var protocol = workspace();
		var kitSchema =
			'schema "Project" {\n'
			+ '  block "Project" { labels = 1 children = ["wall", "pipe", "finish"] }\n'
			+ '  block "wall" {\n'
			+ '    labels = 1\n'
			+ '    field "material" { type = "String" values = ["oak", "cedar", "brick"] default = "brick" description = "Wall surface." }\n'
			+ '    field "thickness" { type = "quantity:length" default = 150mm min = 50mm max = 5000mm description = "Total wall thickness." }\n'
			+ '    field "coat" { type = "reference:finish" required = false }\n'
			+ '  }\n'
			+ '  block "finish" {\n'
			+ '    labels = 1\n'
			+ '    field "sheen" { type = "String" values = ["matte", "satin", "gloss"] default = "matte" description = "Surface sheen." }\n'
			+ '  }\n'
			+ '  block "pipe" {\n'
			+ '    labels = 1\n'
			+ '    field "through" { type = "reference:wall" required = false }\n'
			+ '    field "clear" { type = "quantity:length" required = false }\n'
			+ '  }\n'
			+ '}\n';
		var partsFinish = 'finish "Oil" #oil { sheen = "satin" }\n';
		var kitDisk =
			'import "parts/finish.hxon"\n\nwall "Timber" #timber { material = "oak" thickness = 180mm coat = #oil }\n';
		var siteDoc = 'import "kits/kit.hxon"\n\nProject "Cabin" {\n'
			+ '  pipe "Supply" #sup { through = #timber clear = #timber.thickness }\n'
			+ '  wall "Gable" #gable { coat = #oil material = #oil.sheen }\n'
			+ '}\n';
		write("site/project.schema.hxon", kitSchema);
		write("site/kits/parts/finish.hxon", partsFinish);
		write("site/kits/kit.hxon", kitDisk);
		write("site/site.hxon", siteDoc);
		protocol = serve();
		open(protocol, "site/site.hxon", siteDoc);

		// 1. Go-to-definition on import path string (including nested relative paths and broken host file).
		var startPos = {line: 0, character: 0};
		same(ask(protocol, "definition", "site/site.hxon", where(siteDoc, "kits/kit.hxon").start),
			{uri: uri("site/kits/kit.hxon"), range: {start: startPos, end: startPos}},
			"import path string jumps to line 1 of imported kit");

		// 2. Transitive recursive import go-to-definition & hover (#oil and #oil.sheen from kits/parts/finish.hxon).
		same(ask(protocol, "definition", "site/site.hxon", where(siteDoc, "#oil", "coat = ").start),
			{uri: uri("site/kits/parts/finish.hxon"), range: where(partsFinish, "#oil")},
			"recursive import #id jumps to leaf file");
		same(ask(protocol, "definition", "site/site.hxon", where(siteDoc, "sheen", "#oil.").start),
			{uri: uri("site/kits/parts/finish.hxon"), range: where(partsFinish, 'sheen = "satin"')},
			"recursive import #id.field jumps to leaf field");
		var oilHover = hoverText(protocol, "site/site.hxon", where(siteDoc, "#oil", "coat = ").start);
		contains(oilHover, 'finish "Oil" #oil', "hover on recursively imported #id shows header");
		contains(oilHover, 'sheen = "satin"', "hover on recursively imported #id shows fields");
		contains(oilHover, "site/kits/parts/finish.hxon:1:1", "hover on recursively imported #id shows source file");

		// 3. Unsaved in-memory edits in imported file take precedence over disk for definition, hover, and completion!
		var kitUnsaved = 'import "parts/finish.hxon"\n\n// Added in memory only\n'
			+ 'wall "Timber" #timber { material = "oak" thickness = 220mm coat = #oil }\n'
			+ 'wall "Cedar" #cedar { material = "cedar" thickness = 240mm }\n';
		open(protocol, "site/kits/kit.hxon", kitUnsaved);
		var siteWithCedar = siteDoc.replace("through = #timber clear = #timber.thickness",
			"through = #cedar clear = #cedar.thickness");
		change(protocol, "site/site.hxon", 2, siteWithCedar);

		same(ask(protocol, "definition", "site/site.hxon", where(siteWithCedar, "#cedar", "through = ").start),
			{uri: uri("site/kits/kit.hxon"), range: where(kitUnsaved, "#cedar")},
			"unsaved imported #id go-to-definition");
		same(ask(protocol, "definition", "site/site.hxon", where(siteWithCedar, "thickness", "#cedar.").start),
			{uri: uri("site/kits/kit.hxon"), range: where(kitUnsaved, "thickness = 240mm")},
			"unsaved imported #id.field go-to-definition");
		var cedarHover = hoverText(protocol, "site/site.hxon", where(siteWithCedar, "#cedar", "through = ").start);
		contains(cedarHover, 'wall "Cedar" #cedar', "unsaved imported #id hover shows header");
		contains(cedarHover, "thickness = 240mm", "unsaved imported #id hover shows unsaved fields");
		contains(cedarHover, "site/kits/kit.hxon:5:1", "unsaved imported #id hover shows updated line");
		var cedarFieldHover = hoverText(protocol, "site/site.hxon", where(siteWithCedar, "thickness", "#cedar.").start);
		contains(cedarFieldHover, "thickness = 240mm", "unsaved imported #id.field hover shows value");
		contains(cedarFieldHover, "min `50mm`, max `5000mm`", "unsaved imported #id.field hover shows schema range");
		contains(cedarFieldHover, "Total wall thickness.", "unsaved imported #id.field hover shows doc");
		contains(cedarFieldHover, "site/kits/kit.hxon:5:42", "unsaved imported #id.field hover shows updated location");

		// 4. Cross-file completion respects @:Reference(kind) and picks up unsaved in-memory imported blocks & fields!
		var head = 'import "kits/kit.hxon"\nProject "Cabin" {\n';
		same(complete(protocol, "site/site.hxon", head + '  pipe "P" { through = #| }\n}').labels,
			["#timber", "#cedar"], "reference:wall completion includes unsaved imported #cedar and excludes #oil");
		same(complete(protocol, "site/site.hxon", head + '  pipe "P" { clear = #| }\n}').labels,
			["#timber", "#cedar", "#oil"],
			"untyped # completion includes recursively imported #oil and unsaved #cedar");
		same(complete(protocol, "site/site.hxon", head + '  pipe "P" { clear = #cedar.| }\n}', "thickness").text,
			head + '  pipe "P" { clear = #cedar.thickness }\n}', "#id.field completion on unsaved imported block");

		// 5. Clicking import path still works even while the importing file has a syntax error (freshly opened incomplete file).
		var brokenImportDoc = 'import "kits/kit.hxon"\nProject "Broken" {\n  pipe "P" { through = #';
		open(protocol, "site/broken.hxon", brokenImportDoc);
		same(ask(protocol, "definition", "site/broken.hxon", where(brokenImportDoc, "kits/kit.hxon").start),
			{uri: uri("site/kits/kit.hxon"), range: {start: startPos, end: startPos}},
			"import go-to-definition works inside a freshly opened incomplete file");
		same(complete(protocol, "site/broken.hxon", brokenImportDoc + "|").labels,
			["#timber", "#cedar"], "completion resolves imports inside a freshly opened incomplete file");

		// 6. Schema-less #id.field completion still discovers fields from imported blocks even when main is incomplete.
		write("free_imp/kit.hxon", 'item #k1 { alpha = 1 beta = 2 }\n');
		var freeMain = 'import "kit.hxon"\nRoot { x = #k1.|';
		open(protocol, "free_imp/main.hxon", 'import "kit.hxon"\nRoot { x = 1 }\n');
		same(complete(protocol, "free_imp/main.hxon", freeMain).labels, ["alpha", "beta"],
			"schema-less #id.field completion on imported block in incomplete document");

		// 7. Import cycle detection: does not hang, reports cycle diagnostic, and import go-to-definition still works.
		var cycA = 'import "b.hxon"\nNode #a { next = #b }\n';
		var cycB = 'import "a.hxon"\nNode #b { next = #a }\n';
		write("cycle/a.hxon", cycA);
		write("cycle/b.hxon", cycB);
		var cycDiags = open(protocol, "cycle/a.hxon", cycA);
		contains((cycDiags.get("cycle/b.hxon") ?? []).join("\n"), "Import cycle", "import cycle diagnostic");
		same(ask(protocol, "definition", "cycle/a.hxon", where(cycA, "b.hxon").start),
			{uri: uri("cycle/b.hxon"), range: {start: startPos, end: startPos}},
			"import go-to-definition still works in an import cycle");
		same(complete(protocol, "cycle/a.hxon", 'import "b.hxon"\nNode #a { next = #| }\n').labels,
			["#a", "#b"], "completion terminates cleanly on import cycle");
	}

	/** `.schema.hxon`-driven child-block, field-name (with docs/units/ranges), enum/choice completion, and rich range/unit hover. */
	static function schemaCompletionAndRangeHover():Void {
		var protocol = workspace();
		var richSchema =
			'schema "Assembly" {\n'
			+ '  block "Assembly" { labels = 1 children = ["panel", "fastener"] }\n'
			+ '  block "panel" {\n'
			+ '    labels = 1\n'
			+ '    children = ["cutout"]\n'
			+ '    field "width" { type = "quantity:length" min = 400mm max = 3m default = 1200mm description = "Clear panel width." }\n'
			+ '    field "thickness" { type = "quantity:length" min = 12mm max = 100mm default = 24mm description = "Core thickness." }\n'
			+ '    field "plies" { type = "Int" min = 1 max = 9 default = 3 description = "Ply count." }\n'
			+ '    field "finish" { type = "String" values = ["raw", "oiled", "lacquered"] default = "raw" description = "Surface finish." }\n'
			+ '  }\n'
			+ '  block "cutout" {\n'
			+ '    field "diameter" { type = "quantity:length" min = 5mm description = "Hole diameter." }\n'
			+ '  }\n'
			+ '  block "fastener" {\n'
			+ '    field "grade" { type = "String" values = ["A2", "A4"] }\n'
			+ '  }\n'
			+ '}\n';
		// Open the schema in memory only (unsaved) to verify unsaved schema discovery too!
		open(protocol, "asm/assembly.schema.hxon", richSchema);
		var doc = 'Assembly "Frame" {\n'
			+ '  panel "Side" #side {\n'
			+ '    width = 1500mm\n'
			+ '    thickness = 30mm\n'
			+ '    plies = 5\n'
			+ '    finish = "oiled"\n'
			+ '    cutout { diameter = 12mm }\n'
			+ '  }\n'
			+ '}\n';
		open(protocol, "asm/frame.hxon", doc);

		// 1. Child-block + field-name completion inside matching schema blocks.
		var panelBody = 'Assembly "Frame" {\n  panel "Side" {\n    |\n  }\n}\n';
		same(complete(protocol, "asm/frame.hxon", panelBody).labels,
			["width", "thickness", "plies", "finish", "cutout"],
			"panel block completes valid fields and child block kinds");
		var widthItem = completionItem(protocol, "asm/frame.hxon", panelBody, "width");
		if (widthItem == null)
			throw "Missing width completion item";
		contains(widthItem.detail, "quantity:length [400mm..3m]", "completion detail includes type and unit range");
		contains(widthItem.documentation.value, "min `400mm`, max `3m`",
			"completion doc includes mixed-unit min/max range");
		contains(widthItem.documentation.value, "Clear panel width.", "completion doc includes description");
		var cutoutItem = completionItem(protocol, "asm/frame.hxon",
			'Assembly "Frame" {\n  panel "Side" { cutout { | } }\n}\n', "diameter");
		if (cutoutItem == null)
			throw "Missing diameter completion item";
		contains(cutoutItem.detail, "quantity:length [>= 5mm], required",
			"completion detail includes min-only unit bound and required");

		// 2. Enum/choice string value completion on assignment.
		same(complete(protocol, "asm/frame.hxon", 'Assembly "Frame" {\n  panel "Side" { finish = | }\n}\n',
			"oiled").text,
			'Assembly "Frame" {\n  panel "Side" { finish = "oiled" }\n}\n',
			"enum choice value completion on bare assignment");
		same(complete(protocol, "asm/frame.hxon", 'Assembly "Frame" {\n  panel "Side" { finish = "|" }\n}\n',
			"lacquered").text,
			'Assembly "Frame" {\n  panel "Side" { finish = "lacquered" }\n}\n',
			"enum choice value completion inside quotes");

		// 3. Schema-backed hover displays field documentation, type, unit, and min/max ranges!
		change(protocol, "asm/frame.hxon", sequence + 10, doc);
		var widthHover = hoverText(protocol, "asm/frame.hxon", where(doc, "width = 1500mm").start);
		for (part in ["`quantity:length`", "min `400mm`", "max `3m`", "default `1200mm`", "Clear panel width."])
			contains(widthHover, part, "hover on mixed-unit ranged field");
		var thickHover = hoverText(protocol, "asm/frame.hxon", where(doc, "thickness = 30mm").start);
		for (part in ["`quantity:length`", "min `12mm`", "max `100mm`", "default `24mm`", "Core thickness."])
			contains(thickHover, part, "hover on same-unit ranged field");
		var pliesHover = hoverText(protocol, "asm/frame.hxon", where(doc, "plies = 5").start);
		for (part in ["`Int`", "min `1`", "max `9`", "default `3`", "Ply count."])
			contains(pliesHover, part, "hover on scalar Int ranged field");
		var diamHover = hoverText(protocol, "asm/frame.hxon", where(doc, "diameter = 12mm").start);
		for (part in ["`quantity:length`", "required", "min `5mm`", "Hole diameter."])
			contains(diamHover, part, "hover on min-only required quantity field");
	}

	static function formatting():Void {
		var protocol = workspace(), house = "plans/house.hxon";
		var rough = 'Building   "é"  {\n  space "a" { height=2m }\n\n\n  space "b" {   }\n}\n',
			canonical = std.document.Document.parse(rough).unwrap().format().unwrap().source;
		open(protocol, house, rough);
		var edits:Array<Dynamic> = ask(protocol, "formatting", house);
		same(edits.length, 1, "one edit");
		same(edited(rough, edits[0]), canonical, "the canonical layout");
		change(protocol, house, 2, canonical);
		same(ask(protocol, "formatting", house), [], "a canonical document");
		change(protocol, house, 3, "Building {");
		same(ask(protocol, "formatting", house), [], "a document that does not parse");
		for (index => pair in [["A{}", "A { }"], ["A { }\n\n\n", ""], ["A{x=1}\nB{y=2}", ""], ["\n\nA { }", ""]]) {
			var wanted = std.document.Document.parse(pair[0]).unwrap().format().unwrap().source;
			change(protocol, house, 4 + index, pair[0]);
			var found:Array<Dynamic> = ask(protocol, "formatting", house);
			same(found.length == 0 ? pair[0] : edited(pair[0], found[0]), wanted,
				"the ends of a text");
		}
	}

	/** What the server offers for Haxeon sources never sends an HXON document to the compiler, nor its triggers a source. */
	static function otherRequests():Void {
		var protocol = workspace();
		open(protocol, "plans/house.hxon", HOUSE);
		for (method in [
			"semanticTokens/full",
			"documentSymbol",
			"foldingRange",
			"inlayHint",
			"references"
		])
			same(ask(protocol, method, "plans/house.hxon", {line: 0, character: 0}), null, method);
		// An unsaved document is known by its language.
		var untitled = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: "untitled:Untitled-1", languageId: "hxon", version: 1, text: "Building {"}}
		}));
		same(untitled.length, 1, "an unsaved document");
		var trigger:Dynamic = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: sequence++,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: uri("Main.hx")},
				position: {line: 0, character: 0},
				context: {triggerKind: 2, triggerCharacter: "\""}
			}
		})).result;
		same(trigger.items, [], "a quote in a Haxeon source");
	}

	/** Behind the dispatcher, as `haxeon lsp` runs it: diagnostics come after a pause in typing, not with each key. */
	static function deferred():Void {
		workspace();
		var protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib"), false,
			new DesktopLspHostExtensions()),
			messages:Array<String> = [],
			mutex = new Mutex(),
			dispatcher = new LspDispatcher(protocol, message -> {
				mutex.acquire();
				messages.push(message);
				mutex.release();
			}, 64, 20);
		dispatcher.dispatch(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(root)}
		}));
		dispatcher.dispatch(openMessage("plans/house.hxon", HOUSE.replace('"power"', '"watr"')));
		var found:Null<String> = null, deadline = Clock.unixTime() + 30;
		while (found == null && Clock.unixTime() < deadline) {
			Clock.sleep(0.01);
			mutex.acquire();
			for (message in messages)
				if (message.contains("publishDiagnostics") && message.contains("house.hxon"))
					found = message;
			mutex.release();
		}
		dispatcher.finish();
		if (found == null)
			throw "No diagnostics were published";
		contains(found, "is not allowed", "deferred diagnostics");
	}
}
