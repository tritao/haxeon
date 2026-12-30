import SyntaxHighlighter.SemanticTokenSpan;
import haxeon.editor.TextDocument;
import std.json.JsonObject;
import std.json.JsonValue;

/** Diagnostic severity matching LSP (`1 = Error`, `2 = Warning`, `3 = Info`, `4 = Hint`). */
enum DiagnosticLevel {
	Error;
	Warning;
	Info;
}

/** One LSP diagnostic mapped into document codepoint coordinates. */
struct LspDiagnostic {
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final severity:DiagnosticLevel;
	public final code:String;
	public final message:String;
}

/** One LSP text edit (`range` + `newText`) mapped to document codepoint offsets. */
struct LspTextEdit {
	public final start:Int;
	public final end:Int;
	public final newText:String;
}

/** One LSP folding range (`textDocument/foldingRange`) in 0-based LSP coordinates. */
struct LspFoldingRange {
	public final startLine:Int;
	public final startCharacter:Int;
	public final endLine:Int;
	public final endCharacter:Int;
	public final kind:String;
}

/** One LSP completion candidate. */
struct LspCompletionItem {
	public final label:String;
	public final insertText:String;
	public final detail:String;
	public final documentation:String;
	public final kindLabel:String;
	public final textEdit:Null<LspTextEdit> = null;
	public final additionalTextEdits:Array<LspTextEdit> = [];
	public final importHint:String = "";
	public final rawData:Null<JsonValue> = null;
}

/** Hover tooltip state anchored at a document codepoint offset. */
struct HoverInfo {
	public final offset:Int;
	public final text:String;
	public final x:Float;
	public final y:Float;
}

/** Function-call signature help state (`textDocument/signatureHelp`). */
struct SignatureHelpInfo {
	public final label:String;
	public final parameters:Array<String>;
	public final activeParameter:Int;
	public final documentation:String;
	public final activeParamDoc:String;
}

/** One same-document symbol occurrence highlight (`textDocument/documentHighlight`). */
struct LspHighlight {
	public final start:Int;
	public final end:Int;
	public final write:Bool;
}

/** One workspace text edit targeting a document URI (`codeAction` or `rename`). */
struct LspWorkspaceTextEdit {
	public final uri:String;
	public final start:Int;
	public final end:Int;
	public final newText:String;
}

/** One LSP quick-fix / code action (`textDocument/codeAction`). */
struct LspCodeAction {
	public final title:String;
	public final isPreferred:Bool;
	public final edits:Array<LspWorkspaceTextEdit>;
	public final kind:String = "quickfix";
}

/** One LSP inlay hint (`textDocument/inlayHint`) mapped to document coordinates. */
struct LspInlayHint {
	public final line:Int;
	public final column:Int;
	public final offset:Int;
	public final label:String;
	public final isType:Bool;
	public final targetUri:Null<String> = null;
	public final targetLine:Int = 0;
	public final targetCol:Int = 0;
}

/** One line in the playground Output panel. */
enum OutputLineKind {
	Stdout;
	Stderr;
	System;
}

struct OutputLine {
	public final kind:OutputLineKind;
	public final text:String;
}

/** Converts between LSP 0-based `(line, utf16Character)` positions and `TextDocument` codepoint offsets. */
class LspPositionCodec {
	public static function toOffset(doc:TextDocument, line:Int, utf16Char:Int):Int {
		final count = doc.paragraphCount();
		if (count <= 0)
			return 0;
		final clampedLine = line < 0 ? 0 : (line >= count ? count - 1 : line);
		final range = doc.paragraphRangeAtIndex(clampedLine);
		final lineUtf16Start = doc.utf16OffsetForCodepoint(range.start);
		final lineUtf16End = doc.utf16OffsetForCodepoint(range.end);
		final targetUtf16 = (lineUtf16Start + (utf16Char < 0 ? 0 : utf16Char)).min(lineUtf16End);
		final offset = doc.codepointOffsetForUtf16(targetUtf16);
		return offset < range.start ? range.start : (offset > range.end ? range.end : offset);
	}

	public static function fromOffset(doc:TextDocument, offset:Int):{line:Int, character:Int} {
		final clamped = offset < 0 ? 0 : (offset > doc.codepointCount ? doc.codepointCount : offset);
		final line = doc.paragraphIndexAtOffset(clamped);
		final range = doc.paragraphRangeAtIndex(line);
		final lineUtf16Start = doc.utf16OffsetForCodepoint(range.start);
		final posUtf16 = doc.utf16OffsetForCodepoint(clamped);
		return {line: line, character: (posUtf16 - lineUtf16Start).max(0)};
	}
}

/** Decodes LSP `semanticTokens/full` delta-encoded integer arrays into codepoint spans. */
class SemanticTokenCodec {
	public static function decode(doc:TextDocument, data:Array<JsonValue>,
			legendTypes:Array<String>):Array<SemanticTokenSpan> {
		final result:Array<SemanticTokenSpan> = [];
		var line = 0;
		var col = 0;
		var i = 0;
		while (i + 4 < data.length) {
			final dLine = data[i].asInteger()?.toInt() ?? 0;
			final dCol = data[i + 1].asInteger()?.toInt() ?? 0;
			final lenUtf16 = data[i + 2].asInteger()?.toInt() ?? 0;
			final typeIdx = data[i + 3].asInteger()?.toInt() ?? -1;
			i += 5;

			if (dLine > 0) {
				line += dLine;
				col = dCol;
			} else {
				col += dCol;
			}
			if (lenUtf16 <= 0 || typeIdx < 0 || typeIdx >= legendTypes.length)
				continue;
			final start = LspPositionCodec.toOffset(doc, line, col);
			final end = LspPositionCodec.toOffset(doc, line, col + lenUtf16);
			if (end > start)
				result.push(SemanticTokenSpan(start, end, legendTypes[typeIdx]));
		}
		return result;
	}

	public static function completionKindLabel(kind:Null<Int>):String {
		if (kind == null)
			return "sym";
		return switch kind {
			case 2: "method";
			case 3: "fn";
			case 4: "ctor";
			case 5: "field";
			case 6: "var";
			case 7: "class";
			case 8: "iface";
			case 9: "mod";
			case 10: "prop";
			case 13: "enum";
			case 14: "kw";
			case 15: "snip";
			case 20: "case";
			case 21: "const";
			case 22: "struct";
			case 25: "tparam";
			default: "item";
		};
	}

	/** Extracts plain text from an LSP `MarkupContent` or string hover/documentation value. */
	public static function extractMarkup(value:Null<JsonValue>):String {
		if (value == null)
			return "";
		final text = value.asText();
		if (text != null)
			return text;
		final obj = value.asObject();
		if (obj != null) {
			final inner = obj.string("value");
			if (inner != null)
				return inner;
		}
		final list = value.asList();
		if (list != null) {
			final parts:Array<String> = [];
			for (item in list) {
				final part = extractMarkup(item);
				if (part.length > 0)
					parts.push(part);
			}
			return parts.join("\n\n");
		}
		return "";
	}

	/** Reads an LSP `Range` object (`start`/`end` with `line`/`character`) into document codepoints. */
	public static function decodeRange(doc:TextDocument, range:Null<JsonObject>):Null<{
		start:Int,
		end:Int,
		line:Int,
		col:Int
	}> {
		if (range == null)
			return null;
		final s = range.object("start");
		final e = range.object("end");
		if (s == null || e == null)
			return null;
		final sLine = s.int("line") ?? 0;
		final sChar = s.int("character") ?? 0;
		final eLine = e.int("line") ?? sLine;
		final eChar = e.int("character") ?? sChar;
		final start = LspPositionCodec.toOffset(doc, sLine, sChar);
		final end = LspPositionCodec.toOffset(doc, eLine, eChar);
		return {start: start, end: end < start ? start : end, line: sLine, col: sChar};
	}
}
