package std.document;

import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.text.StringBuilder;

/** One file of a variant's stack: the complete document at the bottom, or a variant that changes the layers below it. */
class VariantLayer {
	public final path:String;
	public final document:Document;
	/** What the file changes, the complete document first. Empty for that document itself. */
	public final below:Array<VariantLayer>;
	/** Paths of files imported by this layer, in load order. */
	public final imports:Array<String>;

	internal function new(path:String, document:Document, below:Array<VariantLayer>) {
		this.path = path;
		this.document = document;
		this.below = below;
		imports = [for (i in 1...document.files.length) document.files[i].path];
	}

	/** The title in the file. */
	public function label():String return document.roots[0].labels[0] ?? "";

	/** The title of a variant that is a design of its own, not an option of the document below. */
	internal function title():Null<String> return switch document.roots[0].field("title")?.expression {
		case Text(title) if (below.length > 0): title;
		default: null;
	}

	public function fileName():String return path == "" ? '"${label()}"' : Path.of(path).name();

	/** Whether the file was written knowing `other`, so that its changes take precedence over the ones there. */
	public function buildsOn(other:VariantLayer):Bool return other == this || below.contains(other);

	internal function blame(reason:String):String return path == "" ? reason : '$path: $reason';
}

struct VariantField {
	public final name:String;
	public final text:String;
	/** The file the value is from. */
	public final layer:VariantLayer;
}

/** The composed text, with the file that each byte of it is from. */
private class VariantText {
	public final out = new StringBuilder();
	final marks:Array<{start:Int, layer:VariantLayer}> = [];
	var length = 0;

	public function new() {}

	public function mark(layer:VariantLayer):Void marks.push({start: length, layer: layer});

	public function append(text:String):Void {
		out.append(text);
		length += text.byteLength();
	}

	public function layerAt(offset:Int):Null<VariantLayer> {
		var found:Null<VariantLayer> = null;
		for (mark in marks) {
			if (mark.start > offset) break;
			found = mark.layer;
		}
		return found;
	}
}

/** One block of the composed document. Expressions keep their source text. */
class VariantBlock {
	public final kind:String;
	public final labels:Array<String>;
	public final id:Null<String>;
	public final fields:Array<VariantField>;
	public final children:Array<VariantBlock>;
	/** The `defaults KIND` blocks directly inside. */
	public final defaults:Array<VariantBlock>;
	/** The file that wrote the block as a whole. */
	public final layer:VariantLayer;
	/** The files that added or removed blocks directly inside. */
	public final edits:Array<VariantLayer> = [];

	public function new(layer:VariantLayer, block:Block) {
		this.layer = layer;
		kind = block.kind;
		labels = block.labels.copy();
		id = block.id;
		fields = [for (f in block.fields) new VariantField(f.name, f.text(), layer)];
		children = [for (child in block.children) new VariantBlock(layer, child)];
		defaults = [for (rule in block.defaults) new VariantBlock(layer, rule)];
	}

	public function field(name:String):Null<VariantField> return fields.find(f -> f.name == name);

	public function assign(field:VariantField):Void {
		final at = fields.findIndex(f -> f.name == field.name);
		if (at < 0) fields.push(field);
		else fields[at] = field;
	}

	/** The list that holds the identified block, and its position there. */
	public function locate(target:String):Null<{owner:VariantBlock, at:Int}> {
		final at = children.findIndex(c -> c.id == target);
		if (at >= 0) return {owner: this, at: at};
		for (child in children) {
			final found = child.locate(target);
			if (found != null) return found;
		}
		return null;
	}

	/** The identified block, which can be this one. */
	public function find(target:String):Null<VariantBlock> {
		if (id == target) return this;
		final found = locate(target);
		return found == null ? null : found.owner.children[found.at];
	}

	/** The IDs of the block and of every block inside. */
	public function ids():Array<String> {
		final result:Array<String> = id == null ? [] : [id];
		for (child in children) {
			for (inner in child.ids()) result.push(inner);
		}
		return result;
	}

	/** A file that wrote something here and that `reader` does not build on. */
	public function stranger(reader:VariantLayer):Null<VariantLayer> {
		if (!reader.buildsOn(layer)) return layer;
		for (edit in edits) {
			if (!reader.buildsOn(edit)) return edit;
		}
		for (f in fields) {
			if (!reader.buildsOn(f.layer)) return f.layer;
		}
		for (child in children) {
			final found = child.stranger(reader);
			if (found != null) return found;
		}
		return null;
	}

	/** Whether both blocks say the same. Only blocks of one kind have an order among them. */
	public function matches(other:VariantBlock):Bool {
		if (kind != other.kind || id != other.id || labels.join("\n") != other.labels.join("\n")
			|| fields.length != other.fields.length || children.length != other.children.length
			|| !same(defaults, other.defaults)) {
			return false;
		}
		for (f in fields) {
			if (other.field(f.name)?.text != f.text) return false;
		}
		for (kind in kinds()) {
			if (!same(ofKind(kind), other.ofKind(kind))) return false;
		}
		return true;
	}

	static function same(a:Array<VariantBlock>, b:Array<VariantBlock>):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length) {
			if (!a[i].matches(b[i])) return false;
		}
		return true;
	}

	internal function kinds():Array<String> {
		final result:Array<String> = [];
		for (child in children) {
			if (!result.contains(child.kind)) result.push(child.kind);
		}
		return result;
	}

	internal function ofKind(kind:String):Array<VariantBlock> return children.filter(c -> c.kind == kind);

	/** Whether `next` differs only in what a variant can state about parts of a block it did not write. */
	internal function sameFrame(next:VariantBlock):Bool
		return kind == next.kind && labels.join("\n") == next.labels.join("\n") && same(defaults, next.defaults)
			&& same(children.filter(c -> c.id == null), next.children.filter(c -> c.id == null));

	internal function write(out:VariantText, indent:String, name:String):Void {
		out.mark(layer);
		out.append(indent + name);
		for (label in labels) out.append(" " + Json.print(Text(label)));
		if (id != null) out.append(' #$id');
		out.append(" {\n");
		for (rule in defaults) rule.write(out, indent + "  ", "defaults " + rule.kind);
		for (f in fields) {
			out.mark(f.layer);
			out.append('$indent  ${f.name} = ${f.text}\n');
		}
		for (child in children) child.write(out, indent + "  ", child.kind);
		out.append(indent + "}\n");
	}

	/** The block as a source fragment. */
	internal function fragment():Result<String, String> {
		final out = new VariantText();
		write(out, "", kind);
		final text = out.out.toString();
		final parsed = try Document.parse(text).mapErr(e -> e.describe(text));
		return Ok((try parsed.format().mapErr(e -> e.describe(text))).source.trim());
	}
}

private typedef FieldConflict = {
	final key:String;
	final first:VariantField;
	final second:VariantField;
}

/** The layers applied in order, from the complete document up. */
private class Composition {
	public final root:VariantBlock;
	/** The `defaults KIND` blocks beside the root. */
	final defaults:Array<VariantBlock>;
	final layers:Array<VariantLayer>;
	final removed:Map<String, VariantLayer> = [];
	var conflicts:Array<FieldConflict> = [];

	function new(layers:Array<VariantLayer>) {
		this.layers = layers;
		final base = layers[0];
		root = new VariantBlock(base, base.document.roots[0]);
		defaults = mergeDefaults(base);
	}

	/** Collect top-level `defaults` blocks from the base file and its imports, merging fields with earlier-file priority. */
	static function mergeDefaults(base:VariantLayer):Array<VariantBlock> {
		final result:Array<VariantBlock> = [];
		for (file in base.document.files) {
			for (rule in file.defaultBlocks()) {
				final existing = result.find(d -> d.kind == rule.kind);
				if (existing == null) {
					result.push(new VariantBlock(base, rule));
				} else {
					for (f in rule.fields) {
						if (existing.field(f.name) == null) existing.assign(new VariantField(f.name, f.text(), base));
					}
				}
			}
		}
		return result;
	}

	public static function of(layers:Array<VariantLayer>):Result<Composition, String> {
		final result = new Composition(layers);
		for (i in 1...layers.length) {
			final layer = layers[i], assigned:Map<String, Bool> = [];
			for (change in layer.document.roots[0].children)
				try result.apply(change, layer, assigned).mapErr(layer.blame);
		}
		return Ok(result);
	}

	public function disputed(key:String):Bool return conflicts.exists(c -> c.key == key);

	/** Two variants that do not build on each other can only be combined when nothing they set disagrees. */
	public function conflict():Null<String> {
		if (conflicts.length == 0) return null;
		final c = conflicts[0], a = c.first, b = c.second;
		return '${a.layer.fileName()} sets ${c.key} to ${a.text} and ${b.layer.fileName()} sets it to ${b.text}. '
			+ "Set it in the variant that combines them, or make one the base of the other";
	}

	public function text():VariantText {
		final out = new VariantText();
		for (rule in defaults) rule.write(out, "", "defaults " + rule.kind);
		root.write(out, "", root.kind);
		return out;
	}

	/** The variant that last changed the block or its values. */
	public function lastChange(id:String):Null<VariantLayer> {
		final block = root.find(id);
		if (block == null) return removed.get(id);
		var last = 0;
		for (layer in [block.layer].concat(block.edits).concat([for (f in block.fields) f.layer]))
			last = last.max(layers.indexOf(layer));
		return last == 0 ? null : layers[last];
	}

	function apply(change:Block, layer:VariantLayer, assigned:Map<String, Bool>):Result<Void, String> {
		if (change.defaults.length > 0) return Err("Changes cannot hold a defaults block");
		if (change.kind == "replace") {
			if (change.labels.length > 0 || change.fields.length > 0 || change.children.length == 0)
				return Err("replace holds only the new blocks");
			for (block in change.children) try replace(block, layer);
			return Ok();
		}
		if ((switch change.kind {
			case "set" | "add" | "remove": false;
			default: true;
		})) {
			return Err('Unknown change ${change.kind}');
		}
		if (change.labels.length != 1 || change.id != null) return Err('${change.kind} needs one target ID in quotes');
		final target = change.labels[0];
		if (change.kind == "remove") {
			if (root.id == target) return Err("The root block cannot be removed");
			if (change.fields.length > 0 || change.children.length > 0) return Err('remove "$target" must be empty');
			return remove(target, layer);
		}
		final adding = change.kind == "add";
		if (adding && (change.fields.length > 0
			|| change.children.length == 0)) {
			return Err('add "$target" holds only new blocks');
		}
		if (!adding && (change.children.length > 0
			|| change.fields.length == 0)) {
			return Err('set "$target" holds only values');
		}
		var block = root;
		if (root.id != target) {
			final found = try locate(target, change.kind, layer);
			block = found.owner.children[found.at];
		}
		if (!layer.buildsOn(block.layer)) return Err(clash(change.kind, target, block.layer));
		if (adding) {
			for (child in change.children) {
				final added = new VariantBlock(layer, child);
				try claim(added, layer, null);
				block.children.push(added);
			}
			if (!block.edits.contains(layer)) block.edits.push(layer);
			return Ok();
		}
		for (field in new VariantBlock(layer, change).fields) {
			final key = target + "." + field.name;
			if (assigned.exists(key)) return Err('$key is set twice');
			assigned.set(key, true);
			set(block, key, field);
		}
		return Ok();
	}

	function set(block:VariantBlock, key:String, field:VariantField):Void {
		final before = block.field(field.name);
		final layer = field.layer;
		if (before != null && !layer.buildsOn(before.layer)) {
			if (before.text == field.text) return;
			conflicts.push({key: key, first: before, second: field});
		} else {
			settle(layer, key);
		}
		block.assign(field);
	}

	/** A variant that builds on both sides of a conflict decides it. */
	function settle(layer:VariantLayer, key:String):Void
		conflicts = conflicts.filter(c -> c.key != key || !layer.buildsOn(c.first.layer)
			|| !layer.buildsOn(c.second.layer));

	function replace(source:Block, layer:VariantLayer):Result<Void, String> {
		final id = source.id;
		if (id == null) return Err('replace needs an #ID on ${source.kind}');
		final found = try locate(id, "replace", layer);
		final old = found.owner.children[found.at], next = new VariantBlock(layer, source);
		if (old.kind != next.kind) return Err('replace #$id must keep the kind ${old.kind}');
		final other = old.stranger(layer);
		if (other != null) return next.matches(old) ? Ok() : Err(clash("replace", id, other));
		try claim(next, layer, old);
		retire(old, layer);
		found.owner.children[found.at] = next;
		return Ok();
	}

	function remove(id:String, layer:VariantLayer):Result<Void, String> {
		final by = removed.get(id);
		if (by != null && root.find(id) == null && !layer.buildsOn(by)) return Ok();
		final found = try locate(id, "remove", layer);
		final old = found.owner.children[found.at], other = old.stranger(layer);
		if (other != null) return Err(clash("remove", id, other));
		retire(old, layer);
		found.owner.children.splice(found.at, 1);
		if (!found.owner.edits.contains(layer)) found.owner.edits.push(layer);
		return Ok();
	}

	function retire(old:VariantBlock, layer:VariantLayer):Void for (id in old.ids()) {
		removed.set(id, layer);
		final block = old.find(id);
		if (block != null) {
			for (f in block.fields) settle(layer, id + "." + f.name);
		}
	}

	/** The IDs of a new block must be free, apart from the ones of the block it replaces. */
	function claim(added:VariantBlock, layer:VariantLayer, replaced:Null<VariantBlock>):Result<Void, String> {
		for (id in added.ids()) {
			final holder = root.find(id);
			if (holder != null && replaced?.find(id) == null)
				return Err('Cannot add #$id. ${holder.layer.fileName()} already has a ${holder.kind} with that ID');
			final by = removed.get(id);
			if (holder == null && by != null && !layer.buildsOn(by)) return Err(clash("add", id, by));
		}
		return Ok();
	}

	static function clash(change:String, id:String, other:VariantLayer):String
		return 'Cannot $change #$id. ${other.fileName()} also changes it. Make one variant the base of the other';

	function locate(id:String, change:String, layer:VariantLayer):Result<{owner:VariantBlock, at:Int}, String> {
		final found = root.locate(id);
		if (found != null) return Ok(found);
		final by = removed.get(id);
		return Err(by != null && !layer.buildsOn(by) ? clash(change, id, by)
			: 'Cannot $change #$id. The base has no such block');
	}
}

/** Reads the files of a stack, each once. */
private class StackReader {
	final read:(String) -> Result<String, String>;
	final layers:Map<String, VariantLayer> = [];
	final opening:Array<String> = [];

	public function new(escaping read:(String) -> Result<String, String>) this.read = read;

	public function layer(path:String):Result<VariantLayer, String> {
		final known = layers.get(path);
		if (known != null) return Ok(known);
		if (opening.contains(path)) return Err('$path: A variant cannot build on itself');
		opening.push(path);
		final result = try parse(path, try read(path));
		_ = opening.pop();
		layers.set(path, result);
		return Ok(result);
	}

	function parse(path:String, source:String):Result<VariantLayer, String> {
		function blame(reason:String):String return path == "" ? reason : '$path: $reason';
		function describe(problem:std.document.Problem, fallback:String):String {
			final text = problem.describe(fallback);
			return problem.file != null && problem.file.path != "" ? text : blame(text);
		}
		final raw = try Document.parse(source).mapErr(e -> describe(e, source));
		final document = raw.imports.length > 0
			? try Document.parseWithImports(source, read, path).mapErr(e -> describe(e, source))
			: raw;
		final root = try DocumentVariant.variantRoot(document).mapErr(blame);
		if (root == null) {
			if (document.roots.length != 1) return Err(blame("The base needs one root block"));
			return Ok(new VariantLayer(path, document, []));
		}
		if (root.defaults.length > 0 || document.files.exists(f -> f.defaultBlocks().length > 0))
			return Err(blame("A variant cannot hold a defaults block"));
		final directory = Path.of(path).parent() ?? Path.of("."), below:Array<VariantLayer> = [];
		for (name in try DocumentVariant.sources(root).mapErr(blame)) {
			final part = try layer(directory.join(name).toString());
			final ground = part.below.length == 0 ? part : part.below[0];
			if (below.length > 0) {
				if (ground == part) return Err(blame('Overlay "$name" is a complete document, not a variant'));
				if (ground != below[0])
					return Err(blame('Overlay "$name" changes ${ground.fileName()}, not ${below[0].fileName()}'));
			}
			for (item in part.below.concat([part])) {
				if (!below.contains(item)) below.push(item);
			}
		}
		return Ok(new VariantLayer(path, document, below));
	}
}

/**
 * A small file that starts from another HXON document and changes identified blocks, together with the files it builds on.
 * It knows nothing about the kind of document. The owning kit validates the composed text exactly as it validates a document
 * written by hand.
 *
 * `base` names a complete document or another variant. `overlays` lists more variants of the same document, applied in that order.
 * A file overrides the files it builds on. Files that do not build on each other must not contradict each other.
 */
class DocumentVariant {
	/** From the complete document to the variant itself. */
	public final layers:Array<VariantLayer>;
	/** The composed document. */
	public final source:String;
	final composition:Composition;
	final text:VariantText;

	/** The file that takes the edits. */
	public var active:VariantLayer {
		get return layers[layers.length - 1];
	}

	function new(layers:Array<VariantLayer>, composition:Composition, text:VariantText) {
		this.layers = layers;
		this.composition = composition;
		this.text = text;
		source = text.out.toString();
	}

	/** Read a document, composing variants and expanding `import` statements into a single self-contained document. */
	public static function open(path:String, ?read:(String) -> Result<String, String>):Result<String, String> {
		final reader = read ?? readFile;
		final variant = try load(path, reader);
		if (variant != null) return Ok(variant.source);
		final source = try reader(path);
		final raw = try Document.parse(source).mapErr(e -> '$path: ${e.describe(source)}');
		if (raw.imports.length == 0) return Ok(source);
		final expanded = try Document.parseWithImports(source, reader, path)
			.mapErr(e -> e.file != null && e.file.path != "" ? e.describe(source) : '$path: ${e.describe(source)}');
		if (expanded.roots.length != 1) return Err('$path: Expected one root block');
		final composition = try Composition.of([new VariantLayer(path, expanded, [])]);
		return Ok(composition.text().out.toString());
	}

	/** The variant in a file with everything it builds on, or null for an ordinary document. */
	public static function load(path:String,
			?read:(String) -> Result<String, String>):Result<Null<DocumentVariant>, String> {
		final reader = read ?? readFile;
		final source = try reader(path);
		final parsed = try Document.parse(source).mapErr(e -> '$path: ${e.describe(source)}');
		if ((try variantRoot(parsed).mapErr(e -> '$path: $e')) == null) return Ok(null);
		return Ok(try build(try new StackReader(reader).layer(path)));
	}

	/** The files a variant names, its base first, or null for an ordinary document. */
	public static function sourcesOf(source:String):Result<Null<Array<String>>, String> {
		final root = try variantRoot(try Document.parse(source).mapErr(e -> e.describe(source)));
		if (root == null) return Ok(null);
		final names = try sources(root);
		return Ok(names);
	}

	/** Apply one variant to the text of its complete base, without files. */
	public static function compose(variant:String, base:String):Result<String, String> {
		final names = try sourcesOf(variant);
		if (names == null) return Err("Expected one variant block");
		if (names.length > 1) return Err("Load a variant with overlays from its file");
		final stack = try load("", path -> Ok(path == "" ? variant : base));
		return stack == null ? Err("Expected one variant block") : Ok(stack.source);
	}

	static function build(active:VariantLayer):Result<DocumentVariant, String> {
		final layers = active.below.concat([active]);
		final composition = try Composition.of(layers);
		final conflict = composition.conflict();
		if (conflict != null) return Err(active.blame(conflict));
		// The document says which option it shows on every sheet and report made from it.
		final own = active.title(), named = [for (layer in active.below) if (layer.title() != null) layer.title()];
		composition.root.labels[0] = own
			?? (named.length == 0 ? composition.root.labels[0] : named[named.length - 1]) + " · " + active.label();
		final text = composition.text(), result = new DocumentVariant(layers, composition, text);
		_ = try Document.parse(result.source).mapErr(e -> result.explain(e.describe(result.source)));
		return Ok(result);
	}

	/** What the document is made of, from the complete document up. */
	public function summary():String return [for (layer in layers) layer.label()].join(" + ");

	/** Every file path this variant depends on, including files imported by any layer, in load order. */
	public function dependencies():Array<String> {
		final seen:Map<String, Bool> = [];
		final result:Array<String> = [];
		for (layer in layers) {
			if (layer.path != "" && !seen.exists(layer.path)) {
				seen.set(layer.path, true);
				result.push(layer.path);
			}
			for (imp in layer.imports) {
				if (imp != "" && !seen.exists(imp)) {
					seen.set(imp, true);
					result.push(imp);
				}
			}
		}
		return result;
	}

	/** Every source file snapshot (layers and their imports) used to compose this variant, for change detection. */
	public function sourceFiles():Array<{path:String, text:String}> {
		final seen:Map<String, Bool> = [];
		final result:Array<{path:String, text:String}> = [];
		for (layer in layers) {
			for (file in layer.document.files) {
				final key = file.path == "" ? layer.path : file.path;
				if (key != "" && !seen.exists(key)) {
					seen.set(key, true);
					result.push({path: key, text: file.text});
				}
			}
		}
		return result;
	}

	/** Name the file behind a problem that was found in the composed text, by its position or by the first block it names. */
	public function explain(problem:String):String {
		final layer = positioned(problem) ?? named(problem);
		return layer == null ? problem : '$problem (from ${layer.fileName()})';
	}

	/**
	 * The file that gives a field of the composed document its value. `owners` are the blocks around the field, from the
	 * root to the one that holds it. A value that was edited since belongs to the active file, where saving puts it.
	 */
	public function fieldSource(owners:Array<Block>, field:Field):VariantLayer {
		var at = owners.length - 1;
		while (at > 0 && owners[at].id == null) at--;
		// Defaults beside the root block, which only the complete document can have.
		if (at < 0 || (at == 0 && owners[0].kind != composition.root.kind)) return layers[0];
		final id = owners[at].id, block = at == 0 ? composition.root : id == null ? null : composition.root.find(id);
		if (block == null) return active;
		// A block without an ID was written together with the one around it.
		if (at < owners.length - 1) return block.layer;
		final known = block.field(field.name);
		return known != null && known.text == field.text() ? known.layer : active;
	}

	function positioned(problem:String):Null<VariantLayer> {
		final parts = problem.split("(byte ");
		if (parts.length < 2) return null;
		return switch Int.parse(parts[1].split(")")[0]) {
			case Ok(offset): text.layerAt(offset);
			case Err(_): null;
		};
	}

	function named(problem:String):Null<VariantLayer> {
		final parts = problem.split("#");
		for (i in 1...parts.length) {
			final cursor = new std.text.TextCursor(parts[i]);
			final start = cursor.index();
			cursor.skipWhile(isIdCharacter);
			final layer = composition.lastChange(cursor.sliceFrom(start));
			if (layer != null) return layer;
		}
		return null;
	}

	static function isIdCharacter(c:Int):Bool return (c >= "0".code && c <= "9".code)
		|| (c >= "a".code && c <= "z".code)
		|| (c >= "A".code && c <= "Z".code) || c == "-".code || c == "_".code;

	/**
	 * The variant after an edit of its composed text. Only the active file changes, and what the edit leaves alone keeps its
	 * comments and layout there. The files below stay as they are. An edit that a variant cannot state is refused.
	 */
	public function revise(edited:String):Result<DocumentVariant, String> {
		final document = try Document.parse(edited).mapErr(e -> e.describe(edited));
		if (document.roots.length != 1) return Err("Expected one root block");
		final next = new VariantBlock(active, document.roots[0]), root = composition.root;
		if (next.kind != root.kind || next.id != root.id || next.labels.join("\n") != root.labels.join("\n"))
			return Err('The title and ID of the document belong to ${layers[0].fileName()}. Change them there');
		final change = new OverlayEdit(active.document, try Composition.of(active.below));
		final text = try change.follow(root, next);
		final result = try build(new VariantLayer(active.path, text, active.below));
		if (!result.composition.root.matches(next))
			return Err('${active.fileName()} cannot state this edit. Make it in the text of that file');
		return Ok(result);
	}

	/** The same variant, to be written beside the files it builds on. */
	public function at(path:String):Result<DocumentVariant, String> {
		if (path == active.path) return Ok(this);
		final layer = layers.find(l -> l.path == path);
		if (layer != null)
			return Err('${layer.fileName()} is part of "${active.label()}". Saving over it would lose that document');
		if (dependencies().contains(path))
			return Err('${Path.of(path).name()} is part of "${active.label()}". Saving over it would lose that document');
		final home = Path.of(active.path).parent()?.toString();
		if (Path.of(path).parent()?.toString() != home)
			return Err('Save the variant in ${home ?? "the same folder"}, beside the files it builds on');
		return build(new VariantLayer(path, active.document, active.below));
	}

	internal static function variantRoot(parsed:Document):Result<Null<Block>, String> {
		final root = parsed.roots.find(r -> r.kind == "variant");
		if (root == null) return Ok(null);
		if (parsed.roots.length != 1 || root.labels.length != 1 || root.labels[0].trim() == "")
			return Err("Expected one named variant block");
		return Ok(root);
	}

	internal static function sources(root:Block):Result<Array<String>, String> {
		final names = switch root.field("base")?.expression {
			case Text(name): [name];
			default: return Err("Expected base as a file name");
		};
		if (root.fields.exists(f -> (switch f.name {
			case "base" | "overlays" | "title": false;
			default: true;
		}))) {
			return Err("A variant sets only base, overlays and title");
		}
		switch root.field("title")?.expression {
			case null:
			case Text(title) if (title.trim() != ""):
			default: return Err("Expected title as text");
		}
		switch root.field("overlays")?.expression {
			case null:
			case Items(items): for (item in items) {
					switch item {
						case Text(name): names.push(name);
						default: return Err("Expected overlays as a list of file names");
					}
				}
			default: return Err("Expected overlays as a list of file names");
		}
		for (i in 0...names.length) {
			try checkSource(names[i]).mapErr(e -> (i == 0 ? "base " : "overlay ") + e);
			if (names.indexOf(names[i]) < i) return Err('"${names[i]}" is listed twice');
		}
		return Ok(names);
	}

	static function checkSource(source:String):Result<Void, String> {
		if (source.contains("\\") || source.contains(":")
			|| source.split("/").exists(p -> p == "" || p == "." || p == "..")) {
			return Err('requires a project-relative source: $source');
		}
		final okExt = (source.endsWith(".hxon") || source.endsWith(".hxd"))
			&& !source.endsWith(".project.hxon")
			&& !source.endsWith(".schema.hxon")
			&& !source.endsWith(".schema.hxd");
		if (!okExt) return Err('has an invalid filename: $source');
		return Ok();
	}

	static function readFile(path:String):Result<String, String>
		return Files.readText(path).mapErr(e -> 'Cannot read $path: ${e.describe()}');
}

/** Carries the differences between two composed documents over to the text of the variant on top. */
private class OverlayEdit {
	var document:Document;
	final below:Composition;
	final removals:Array<VariantBlock> = [];
	final replacements:Array<{old:VariantBlock, next:VariantBlock}> = [];
	final additions:Array<{parent:VariantBlock, block:VariantBlock}> = [];

	public function new(document:Document, below:Composition) {
		this.document = document;
		this.below = below;
	}

	public function follow(old:VariantBlock, next:VariantBlock):Result<Document, String> {
		if (!old.sameFrame(next)) return Err("A variant changes only blocks with an #ID");
		try compare(old, next);
		// Blocks can move, so the old places are cleared before the new ones are filled.
		for (block in removals) try remove(block);
		for (entry in replacements) {
			try forget(entry.old);
			try insert(document.roots[0], 'replace {\n${try entry.next.fragment()}\n}');
		}
		for (entry in additions) try add(entry.parent, entry.block);
		return Ok(document);
	}

	/** Apply the changed values, and collect the changed blocks. */
	function compare(old:VariantBlock, next:VariantBlock):Result<Void, String> {
		for (f in next.fields) {
			if (old.field(f.name)?.text != f.text) try assign(old, f);
		}
		for (f in old.fields) {
			if (next.field(f.name) == null) try clear(old, f.name);
		}
		final wanted = next.kinds();
		for (kind in old.kinds()) {
			if (!wanted.contains(kind)) wanted.push(kind);
		}
		for (kind in wanted) {
			final before = old.ofKind(kind).filter(c -> c.id != null),
				after = next.ofKind(kind).filter(c -> c.id != null);
			// Additions go last. Whatever follows a block that is not in its old order is therefore added again.
			var kept = 0, place = -1;
			while (kept < after.length) {
				final at = before.findIndex(c -> c.id == after[kept].id);
				if (at <= place || (owned(before[at]) && !before[at].sameFrame(after[kept]))) break;
				place = at;
				kept++;
			}
			for (block in before) {
				final match = after.slice(0, kept).find(c -> c.id == block.id);
				if (match == null) removals.push(block);
				else if (stated(block, match)) try compare(block, match);
				else replacements.push({old: block, next: match});
			}
			for (block in after.slice(kept)) additions.push({parent: old, block: block});
		}
		return Ok();
	}

	/** Whether changes to the block's parts can express the edit, so that it need not be written out whole. */
	function stated(old:VariantBlock, next:VariantBlock):Bool {
		if (!old.sameFrame(next)) return false;
		if (owned(old)) return true;
		final under = below.root.find(old.id ?? "");
		return old.fields.all(f -> next.field(f.name) != null || under?.field(f.name) == null);
	}

	/** The block as this file writes it, inside an `add` or a `replace`. */
	function written(block:VariantBlock):Null<Block> return document.byId(block.id ?? "");

	function owned(block:VariantBlock):Bool return written(block) != null;

	function changes(kind:String, id:Null<String>):Array<Block>
		return document.roots[0].children.filter(c -> c.kind == kind && c.labels[0] == id);

	function assign(block:VariantBlock, field:VariantField):Result<Void, String> {
		final id = block.id;
		if (id == null) return Err('${field.name} belongs to a block without an #ID');
		final sets = changes("set", id), last = sets.length == 0 ? null : sets[sets.length - 1];
		final setter = sets.find(s -> s.field(field.name) != null);
		if (setter != null) {
			// Back at the value below: nothing is left to change, unless the files below disagree about it.
			if (!owned(block) && below.root.find(id)?.field(field.name)?.text == field.text
				&& !below.disputed(id + "." + field.name)) {
				return clear(block, field.name);
			}
			return write(setter, field);
		}
		final target = written(block) ?? last;
		if (target != null) return write(target, field);
		return insert(document.roots[0], 'set ${Json.print(Text(id))} { ${field.name} = ${field.text} }');
	}

	function write(target:Block, field:VariantField):Result<Void, String> {
		document = try document.setField(target, field.name, field.text).mapErr(e -> e.describe(document.source));
		return Ok();
	}

	function clear(block:VariantBlock, name:String):Result<Void, String> {
		for (source in changes("set", block.id)) {
			final field = source.field(name);
			if (field == null) continue;
			if (source.fields.length == 1) return delete(source);
			document = try document.removeField(field).mapErr(e -> e.describe(document.source));
			break;
		}
		final field = written(block)?.field(name);
		if (field != null) document = try document.removeField(field).mapErr(e -> e.describe(document.source));
		return Ok();
	}

	function remove(block:VariantBlock):Result<Void, String> {
		final id = block.id;
		if (id == null) return Ok();
		try forget(block);
		if (below.root.find(id) == null || changes("remove", id).length > 0) return Ok();
		return insert(document.roots[0], 'remove ${Json.print(Text(id))} {}');
	}

	/** Drop what this file says about a block and the blocks inside, which no longer matters. */
	function forget(block:VariantBlock):Result<Void, String> {
		final id = block.id ?? "", under = below.root.find(id);
		final ids = under == null ? block.ids() : block.ids().concat(under.ids().filter(i -> i != id));
		for (key in ids) {
			for (kind in ["set", "add"]) {
				while (changes(kind, key).length > 0) try delete(changes(kind, key)[0]);
			}
			if (key != id) {
				while (changes("remove", key).length > 0) try delete(changes("remove", key)[0]);
			}
			final own = document.byId(key);
			if (own == null) continue;
			final holder = document.roots[0].children.find(c -> c.children.contains(own));
			try delete(holder != null && holder.children.length == 1 ? holder : own);
		}
		return Ok();
	}

	function add(parent:VariantBlock, block:VariantBlock):Result<Void, String> {
		final id = parent.id;
		if (id == null) return Err('A new ${block.kind} needs a parent with an #ID');
		final text = try block.fragment(), statements = document.roots[0].children;
		final last = statements.length == 0 ? null : statements[statements.length - 1];
		final open = last != null && last.kind == "add" && last.labels[0] == id ? last : null;
		final target = written(parent) ?? open;
		return target != null ? insert(target, text)
			: insert(document.roots[0], 'add ${Json.print(Text(id))} {\n$text\n}');
	}

	function insert(parent:Block, text:String):Result<Void, String> {
		final parsed = try Document.parse(text).mapErr(e -> e.describe(text));
		return restructure(Insert(parent, (try parsed.format().mapErr(e -> e.describe(text))).source.trim()));
	}

	function delete(block:Block):Result<Void, String> return restructure(Delete(block));

	function restructure(change:StructureEdit):Result<Void, String> {
		// Formulas name blocks of the composed document, so no path of this file is theirs.
		document = try document.restructure([change], _ -> " ").mapErr(e -> e.describe(document.source));
		return Ok();
	}
}
