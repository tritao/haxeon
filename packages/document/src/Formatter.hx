package std.document;

import std.document.Block.Item;
import std.text.StringBuilder;

private typedef Comment = {
	final start:Int;
	final end:Int;
	/** Line breaks between the token or comment before it and this one. */
	final breaks:Int;
	final line:Bool;
}

/**
 * Writes a file in its one canonical layout, which depends only on its tokens, comments and blank lines.
 *
 * A block whose braces hold a few short fields and no comment takes one line; any other has one item a line, two spaces deeper.
 * One blank line between items is kept. Expressions and comments keep their spelling, but for two things: the indentation of
 * their further lines follows the line they start on, and a list or record that closes on the line of its last element has no
 * trailing comma.
 */
internal class Formatter {
	static inline final WIDTH = 100;
	static inline final INLINE_FIELDS = 3;

	final file:SourceFile;
	final newline:String;
	final out = new StringBuilder();
	/** The indentation of the line being written. */
	var current = "";
	/** Nothing is written yet in the file or the block being written, so no blank line goes here. */
	var fresh = true;
	var empty = true;

	function new(file:SourceFile) {
		this.file = file;
		final text = file.text;
		final at = text.find("\n");
		newline = (at != null && text.startIndex().isBefore(at)
			&& text.codePointAt(text.indexBefore(at)) == "\r".code) ? "\r\n" : "\n";
	}

	public static function format(file:SourceFile):String {
		final formatter = new Formatter(file);
		final breaks = formatter.items(file.items, 0, file.bytes.length, "");
		if (breaks > 0) formatter.out.append(formatter.newline);
		return formatter.out.toString();
	}

	/** Write the items in a range of the file, and return the line breaks after the last token or comment. */
	function items(items:Array<Item>, from:Int, to:Int, prefix:String):Int {
		var cursor = from;
		for (item in items) {
			final range = extent(item);
			final gap = gap(cursor, range.start);
			final glued = comments(gap.comments, prefix) && gap.breaks == 0;
			if (glued) out.append(" ");
			else line(gap.breaks, prefix);
			write(item, prefix);
			cursor = range.end;
		}
		final gap = gap(cursor, to);
		comments(gap.comments, prefix);
		return gap.breaks;
	}

	/** Whether the last comment is a one-line block comment on a line of its own, which an item can follow. */
	function comments(comments:Array<Comment>, prefix:String):Bool {
		var glue = false;
		for (comment in comments) {
			if (comment.breaks == 0 && !empty) {
				// It stays on the line of what is before it, whose layout does not move its further lines.
				out.append(" ");
				out.append(file.slice(comment.start, comment.end));
				glue = false;
			} else {
				line(comment.breaks, prefix);
				verbatim(comment.start, comment.end);
				glue = !comment.line && !file.slice(comment.start, comment.end).contains("\n");
			}
			empty = false;
		}
		return glue;
	}

	function line(breaks:Int, prefix:String):Void {
		if (!empty) out.append(newline);
		if (breaks > 1 && !fresh) out.append(newline);
		out.append(prefix);
		current = prefix;
		fresh = false;
	}

	function write(item:Item, prefix:String):Void {
		empty = false;
		switch item {
			case Assign(field):
				if (field.plain) out.append(field.name + " = ");
				else verbatim(field.keyStart, field.start);
				reindent(value(field.start, field.end, field.trailing), field.start);
			case Let(binding):
				if (binding.plain) out.append("let " + binding.name + " = ");
				else verbatim(binding.letStart, binding.start);
				reindent(value(binding.start, binding.end, binding.trailing), binding.start);
			case Include(directive):
				if (directive.plain) out.append("import " + file.slice(directive.targetStart, directive.end));
				else verbatim(directive.start, directive.end);
			case Nested(block): this.block(block, block.kind, prefix);
			case Defaults(rule): block(rule, "defaults " + rule.kind, prefix);
		}
	}

	function block(block:Block, name:String, prefix:String):Void {
		var header = "";
		if (block.plain) {
			final parts = [name];
			for (span in block.labelSpans) parts.push(file.slice(span.start, span.end));
			if (block.id != null) parts.push("#" + block.id);
			header = parts.join(" ") + " ";
			out.append(header);
		} else {
			verbatim(block.start, block.open);
		}
		final from = block.open + 1;
		final to = block.end - 1;
		final inner = inlined(block, from, to);
		if (inner != null
			&& (inner == ""
			|| prefix.codePointCount() + header.codePointCount() + inner.codePointCount() + 4 <= WIDTH)) {
			out.append(inner == "" ? "{}" : "{ " + inner + " }");
			return;
		}
		out.append("{");
		fresh = true;
		items(block.body, from, to, prefix + "  ");
		fresh = true;
		line(1, prefix);
		out.append("}");
	}

	/** The fields on one line, or null for a block that needs more. */
	function inlined(block:Block, from:Int, to:Int):Null<String> {
		if (block.body.length > INLINE_FIELDS) return null;
		final parts:Array<String> = [];
		var cursor = from;
		for (item in block.body) {
			switch item {
				case Assign(field):
					final text = value(field.start, field.end, field.trailing);
					if (!field.plain || text.contains("\n") || text.contains("//")
						|| gap(cursor, field.keyStart).comments.length > 0) {
						return null;
					}
					parts.push(field.name + " = " + text);
					cursor = field.end;
				default: return null;
			}
		}
		return gap(cursor, to).comments.length > 0 ? null : parts.join(" ");
	}

	/** The text of an expression, less the trailing commas a closing bracket follows on the same line. */
	function value(start:Int, end:Int, trailing:Array<Field.TrailingComma>):String {
		if (trailing.length == 0) return file.slice(start, end);
		final commas = trailing.copy();
		// Nested brackets end first in the source, but were not opened first.
		commas.sort((a, b) -> std.Comparison.compare(a.comma, b.comma));
		final text = new StringBuilder();
		var cursor = start;
		for (item in commas) {
			final between = file.slice(item.comma + 1, item.close);
			if (between.contains("\n") || between.contains("\r")) continue;
			text.append(file.slice(cursor, item.comma).trimEnd());
			// Nothing but spaces: pad the closing bracket as the opening one is.
			if (between.trim() != "") text.append(between);
			else if (file.bytes.get(item.open + 1) == 32) text.append(" ");
			cursor = item.close;
		}
		text.append(file.slice(cursor, end));
		return text.toString();
	}

	/** Copy a range, moving its further lines with the line it starts on. */
	function verbatim(start:Int, end:Int):Void reindent(file.slice(start, end), start);

	/** Write text that starts at `start` in the file, moving its further lines with the line it starts on. */
	function reindent(text:String, start:Int):Void {
		if (!text.contains("\n")) {
			out.append(text);
			return;
		}
		var begin = start;
		while (begin > 0 && file.bytes.get(begin - 1) != 10) begin--;
		var indent = begin;
		while (file.bytes.get(indent) == 32 || file.bytes.get(indent) == 9) indent++;
		final old = file.slice(begin, indent);
		final lines = text.split("\n");
		out.append(lines[0]);
		for (i in 1...lines.length) {
			out.append("\n");
			out.append(lines[i].startsWith(old) ? current + lines[i].removePrefix(old) : lines[i]);
		}
	}

	/** The comments in a range that holds nothing else, and the line breaks after the last. */
	function gap(from:Int, to:Int):{comments:Array<Comment>, breaks:Int} {
		final bytes = file.bytes;
		final comments:Array<Comment> = [];
		var breaks = 0;
		var i = from;
		while (i < to) {
			final c = bytes.get(i);
			if (c != 47) {
				if (c == 10 || (c == 13 && (i + 1 == to || bytes.get(i + 1) != 10))) breaks++;
				i++;
				continue;
			}
			final start = i;
			final line = bytes.get(i + 1) == 47;
			if (line) {
				while (i < to && bytes.get(i) != 10 && bytes.get(i) != 13) i++;
			}
			else {
				i += 2;
				while (bytes.get(i) != 42 || bytes.get(i + 1) != 47) i++;
				i += 2;
			}
			var end = i;
			while (line && (bytes.get(end - 1) == 32 || bytes.get(end - 1) == 9)) end--;
			comments.push({
				start: start,
				end: end,
				breaks: breaks,
				line: line
			});
			breaks = 0;
		}
		return {comments: comments, breaks: breaks};
	}

	static function extent(item:Item):TokenRange return switch item {
		case Assign(field): {start: field.keyStart, end: field.end};
		case Let(binding): {start: binding.letStart, end: binding.end};
		case Nested(block) | Defaults(block): {start: block.start, end: block.end};
		case Include(directive): {start: directive.start, end: directive.end};
	}
}

private typedef TokenRange = {
	final start:Int;
	final end:Int;
}
