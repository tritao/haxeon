package compiler.ffi.clang;

import runtime.NumberText;
import std.regex.Regex;

/** One record layout reported by Clang, in bytes. */
typedef RecordLayout = {
	final size:Int;
	final align:Int;
	final offsets:Map<String, Int>;
}

/** Parser for Clang's human-readable record-layout dump. */
class ClangRecordLayouts {
	public static function parse(text:String):Map<String, RecordLayout> {
		var result:Map<String, RecordLayout> = [],
			current:Null<String> = null,
			offsets:Map<String, Int> = [],
			fieldIndent:Null<Int> = null,
			size:Null<Int> = null,
			align:Null<Int> = null;
		final record =
			Regex.compile("^\\s*[0-9]+\\s*\\|\\s(?:struct|class|union)\\s+([A-Za-z_][A-Za-z0-9_:]*)").unwrap(),
			fieldLine = Regex.compile("^\\s*([0-9]+) \\|( +)\\S.* ([A-Za-z_][A-Za-z0-9_]*)$").unwrap(),
			sizeValue = Regex.compile("sizeof=([0-9]+)").unwrap(),
			alignValue = Regex.compile("align=([0-9]+)").unwrap(),
			plainSizeLabel = Regex.compile("\\bSize:\\s*([0-9]+)").unwrap(),
			plainAlignLabel = Regex.compile("\\bAlignment:\\s*([0-9]+)").unwrap();
		for (rawLine in text.split("\n")) {
			// Clang emits CRLF on Windows. Keep the grammar host-independent.
			var line = rawLine.removeSuffix("\r");
			// A top-level marker has one space after the separator. More deeply
			// indented markers describe nested records and are fields of the
			// current record, not a new layout.
			var recordStart = record.find(line);
			if (recordStart != null) {
				current = recordStart.group(1);
				offsets = [];
				fieldIndent = null;
				size = null;
				align = null;
				continue;
			}
			if (current == null)
				continue;
			// A record's own fields share the indentation of its first field. A
			// nested record's fields follow it more deeply indented and can reuse
			// the same names, so they must not replace the enclosing offsets.
			var field = fieldLine.find(line);
			if (field != null) {
				var indent = (field.group(2) ?? "").byteLength();
				if (fieldIndent == null)
					fieldIndent = indent;
				if (indent == fieldIndent)
					offsets.set(field.group(3) ?? "", NumberText.parseIntPrefix(field.group(1)) ?? 0);
			}
			var sized = sizeValue.find(line);
			if (sized != null)
				size = NumberText.parseIntPrefix(sized.group(1));
			var aligned = alignValue.find(line);
			if (aligned != null)
				align = NumberText.parseIntPrefix(aligned.group(1));
			var plainSize = plainSizeLabel.find(line);
			if (plainSize != null)
				size = NumberText.parseIntPrefix(plainSize.group(1));
			var plainAlign = plainAlignLabel.find(line);
			if (plainAlign != null)
				align = NumberText.parseIntPrefix(plainAlign.group(1));
			if (size != null && align != null) {
				var recordSize:Int = size, recordAlign:Int = align;
				result.set(current, {size: recordSize, align: recordAlign, offsets: offsets});
				current = null;
			}
		}
		return result;
	}
}
