package std.document;

import std.document.Block.PathUse;
import std.document.Document.Patch;
import std.json.Json;
import std.text.StringBuilder;

private typedef Addition = {source:String, verbatim:Bool}

/** Plan against the original snapshot, then rewrite surviving references in the candidate. */
internal class StructureTransaction {
	final doc:Document;
	/** Every block of the original snapshot, parents first. */
	final original:Array<Block> = [];
	final removed:Map<Block, Bool> = [];
	final inserted:Map<Block, Array<Addition>> = [];
	// Transferred roots leave their old sibling list but survive reference validation.
	final transfers:Array<Block> = [];
	final carried:Map<Block, Bool> = [];
	/** IDs that `Identify` replaces, with the new ones. */
	final renamedIds:Map<String, String> = [];
	final patches:Array<Patch> = [];

	public function new(doc:Document) {
		this.doc = doc;
		for (root in doc.roots) index(root);
	}

	function index(block:Block):Void {
		original.push(block);
		for (child in block.children) index(child);
	}

	static function problem(block:Block, message:String):Problem
		return new Problem(block.start, message, file: block.file);

	function carry(block:Block):Result<Void, Problem> {
		if (carried.exists(block)) return Err(problem(block, "Overlapping moves"));
		carried.set(block, true);
		for (child in block.children) _ = try carry(child);
		return Ok();
	}

	function append(parent:Block, source:String, verbatim:Bool):Void {
		final items = inserted.get(parent) ?? [];
		items.push({source: source, verbatim: verbatim});
		inserted.set(parent, items);
	}

	function erase(block:Block):Void {
		if (transfers.contains(block)) return;
		removed.set(block, true);
		for (child in block.children) erase(child);
	}

	// Remove an otherwise empty line, but leave a trailing comment in place.
	static function deletion(block:Block):Patch {
		final file = block.file;
		final bytes = file.bytes;
		final start = file.lineStart(block.start);
		if (start >= 0) {
			var end = block.end;
			while (end < bytes.length && (bytes.get(end) == 32 || bytes.get(end) == 9)) end++;
			if (end == bytes.length || bytes.get(end) == 10 || bytes.get(end) == 13) {
				if (end < bytes.length && bytes.get(end) == 13) end++;
				if (end < bytes.length && bytes.get(end) == 10) end++;
				return {
					file: file,
					start: start,
					end: end,
					text: ""
				};
			}
		}
		return {
			file: file,
			start: block.start,
			end: block.end,
			text: ""
		};
	}

	static function insertion(parent:Block, items:Array<Addition>):Patch {
		final file = parent.file;
		final close = parent.end - 1;
		final start = file.lineStart(close);
		if (start < 0) {
			return {
				file: file,
				start: close,
				end: close,
				text: (file.bytes.get(close - 1) == 32 ? "" : " ") + [for (item in items) item.source].join(" ") + " "
			};
		}
		final indent = file.slice(start, close);
		final newline = start >= 2 && file.bytes.get(start - 2) == 13 ? "\r\n" : "\n";
		var childIndent = indent + "  ";
		// Children from imported files are laid out elsewhere.
		final sibling = parent.children.find(child -> child.file == file);
		if (sibling != null) {
			final begin = file.lineStart(sibling.start);
			if (begin >= 0) childIndent = file.slice(begin, sibling.start);
		}
		final output = new StringBuilder();
		for (item in items) {
			if (item.verbatim) {
				output.append(childIndent);
				output.append(item.source);
				output.append(newline);
				continue;
			}
			for (line in item.source.replace("\r\n", "\n").split("\n")) {
				output.append(childIndent);
				output.append(line);
				output.append(newline);
			}
		}
		return {
			file: file,
			start: start,
			end: start,
			text: output.toString()
		};
	}

	function checkIds(node:Block):Result<Void, Problem> {
		if (node.id != null && doc.byId(node.id) != null)
			return Err(problem(node, 'Inserted block reuses the existing ID "#${node.id}"'));
		for (child in node.children) _ = try checkIds(child);
		return Ok();
	}

	static function importing(block:Block):Bool {
		return block.body.exists(item -> switch item {
			case Include(_): true;
			case Nested(child): importing(child);
			default: false;
		});
	}

	static function identify(target:Block, id:String):Result<Patch, Problem> {
		if (!Parser.blockId(id)) return Err(problem(target, 'Invalid block ID "#$id"'));
		final span = target.idSpan;
		return Ok({
			file: target.file,
			start: span == null ? target.headerEnd : span.start,
			end: span == null ? target.headerEnd : span.end,
			text: (span == null ? " #" : "#") + id
		});
	}

	public function apply(changes:Array<StructureEdit>, path:(Block) -> String,
			implicit:Null<(Block) -> Array<String>>):Result<Document, Problem> {
		// Record moves before deleting parents, regardless of command order.
		for (change in changes) {
			switch change {
				case Move(block, parent):
					if (!doc.owns(block) || !doc.owns(parent)) return Err(problem(block, "Stale block"));
					if (block.id == null || doc.roots.contains(block))
						return Err(problem(block, "Move requires a non-root block with an ID"));
					if (importing(block)
						&& Loader.directory(block.file.path) != Loader.directory(parent.file.path)) {
						return Err(problem(block,
							"Cannot move a block with imports to another directory: their paths are relative"));
					}
					_ = try carry(block);
					transfers.push(block);
				default:
			}
		}
		for (change in changes) {
			final block = switch change {
				case Insert(b, _) | Move(_, b) | Delete(b) | Rename(b, _, _) | Identify(b, _): b;
			}
			if (!doc.owns(block)) return Err(problem(block, "Stale block"));
			if (carried.exists(block)) return Err(problem(block, "Overlapping move and edit"));
			switch change {
				case Move(target, parent): append(parent, target.file.slice(target.start, target.end), true);
				case Insert(parent, source):
					final fragment = try Document.parse(source);
					final root = fragment.roots[0];
					if (fragment.roots.length != 1 || root.start != 0 || root.end != source.byteLength())
						return Err(new Problem(0, "Insert one block without surrounding trivia"));
					_ = try checkIds(root);
					append(parent, source, false);
				case Delete(target):
					if (doc.roots.contains(target)) return Err(problem(target, "Cannot delete a root"));
					erase(target);
					patches.push(deletion(target));
				case Rename(target, index, label):
					if (index < 0
						|| index >= target.labelSpans.length) {
						return Err(problem(target, "Missing block label"));
					}
					final span = target.labelSpans[index];
					patches.push({
						file: target.file,
						start: span.start,
						end: span.end,
						text: Json.print(Text(label))
					});
				case Identify(target, id):
					patches.push(try identify(target, id));
					if (target.id != null) renamedIds.set(target.id, id);
			}
		}
		// An ancestor deletion already removes the old text of its moved descendants.
		for (target in transfers) {
			if (!patches.exists(p -> p.file == target.file && p.start <= target.start && target.end <= p.end))
				patches.push(deletion(target));
		}
		for (parent => items in inserted) {
			if (removed.exists(parent)) return Err(problem(parent, "Deleted insertion parent"));
			patches.push(insertion(parent, items));
		}
		return rewrite(try doc.splice(patches), path, implicit);
	}

	/** Point the references of surviving blocks at the new paths and IDs. */
	function rewrite(candidate:Document, path:(Block) -> String,
			implicit:Null<(Block) -> Array<String>>):Result<Document, Problem> {
		// Existing siblings keep their order and new children are appended. Pair by survival,
		// including anonymous blocks. Build the whole translation before handling swaps.
		final pairs:Array<{before:Block, after:Block}> = [];
		for (i in 0...doc.roots.length) pairs.push({before: doc.roots[i], after: candidate.roots[i]});
		for (target in transfers) {
			final next = candidate.byId(target.id ?? "");
			if (next == null) return Err(problem(target, "Missing moved block"));
			pairs.push({before: target, after: next});
		}
		// Blocks sharing a path cannot be referred to by it, so only the sole owner of one takes references along.
		final owners:Map<String, Int> = [];
		for (block in original) count(owners, path(block));
		final erased:Map<String, Bool> = [];
		final erasedIds:Map<String, Bool> = [];
		for (block in removed.keys()) {
			if (owners.get(path(block)) == 1) erased.set(path(block), true);
			if (block.id != null) erasedIds.set(block.id, true);
		}
		final moved:Map<String, String> = [];
		final claimed:Map<String, Int> = [];
		var cursor = 0;
		while (cursor < pairs.length) {
			final pair = pairs[cursor++];
			final old = path(pair.before);
			final next = path(pair.after);
			count(claimed, next);
			if (old != next && owners.get(old) == 1) moved.set(old, next);
			var i = 0;
			for (child in pair.before.children) {
				if (!removed.exists(child) && !transfers.contains(child)) {
					pairs.push({before: child, after: pair.after.children[i++]});
				}
			}
		}
		final rewrites:Array<Patch> = [];
		function followUses(pathUses:Array<PathUse>, blockRefs:Array<BlockReference>,
				file:SourceFile):Result<Void, Problem> {
			for (use in pathUses) _ = try followPath(use, file, erased, moved, claimed, rewrites);
			for (use in blockRefs) {
				final id = renamedIds.get(use.id);
				if (erasedIds.exists(use.id)) {
					return Err(new Problem(use.start,
						'Referenced block #${use.id} was deleted',
						length: use.end - use.start, file: use.file));
				}
				if (id != null) {
					rewrites.push({
						file: use.file,
						start: use.start,
						end: use.end,
						text: "#" + id
					});
				}
			}
			return Ok();
		}
		function follow(block:Block):Result<Void, Problem>
			return followUses(block.references, block.blockReferences, block.file);
		for (pair in pairs) {
			if (implicit != null) {
				for (ref in implicit(pair.before)) {
					if (ref.startsWith("#")) {
						final target = ref.removePrefix("#");
						final id = target.splitOnce(".")?.before ?? target;
						if (erasedIds.exists(id) || renamedIds.exists(id))
							return Err(problem(pair.before, 'Schema default still references $ref'));
						continue;
					}
					final owner = ref.splitOnceLast(".")?.before ?? "";
					if (erased.exists(owner) || moved.exists(owner))
						return Err(problem(pair.before, 'Schema default still references $ref'));
				}
			}
			_ = try follow(pair.after);
			for (rule in pair.after.defaults) _ = try follow(rule);
		}
		for (file in candidate.files) {
			for (rule in file.defaults) _ = try follow(rule);
			_ = try followUses(file.localReferences, file.localBlockReferences, file);
		}
		return candidate.splice(rewrites);
	}

	static function followPath(use:PathUse, file:SourceFile, erased:Map<String, Bool>, moved:Map<String, String>,
			claimed:Map<String, Int>, rewrites:Array<Patch>):Result<Void, Problem> {
		if (use.parts.length < 2) return Ok();
		function fail(message:String, part:Int = 0):Result<Void, Problem> {
			final span = use.spans[part];
			return Err(new Problem(span.start, message, length: span.end - span.start, file:));
		}
		final owner = use.parts.slice(0, use.parts.length - 1).join(".");
		if (erased.exists(owner)) return fail('Referenced block $owner was deleted');
		final next = moved.get(owner);
		if ((claimed.get(next ?? owner) ?? 0) > 1)
			return fail('Reference to ${next ?? owner} would match several blocks');
		if (next == null) return Ok();
		final parts = next.split(".");
		if (parts.length != use.parts.length - 1 || (switch parts[0] {
			case "true" | "false" | "null": true;
			default: false;
		})) {
			return fail('Cannot rewrite path to $next');
		}
		for (i in 0...parts.length) {
			if (!Parser.identifier(parts[i])) return fail('Invalid reference path $next', i);
			if (use.parts[i] != parts[i]) {
				rewrites.push({
					file: file,
					start: use.spans[i].start,
					end: use.spans[i].end,
					text: parts[i]
				});
			}
		}
		return Ok();
	}

	static function count(counts:Map<String, Int>, key:String):Void counts.set(key, (counts.get(key) ?? 0) + 1);
}
