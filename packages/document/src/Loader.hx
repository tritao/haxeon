package std.document;

import std.document.Block.Item;
import std.document.Parser.ParseFailure;

/**
 * Puts a snapshot together: parses the main file, brings in what it imports, and checks what spans the files.
 *
 * An import stands for the blocks at the top level of the file it names. In a block they join that block's children. At the top
 * level of the main file they join its root block, ahead of the root's own children, when the file has exactly one, and are
 * roots themselves otherwise.
 */
internal class Loader {
	static inline final MAX_DEPTH = 64;

	final resolve:Null<ImportResolver>;
	/** Texts to use instead of asking `resolve`: those of the snapshot an edit starts from. */
	final known:Map<String, String>;
	final files:Array<SourceFile> = [];
	final imports:Array<Import> = [];
	final references:Array<BlockReference> = [];
	final ids:Map<String, Block> = [];
	/** The block each imported file was merged into, null for the document's roots. */
	final homes:Map<String, {parent:Null<Block>}> = [];
	final stack:Array<String> = [];

	public function new(resolve:Null<ImportResolver>, known:Map<String, String>) {
		this.resolve = resolve;
		this.known = known;
	}

	public function load(path:String, text:String):Document {
		final main = parse(path, text);
		stack.push(normalize("", path));
		final own = [for (item in main.items) if (item.match(Nested(_))) item];
		final scope = new DefaultScope(main.defaults, null);
		final localScope = new LocalScope(main.locals, null);
		main.localScope = localScope;
		for (rule in main.defaults) rule.localScope = localScope;
		final roots:Array<Block> = [];
		if (main.items.length == 0) {
			throw new ParseFailure(new Problem(main.bytes.length,
				"Expected a block: the document is empty", file: main));
		}
		switch own {
			case [Nested(root)]:
				final inner = new DefaultScope(root.defaults, scope);
				final innerLocals = root.locals.length == 0 ? localScope : new LocalScope(root.locals, localScope);
				for (item in main.items) {
					switch item {
						case Include(directive): include(directive, root, inner, innerLocals, root.children);
						default:
					}
				}
				settle(root, scope, localScope);
				roots.push(root);
			default: expand(main.items, null, scope, localScope, roots);
		}
		return new Document(files, roots, ids, imports, references, resolve);
	}

	function parse(path:String, text:String):SourceFile {
		final file = new SourceFile(path, text);
		new Parser(file).document();
		files.push(file);
		for (rule in file.defaults) {
			for (reference in rule.blockReferences) references.push(reference);
		}
		for (reference in file.localBlockReferences) references.push(reference);
		return file;
	}

	function expand(items:Array<Item>, parent:Null<Block>, scope:DefaultScope, localScope:LocalScope,
			into:Array<Block>):Void {
		for (item in items) {
			switch item {
				case Nested(block):
					settle(block, scope, localScope);
					into.push(block);
				case Include(directive): include(directive, parent, scope, localScope, into);
				case Assign(_) | Let(_) | Defaults(_):
			}
		}
	}

	function settle(block:Block, scope:DefaultScope, localScope:LocalScope):Void {
		final id = block.id;
		final span = block.idSpan;
		if (id != null && span != null) {
			final other = ids.get(id);
			if (other != null) {
				final place = other.file == block.file ? "" : " in " + named(other.file.path);
				throw new ParseFailure(new Problem(span.start,
					'Duplicate block ID "#$id": ${other.title()}$place already has it',
					length: span.end - span.start, file: block.file));
			}
			ids.set(id, block);
		}
		for (reference in block.blockReferences) references.push(reference);
		final blockLocals = block.locals.length == 0 ? localScope : new LocalScope(block.locals, localScope);
		for (rule in block.defaults) {
			rule.localScope = blockLocals;
			for (reference in rule.blockReferences) references.push(reference);
		}
		block.scope = scope;
		block.localScope = blockLocals;
		expand(block.body, block, block.defaults.length == 0 ? scope : new DefaultScope(block.defaults, scope),
			blockLocals, block.children);
	}

	function include(directive:Import, parent:Null<Block>, scope:DefaultScope, localScope:LocalScope,
			into:Array<Block>):Void {
		imports.push(directive);
		final resolver = resolve;
		if (resolver == null) return;
		final target = directive.target;
		if (!relative(target)) {
			reject(directive,
				'Invalid import "$target": write a relative path with "/" between its parts');
		}
		final path = normalize(directory(directive.file.path), target);
		if (stack.contains(path)) {
			reject(directive,
				"Import cycle: " + stack.concat([path]).map(named).join(" -> "));
		}
		final home = homes.get(path);
		if (home != null) {
			// Two files may both ask for a catalog they share.
			if (home.parent == parent) return;
			reject(directive,
				'"$path" is already imported into ${home.parent?.title() ?? "the document"}: its blocks can only be in one place');
		}
		if (stack.length >= MAX_DEPTH) reject(directive, "Import nesting limit");
		homes.set(path, {parent: parent});
		final text = known.get(path) ?? switch resolver(path) {
			case Ok(found): found;
			case Err(reason): reject(directive, 'Cannot import "$path": $reason');
		}
		stack.push(path);
		final file = parse(path, text);
		final fileLocals = file.locals.length == 0 ? localScope : new LocalScope(file.locals, localScope);
		file.localScope = fileLocals;
		for (rule in file.defaults) rule.localScope = fileLocals;
		expand(file.items, parent, new DefaultScope(file.defaults, scope), fileLocals, into);
		stack.pop();
	}

	@:noReturn static function reject(directive:Import, message:String):Void {
		throw new ParseFailure(new Problem(directive.targetStart, message,
			length: directive.end - directive.targetStart, file: directive.file));
	}

	static function named(path:String):String return path == "" ? "the main document" : path;

	static function relative(target:String):Bool
		return target != "" && !target.startsWith("/") && !target.contains("\\") && !target.contains(":");

	internal static function directory(path:String):String {
		final parts = path.splitOnceLast("/");
		return parts == null ? "" : parts.before + "/";
	}

	/** `target` from `base`, a directory ending in "/" or empty, without "." and with ".." only in front. */
	static function normalize(base:String, target:String):String {
		final full = base + target;
		final parts:Array<String> = [];
		for (part in full.split("/")) {
			if (part == "" || part == ".") continue;
			if (part == ".." && parts.length > 0 && parts[parts.length - 1] != "..") parts.pop();
			else parts.push(part);
		}
		return (full.startsWith("/") ? "/" : "") + parts.join("/");
	}
}
