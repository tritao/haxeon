package std.document;

import std.bytes.Bytes;
import std.document.Document.Patch;
import std.json.Json;
import std.text.StringBuilder;

private typedef Addition = {source:String, verbatim:Bool}

/** Plan against the original snapshot, then rewrite surviving references in the candidate. */
internal class StructureTransaction {
	final doc:Document;
	final bytes:Bytes;
	final original:Map<Int, Block> = [];
	final removed:Map<Int, Bool> = [];
	final inserted:Map<Int, Array<Addition>> = [];
	// Transferred roots leave their old sibling list but survive reference validation.
	final transfers:Map<Int, Block> = [];
	final carried:Map<Int, Bool> = [];
	final patches:Array<Patch> = [];

	public function new(doc:Document) {
		this.doc = doc;
		bytes = Bytes.ofString(doc.source);
		for (root in doc.roots) index(root);
	}

	function index(block:Block):Void {
		original.set(block.start, block);
		for (child in block.children) index(child);
	}

	function carry(block:Block):Result<Void, Problem> {
		if (carried.exists(block.start)) return Err(new Problem(block.start, "Overlapping moves"));
		carried.set(block.start, true);
		for (child in block.children) _ = try carry(child);
		return Ok();
	}

	function append(parent:Block, source:String, verbatim:Bool):Void {
		final items = inserted.get(parent.start) ?? [];
		items.push({source: source, verbatim: verbatim});
		inserted.set(parent.start, items);
	}

	function erase(block:Block):Void {
		if (transfers.exists(block.start)) return;
		removed.set(block.start, true);
		for (child in block.children) erase(child);
	}

	function lineStart(at:Int):Int {
		var i = at;
		while (i > 0 && (bytes.get(i - 1) == 32 || bytes.get(i - 1) == 9)) i--;
		return i == 0 || bytes.get(i - 1) == 10 || bytes.get(i - 1) == 13 ? i : -1;
	}

	// Remove an otherwise empty line, but leave a trailing comment in place.
	function deletion(block:Block):Patch {
		final start = lineStart(block.start);
		if (start >= 0) {
			var end = block.end;
			while (end < bytes.length && (bytes.get(end) == 32 || bytes.get(end) == 9)) end++;
			if (end == bytes.length || bytes.get(end) == 10 || bytes.get(end) == 13) {
				if (end < bytes.length && bytes.get(end) == 13) end++;
				if (end < bytes.length && bytes.get(end) == 10) end++;
				return {start: start, end: end, text: ""};
			}
		}
		return {start: block.start, end: block.end, text: ""};
	}

	function insertion(parent:Block, items:Array<Addition>):Patch {
		final close = parent.end - 1;
		final start = lineStart(close);
		if (start < 0) return {start: close, end: close, text: " " + [for (item in items) item.source].join(" ") + " "};
		final indent = bytes.getString(start, close - start);
		final newline = start >= 2 && bytes.get(start - 2) == 13 ? "\r\n" : "\n";
		var childIndent = indent + "  ";
		if (parent.children.length > 0) {
			final child = parent.children[0].start;
			final begin = lineStart(child);
			if (begin >= 0) childIndent = bytes.getString(begin, child - begin);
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
		return {start: start, end: start, text: output.toString()};
	}

	function checkIds(node:Block):Result<Void, Problem> {
		if (node.id != null && doc.byId(node.id) != null)
			return Err(new Problem(node.start, "Inserted block reuses an existing ID"));
		for (child in node.children) _ = try checkIds(child);
		return Ok();
	}

	public function apply(changes:Array<StructureEdit>, path:Block->String,
			implicit:Null<Block->Array<String>>):Result<Document, Problem> {
		// Record moves before deleting parents, regardless of command order.
		for (change in changes) switch change {
			case Move(block, parent):
				if (original.get(block.start) != block || original.get(parent.start) != parent)
					return Err(new Problem(block.start, "Stale block"));
				if (block.id == null || doc.roots.contains(block))
					return Err(new Problem(block.start, "Move requires a non-root block with an ID"));
				_ = try carry(block);
				transfers.set(block.start, block);
			default:
		}
		for (change in changes) {
			final block = switch change {
				case Insert(b, _) | Move(_, b) | Delete(b) | Rename(b, _, _): b;
			}
			if (original.get(block.start) != block) return Err(new Problem(block.start, "Stale block"));
			if (carried.exists(block.start)) return Err(new Problem(block.start, "Overlapping move and edit"));
			switch change {
				case Move(target, parent):
					append(parent, bytes.getString(target.start, target.end - target.start), true);
				case Insert(parent, source):
					final fragment = try Document.parse(source);
					final root = fragment.roots[0];
					if (fragment.roots.length != 1 || root.start != 0 || root.end != source.byteLength())
						return Err(new Problem(0, "Insert one block without surrounding trivia"));
					_ = try checkIds(root);
					append(parent, source, false);
				case Delete(target):
					if (doc.roots.contains(target)) return Err(new Problem(target.start, "Cannot delete a root"));
					erase(target);
					patches.push(deletion(target));
				case Rename(target, index, label):
					if (index < 0 || index >= target.labelSpans.length) return Err(new Problem(target.start,
						"Missing block label"));
					final span = target.labelSpans[index];
					patches.push({start: span.start, end: span.end, text: Json.print(Text(label))});
			}
		}
		// An ancestor deletion already removes the old text of its moved descendants.
		for (target in transfers) {
			if (!patches.exists(p -> p.start <= target.start && target.end <= p.end))
				patches.push(deletion(target));
		}
		for (at => items in inserted) {
			final parent = original.get(at);
			if (parent == null || removed.exists(at)) return Err(new Problem(at, "Deleted insertion parent"));
			patches.push(insertion(parent, items));
		}
		final candidate = try doc.splice(patches);
		// Existing siblings keep their order and new children are appended. Pair by survival,
		// including anonymous blocks. Build the whole translation before handling swaps.
		final pairs:Array<{before:Block, after:Block}> = [];
		for (i in 0...doc.roots.length) pairs.push({before: doc.roots[i], after: candidate.roots[i]});
		for (target in transfers) {
			final next = candidate.byId(target.id ?? "");
			if (next == null) return Err(new Problem(target.start, "Missing moved block"));
			pairs.push({before: target, after: next});
		}
		final erased:Map<String, Bool> = [];
		for (at => block in original) if (removed.exists(at)) erased.set(path(block), true);
		final moved:Map<String, String> = [];
		final seen:Map<String, Bool> = [];
		var cursor = 0;
		while (cursor < pairs.length) {
			final pair = pairs[cursor++];
			final old = path(pair.before);
			final next = path(pair.after);
			if (seen.exists(next)) return Err(new Problem(pair.after.start, 'Duplicate block path $next'));
			seen.set(next, true);
			if (old != next) moved.set(old, next);
			var i = 0;
			for (child in pair.before.children) if (!removed.exists(child.start) && !transfers.exists(child.start)) {
				pairs.push({before: child, after: pair.after.children[i++]});
			}
		}
		final rewrites:Array<Patch> = [];
		for (pair in pairs) {
			if (implicit != null) for (ref in implicit(pair.before)) {
				final owner = ref.substring(0, ref.lastIndexOf("."));
				if (erased.exists(owner) || moved.exists(owner))
					return Err(new Problem(pair.before.start, 'Schema default still references $ref'));
			}
			for (ref in pair.after.references) {
				final owner = ref.parts.slice(0, ref.parts.length - 1).join(".");
				if (erased.exists(owner)) return Err(new Problem(ref.spans[0].start,
					'Referenced block $owner was deleted'));
				final next = moved.get(owner);
				if (next == null) continue;
				final parts = next.split(".");
				if (parts.length != ref.parts.length - 1 || ["true", "false", "null"].contains(parts[0]))
					return Err(new Problem(ref.spans[0].start, 'Cannot rewrite path to $next'));
				for (i in 0...parts.length) {
					if (!Parser.identifier(parts[i])) return Err(new Problem(ref.spans[i].start,
						'Invalid reference path $next'));
					if (ref.parts[i] != parts[i]) rewrites.push({
						start: ref.spans[i].start,
						end: ref.spans[i].end,
						text: parts[i]
					});
				}
			}
		}
		return candidate.splice(rewrites);
	}
}
