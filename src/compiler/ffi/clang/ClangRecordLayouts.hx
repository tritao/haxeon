package compiler.ffi.clang;

/** One record layout reported by Clang, in bytes. */
typedef RecordLayout = {
	final size:Int;
	final align:Int;
	final offsets:Map<String, Int>;
}

/** Parser for Clang's human-readable record-layout dump. */
@:nullSafety(Strict)
class ClangRecordLayouts {
	public static function parse(text:String):Map<String, RecordLayout> {
		var result:Map<String, RecordLayout> = [],
			current:Null<String> = null,
			offsets:Map<String, Int> = [],
			fieldIndent:Null<Int> = null,
			size:Null<Int> = null,
			align:Null<Int> = null;
		final record = ~/^\s*[0-9]+\s*\|\s(?:struct|class|union)\s+([A-Za-z_][A-Za-z0-9_:]*)/,
			fieldLine = ~/^\s*([0-9]+) \|( +)\S.* ([A-Za-z_][A-Za-z0-9_]*)$/,
			sizeValue = ~/sizeof=([0-9]+)/,
			alignValue = ~/align=([0-9]+)/,
			plainSizeLabel = ~/\bSize:\s*([0-9]+)/,
			plainAlignLabel = ~/\bAlignment:\s*([0-9]+)/;
		for (rawLine in text.split("\n")) {
			// Clang emits CRLF on Windows. Keep the grammar host-independent.
			var line = StringTools.endsWith(rawLine, "\r") ? rawLine.substring(0, rawLine.length - 1) : rawLine;
			// A top-level marker has one space after the separator. More deeply
			// indented markers describe nested records and are fields of the
			// current record, not a new layout.
			if (record.match(line)) {
				current = record.matched(1);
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
			if (fieldLine.match(line)) {
				var indent = fieldLine.matched(2).length;
				if (fieldIndent == null)
					fieldIndent = indent;
				if (indent == fieldIndent)
					offsets.set(fieldLine.matched(3), Std.parseInt(fieldLine.matched(1)) ?? 0);
			}
			if (sizeValue.match(line))
				size = Std.parseInt(sizeValue.matched(1));
			if (alignValue.match(line))
				align = Std.parseInt(alignValue.matched(1));
			if (plainSizeLabel.match(line))
				size = Std.parseInt(plainSizeLabel.matched(1));
			if (plainAlignLabel.match(line))
				align = Std.parseInt(plainAlignLabel.matched(1));
			if (size != null && align != null) {
				var recordSize:Int = size, recordAlign:Int = align;
				result.set(current, {size: recordSize, align: recordAlign, offsets: offsets});
				current = null;
			}
		}
		return result;
	}
}
