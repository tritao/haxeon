import haxeon.canvas.TextStyle.TextPaint;
import haxeon.canvas.TextStyle.TextPaintRun;
import haxeon.editor.TextDocument;
import haxeon.ui.Color;

/** One decoded LSP semantic token in document codepoint coordinates. */
struct SemanticTokenSpan {
	public final start:Int;
	public final end:Int;
	public final tokenType:String;
}

/** Matching bracket pair in document codepoint coordinates. */
struct BracketPair {
	public final open:Int;
	public final close:Int;
}

/**
 * Lightweight Haxeon syntax tokenizer merged with LSP semantic tokens (non-overlapping, sorted)
 * for `TextField.paintRunProvider`, plus simple matching-bracket lookup.
 */
class SyntaxHighlighter {
	static final KEYWORDS:Map<String, Bool> = [
		"package" => true, "import" => true, "using" => true, "as" => true,
		"class" => true, "interface" => true, "struct" => true, "enum" => true,
		"abstract" => true, "typedef" => true, "extends" => true, "implements" => true,
		"public" => true, "private" => true, "internal" => true, "static" => true,
		"inline" => true, "override" => true, "final" => true, "var" => true,
		"scoped" => true, "defer" => true, "function" => true, "new" => true,
		"return" => true, "if" => true, "else" => true, "switch" => true,
		"case" => true, "default" => true, "for" => true, "in" => true,
		"while" => true, "do" => true, "break" => true, "continue" => true,
		"try" => true, "catch" => true, "throw" => true, "cast" => true,
		"is" => true, "true" => true, "false" => true, "null" => true,
		"this" => true, "super" => true, "from" => true, "to" => true
	];

	/** Produces sorted, disjoint `TextPaintRun`s covering `[rangeStart, rangeEnd)` in document codepoints. */
	public static function paintRuns(document:TextDocument, palette:CodePalette,
			semantic:Array<SemanticTokenSpan>, semanticRevision:Int,
			rangeStart:Int, rangeEnd:Int):Array<TextPaintRun> {
		final docLen = document.codepointCount;
		final start = rangeStart < 0 ? 0 : rangeStart;
		final end = rangeEnd > docLen ? docLen : rangeEnd;
		if (end <= start)
			return [];

		// Baseline lexical tokens on the requested chunk (extended to paragraph boundaries for comments/strings).
		final firstPara = document.paragraphIndexAtOffset(start);
		final lastPara = document.paragraphIndexAtOffset(end > 0 ? end - 1 : 0);
		final scanStart = document.paragraphRangeAtIndex(firstPara).start;
		final scanEnd = document.paragraphRangeAtIndex(lastPara).end;
		final slice = document.sliceCodepoints(scanStart, scanEnd);
		final lexRuns = lexHaxeon(slice, scanStart, start, end, palette);

		if (semantic.length == 0 || semanticRevision != document.revision)
			return lexRuns;

		// Binary search first semantic token ending after `start`.
		var low = 0;
		var high = semantic.length;
		while (low < high) {
			final mid = (low + high) >> 1;
			if (semantic[mid].end <= start)
				low = mid + 1;
			else
				high = mid;
		}
		final overlay:Array<TextPaintRun> = [];
		while (low < semantic.length && semantic[low].start < end) {
			final tok = semantic[low++];
			// Lexical pass already colors string literals (with `$ident`/`${expr}` interpolations) and
			// classifies capitalized types (`Map`, `Cell`) and calls (`with(`, `get(`). Don't let a coarse
			// `string` token paint over interpolations or a fallback `variable` token downgrade them.
			if (tok.tokenType == "string" || tok.tokenType == "variable")
				continue;
			final color = palette.semanticColor(tok.tokenType);
			if (color == null)
				continue;
			final s = tok.start < start ? start : tok.start;
			final e = tok.end > end ? end : tok.end;
			if (e > s)
				overlay.push(TextPaintRun(s, e, TextPaint.colored(color)));
		}
		if (overlay.length == 0)
			return lexRuns;

		// Merge semantic overlay on top of lexical runs without overlaps.
		final merged:Array<TextPaintRun> = [];
		var idx = 0;
		for (base in lexRuns) {
			var cursor = base.start;
			while (idx < overlay.length && overlay[idx].end <= cursor)
				idx++;
			var cur = idx;
			while (cur < overlay.length && overlay[cur].start < base.end) {
				final ov = overlay[cur++];
				if (ov.start > cursor)
					merged.push(TextPaintRun(cursor, ov.start, base.paint));
				cursor = ov.end > cursor ? ov.end : cursor;
			}
			if (cursor < base.end)
				merged.push(TextPaintRun(cursor, base.end, base.paint));
		}
		for (ov in overlay)
			merged.push(ov);
		merged.sort((a, b) -> a.start - b.start);
		return merged;
	}

	static function lexHaxeon(text:String, baseOffset:Int, clipStart:Int, clipEnd:Int,
			palette:CodePalette):Array<TextPaintRun> {
		final out:Array<TextPaintRun> = [];
		// Build codepoint array for O(1) indexing over the visible chunk.
		final cps:Array<Int> = [];
		for (cp in text.codePoints())
			cps.push(cp);
		lexSlice(cps, 0, cps.length, baseOffset, clipStart, clipEnd, palette, out);
		return out;
	}

	static function lexSlice(cps:Array<Int>, from:Int, to:Int, baseOffset:Int, clipStart:Int, clipEnd:Int,
			palette:CodePalette, out:Array<TextPaintRun>):Void {
		function emit(localStart:Int, localEnd:Int, color:Color):Void {
			final s = (baseOffset + localStart).max(clipStart);
			final e = (baseOffset + localEnd).min(clipEnd);
			if (e > s)
				out.push(TextPaintRun(s, e, TextPaint.colored(color)));
		}
		var i = from;
		while (i < to) {
			final c = cps[i];
			// Line comment
			if (c == "/".code && i + 1 < to && cps[i + 1] == "/".code) {
				final s = i;
				i += 2;
				while (i < to && cps[i] != "\n".code)
					i++;
				emit(s, i, palette.comment);
				continue;
			}
			// Block comment
			if (c == "/".code && i + 1 < to && cps[i + 1] == "*".code) {
				final s = i;
				i += 2;
				while (i + 1 < to && !(cps[i] == "*".code && cps[i + 1] == "/".code))
					i++;
				if (i + 1 < to)
					i += 2;
				else
					i = to;
				emit(s, i, palette.comment);
				continue;
			}
			// Double-quoted string literal (no interpolation)
			if (c == "\"".code) {
				final s = i;
				i++;
				while (i < to && cps[i] != "\"".code && cps[i] != "\n".code) {
					if (cps[i] == "\\".code && i + 1 < to)
						i += 2;
					else
						i++;
				}
				if (i < to && cps[i] == "\"".code)
					i++;
				emit(s, i, palette.stringLit);
				continue;
			}
			// Single-quoted string literal with Haxeon `$ident` and `${expr}` interpolation
			if (c == "'".code) {
				var segStart = i;
				i++;
				while (i < to && cps[i] != "'".code && cps[i] != "\n".code) {
					if (cps[i] == "\\".code && i + 1 < to) {
						i += 2;
						continue;
					}
					if (cps[i] == "$".code && i + 1 < to) {
						final next = cps[i + 1];
						if (next == "$".code) {
							// Escaped literal `$$` stays part of the string literal.
							i += 2;
							continue;
						}
						if (next == "{".code) {
							if (i > segStart)
								emit(segStart, i, palette.stringLit);
							emit(i, i + 2, palette.keyword);
							i += 2;
							final exprStart = i;
							var depth = 1;
							while (i < to && depth > 0 && cps[i] != "\n".code) {
								final ec = cps[i];
								if (ec == "\"".code || ec == "'".code) {
									final q = ec;
									i++;
									while (i < to && cps[i] != q && cps[i] != "\n".code) {
										if (cps[i] == "\\".code && i + 1 < to)
											i += 2;
										else
											i++;
									}
									if (i < to && cps[i] == q)
										i++;
									continue;
								}
								if (ec == "{".code)
									depth++;
								else if (ec == "}".code) {
									depth--;
									if (depth == 0)
										break;
								}
								i++;
							}
							lexSlice(cps, exprStart, i, baseOffset, clipStart, clipEnd, palette, out);
							if (i < to && cps[i] == "}".code) {
								emit(i, i + 1, palette.keyword);
								i++;
							}
							segStart = i;
							continue;
						}
						if (isIdentStart(next)) {
							if (i > segStart)
								emit(segStart, i, palette.stringLit);
							emit(i, i + 1, palette.keyword);
							final idStart = i + 1;
							i += 2;
							while (i < to && isIdentContinue(cps[i]))
								i++;
							emit(idStart, i, next >= "A".code && next <= "Z".code ? palette.typeName : palette.text);
							segStart = i;
							continue;
						}
					}
					i++;
				}
				if (i < to && cps[i] == "'".code)
					i++;
				if (i > segStart)
					emit(segStart, i, palette.stringLit);
				continue;
			}
			// Number literal
			if (c >= "0".code && c <= "9".code) {
				final s = i;
				i++;
				while (i < to && (isIdentContinue(cps[i]) || cps[i] == ".".code))
					i++;
				emit(s, i, palette.numberLit);
				continue;
			}
			// Metadata / preprocessor (`@:foo` or `#if`)
			if ((c == "@".code && i + 1 < to && (cps[i + 1] == ":".code || isIdentStart(cps[i + 1])))
				|| (c == "#".code && i + 1 < to && isIdentStart(cps[i + 1]))) {
				final s = i;
				i++;
				if (i < to && cps[i] == ":".code)
					i++;
				while (i < to && isIdentContinue(cps[i]))
					i++;
				emit(s, i, palette.keyword);
				continue;
			}
			// Identifier / keyword / type name / function call
			if (isIdentStart(c)) {
				final s = i;
				i++;
				while (i < to && isIdentContinue(cps[i]))
					i++;
				final wordBuf = new std.text.StringBuilder();
				for (k in s...i)
					wordBuf.appendChar(cps[k]);
				final word = wordBuf.toString();
				if (KEYWORDS.exists(word))
					emit(s, i, palette.keyword);
				else if (c >= "A".code && c <= "Z".code)
					emit(s, i, palette.typeName);
				else if (i < to && cps[i] == "(".code)
					emit(s, i, palette.funcName);
				continue;
			}
			i++;
		}
	}

	/** Finds the matching bracket around `caret` (`()`, `{}`, `[]`), or null if none. */
	public static function matchBracket(document:TextDocument, caret:Int):Null<BracketPair> {
		final len = document.codepointCount;
		if (len == 0)
			return null;
		final candidates = [caret - 1, caret];
		for (pos in candidates) {
			if (pos < 0 || pos >= len)
				continue;
			final ch = document.sliceCodepoints(pos, pos + 1);
			final pair = switch ch {
				case "(": scanForward(document, pos, "(", ")");
				case "{": scanForward(document, pos, "{", "}");
				case "[": scanForward(document, pos, "[", "]");
				case ")": scanBackward(document, pos, "(", ")");
				case "}": scanBackward(document, pos, "{", "}");
				case "]": scanBackward(document, pos, "[", "]");
				default: null;
			};
			if (pair != null)
				return pair;
		}
		return null;
	}

	static function scanForward(doc:TextDocument, openPos:Int, open:String, close:String):Null<BracketPair> {
		final len = doc.codepointCount;
		final limit = (openPos + 4096).min(len);
		var depth = 0;
		for (i in openPos...limit) {
			final ch = doc.sliceCodepoints(i, i + 1);
			if (ch == open)
				depth++;
			else if (ch == close) {
				depth--;
				if (depth == 0)
					return BracketPair(openPos, i);
			}
		}
		return null;
	}

	static function scanBackward(doc:TextDocument, closePos:Int, open:String, close:String):Null<BracketPair> {
		final floor = (closePos - 4096).max(0);
		var depth = 0;
		var i = closePos;
		while (i >= floor) {
			final ch = doc.sliceCodepoints(i, i + 1);
			if (ch == close)
				depth++;
			else if (ch == open) {
				depth--;
				if (depth == 0)
					return BracketPair(i, closePos);
			}
			i--;
		}
		return null;
	}

	static inline function isIdentStart(c:Int):Bool
		return (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || c == "_".code;

	static inline function isIdentContinue(c:Int):Bool
		return isIdentStart(c) || (c >= "0".code && c <= "9".code);
}
