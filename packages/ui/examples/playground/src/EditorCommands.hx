import haxeon.editor.TextDocument;

/** Resulting selection after applying an editor command. */
struct CommandSelection {
	public final anchor:Int;
	public final focus:Int;
}

/**
 * Standard IDE text-editing commands on `TextDocument`:
 * Tab/Shift+Tab indent/outdent, Ctrl+/ toggle line comment, Alt+Up/Down move lines,
 * Shift+Alt+Up/Down duplicate lines, Ctrl+Shift+K delete lines, Ctrl+D select word,
 * smart Enter auto-indent, and auto-closing pairs / smart Backspace.
 */
class EditorCommands {
	/** Indents the selected lines (or inserts `\t` when selection is collapsed). */
	public static function indent(doc:TextDocument, anchor:Int, focus:Int):CommandSelection {
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		if (s == e) {
			doc.replace(s, e, "\t");
			return CommandSelection(s + 1, s + 1);
		}
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;
		var added = 0;
		var firstAdded = 0;
		var line = lastLine;
		while (line >= firstLine) {
			final start = doc.paragraphRangeAtIndex(line).start;
			doc.replace(start, start, "\t");
			added++;
			if (line == firstLine)
				firstAdded = 1;
			line--;
		}
		return CommandSelection(s + firstAdded, e + added);
	}

	/** Outdents the current line or all lines touched by the selection. */
	public static function outdent(doc:TextDocument, anchor:Int, focus:Int):Null<CommandSelection> {
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;

		var totalRemoved = 0;
		var firstRemoved = 0;
		var line = lastLine;
		while (line >= firstLine) {
			final range = doc.paragraphRangeAtIndex(line);
			final text = doc.sliceCodepoints(range.start, range.end);
			var removeCount = 0;
			if (text.startsWith("\t")) {
				removeCount = 1;
			} else {
				var spaces = 0;
				while (spaces < 4 && spaces < text.length && text.charCodeAt(spaces) == " ".code)
					spaces++;
				removeCount = spaces;
			}
			if (removeCount > 0) {
				doc.replace(range.start, range.start + removeCount, "");
				totalRemoved += removeCount;
				if (line == firstLine)
					firstRemoved = removeCount;
			}
			line--;
		}
		if (totalRemoved == 0)
			return null;
		final firstLineStart = doc.paragraphRangeAtIndex(firstLine).start;
		final nextS = (s - firstRemoved).max(firstLineStart);
		final nextE = (e - totalRemoved).max(nextS);
		return anchor <= focus ? CommandSelection(nextS, nextE) : CommandSelection(nextE, nextS);
	}

	/** Toggles `// ` line comments on the current line or all selected lines (Ctrl+/). */
	public static function toggleLineComment(doc:TextDocument, anchor:Int, focus:Int):CommandSelection {
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;

		// Check if every non-empty line in range is already commented.
		var allCommented = true;
		var anyNonEmpty = false;
		for (line in firstLine...lastLine + 1) {
			final range = doc.paragraphRangeAtIndex(line);
			final trimmed = doc.sliceCodepoints(range.start, range.end).trim();
			if (trimmed.length == 0)
				continue;
			anyNonEmpty = true;
			if (!trimmed.startsWith("//")) {
				allCommented = false;
				break;
			}
		}
		final uncomment = anyNonEmpty && allCommented;

		var totalDelta = 0;
		var firstDelta = 0;
		var line = lastLine;
		while (line >= firstLine) {
			final range = doc.paragraphRangeAtIndex(line);
			final text = doc.sliceCodepoints(range.start, range.end);
			final indentLen = leadingWhitespaceCount(text);
			final afterIndent = text.substr(indentLen);
			if (uncomment) {
				if (afterIndent.startsWith("// ")) {
					doc.replace(range.start + indentLen, range.start + indentLen + 3, "");
					totalDelta -= 3;
					if (line == firstLine)
						firstDelta = -3;
				} else if (afterIndent.startsWith("//")) {
					doc.replace(range.start + indentLen, range.start + indentLen + 2, "");
					totalDelta -= 2;
					if (line == firstLine)
						firstDelta = -2;
				}
			} else if (afterIndent.trim().length > 0 || firstLine == lastLine) {
				doc.replace(range.start + indentLen, range.start + indentLen, "// ");
				totalDelta += 3;
				if (line == firstLine)
					firstDelta = 3;
			}
			line--;
		}
		final nextS = (s + firstDelta).max(0).min(doc.codepointCount);
		final nextE = (e + totalDelta).max(nextS).min(doc.codepointCount);
		return anchor <= focus ? CommandSelection(nextS, nextE) : CommandSelection(nextE, nextS);
	}

	/** Moves the current line or selected line block up (`delta = -1`) or down (`delta = 1`). */
	public static function moveLines(doc:TextDocument, anchor:Int, focus:Int,
			delta:Int):Null<CommandSelection> {
		final total = doc.paragraphCount();
		if (total <= 1)
			return null;
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;

		if (delta < 0) {
			if (firstLine <= 0)
				return null;
			final prevRange = doc.paragraphRangeAtIndex(firstLine - 1);
			final firstRange = doc.paragraphRangeAtIndex(firstLine);
			final lastRange = doc.paragraphRangeAtIndex(lastLine);
			final prevText = doc.sliceCodepoints(prevRange.start, prevRange.end);
			final blockText = doc.sliceCodepoints(firstRange.start, lastRange.end);
			final relS = s - firstRange.start;
			final relE = e - firstRange.start;
			final replaced = blockText + "\n" + prevText;
			doc.replace(prevRange.start, lastRange.end, replaced);
			final nextS = prevRange.start + relS;
			final nextE = prevRange.start + relE;
			return anchor <= focus ? CommandSelection(nextS, nextE) : CommandSelection(nextE, nextS);
		}
		if (lastLine >= total - 1)
			return null;
		final firstRange = doc.paragraphRangeAtIndex(firstLine);
		final lastRange = doc.paragraphRangeAtIndex(lastLine);
		final nextRange = doc.paragraphRangeAtIndex(lastLine + 1);
		final blockText = doc.sliceCodepoints(firstRange.start, lastRange.end);
		final nextText = doc.sliceCodepoints(nextRange.start, nextRange.end);
		final relS = s - firstRange.start;
		final relE = e - firstRange.start;
		final replaced = nextText + "\n" + blockText;
		doc.replace(firstRange.start, nextRange.end, replaced);
		final shift = nextText.codePointCount() + 1;
		final nextS = firstRange.start + shift + relS;
		final nextE = firstRange.start + shift + relE;
		return anchor <= focus ? CommandSelection(nextS, nextE) : CommandSelection(nextE, nextS);
	}

	/** Duplicates the current line or selected line block up (`down = false`) or down (`down = true`). */
	public static function duplicateLines(doc:TextDocument, anchor:Int, focus:Int,
			down:Bool):CommandSelection {
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;

		final firstRange = doc.paragraphRangeAtIndex(firstLine);
		final lastRange = doc.paragraphRangeAtIndex(lastLine);
		final blockText = doc.sliceCodepoints(firstRange.start, lastRange.end);
		final insertion = "\n" + blockText;
		doc.replace(lastRange.end, lastRange.end, insertion);
		if (!down)
			return CommandSelection(anchor, focus);
		final shift = insertion.codePointCount();
		return CommandSelection(anchor + shift, focus + shift);
	}

	/** Deletes the current line or all selected lines (Ctrl+Shift+K). */
	public static function deleteLines(doc:TextDocument, anchor:Int, focus:Int):CommandSelection {
		final total = doc.paragraphCount();
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final firstLine = doc.paragraphIndexAtOffset(s);
		var lastLine = doc.paragraphIndexAtOffset(e);
		if (lastLine > firstLine && doc.paragraphRangeAtIndex(lastLine).start == e)
			lastLine--;

		final firstRange = doc.paragraphRangeAtIndex(firstLine);
		final lastRange = doc.paragraphRangeAtIndex(lastLine);
		var delStart:Int = firstRange.start;
		var delEnd:Int = lastRange.end;
		if (lastLine < total - 1) {
			// Include the trailing newline after the last deleted line.
			delEnd = (delEnd + 1).min(doc.codepointCount);
		} else if (firstLine > 0) {
			// Deleting the final line(s): include the preceding newline.
			delStart = (delStart - 1).max(0);
		}
		doc.replace(delStart, delEnd, "");
		final nextPos = delStart.min(doc.codepointCount);
		return CommandSelection(nextPos, nextPos);
	}

	/** Selects the identifier under the caret (Ctrl+D). */
	public static function selectWord(doc:TextDocument, offset:Int):Null<CommandSelection> {
		final len = doc.codepointCount;
		if (len <= 0)
			return null;
		var probe = offset.max(0).min(len - 1);
		if (!isWordChar(doc.sliceCodepoints(probe, probe + 1)) && probe > 0)
			probe--;
		if (!isWordChar(doc.sliceCodepoints(probe, probe + 1)))
			return null;
		var start = probe;
		while (start > 0 && isWordChar(doc.sliceCodepoints(start - 1, start)))
			start--;
		var end = probe + 1;
		while (end < len && isWordChar(doc.sliceCodepoints(end, end + 1)))
			end++;
		return CommandSelection(start, end);
	}

	/** Smart Enter: preserves indentation, indents after `{`, and splits `{|}` across 3 lines. */
	public static function smartEnter(doc:TextDocument, anchor:Int, focus:Int):CommandSelection {
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final lineIdx = doc.paragraphIndexAtOffset(s);
		final range = doc.paragraphRangeAtIndex(lineIdx);
		final lineBefore = doc.sliceCodepoints(range.start, s);
		var indent = "";
		for (cp in lineBefore.codePoints()) {
			if (cp == "\t".code)
				indent += "\t";
			else if (cp == " ".code)
				indent += " ";
			else
				break;
		}
		final trimmedBefore = lineBefore.trim();
		final nextChar = e < doc.codepointCount ? doc.sliceCodepoints(e, e + 1) : "";
		if (trimmedBefore.endsWith("{") && nextChar == "}") {
			final middle = "\n" + indent + "\t";
			final insertion = middle + "\n" + indent;
			doc.replace(s, e, insertion);
			final caret = s + middle.codePointCount();
			return CommandSelection(caret, caret);
		}
		if (trimmedBefore.endsWith("{"))
			indent += "\t";
		final insertion = "\n" + indent;
		doc.replace(s, e, insertion);
		final caret = s + insertion.codePointCount();
		return CommandSelection(caret, caret);
	}

	/** Auto-closes `(`, `[`, `{`, `"`, `'` and skips over matching closing characters. */
	public static function tryAutoPair(doc:TextDocument, anchor:Int, focus:Int,
			inserted:String):Null<CommandSelection> {
		if (inserted.length != 1)
			return null;
		final s = anchor.min(focus).max(0).min(doc.codepointCount);
		final e = anchor.max(focus).max(0).min(doc.codepointCount);
		final nextChar = e < doc.codepointCount ? doc.sliceCodepoints(e, e + 1) : "";

		// Overtype matching closing delimiter when selection is empty.
		if (s == e && (inserted == ")" || inserted == "]" || inserted == "}" || inserted == "\"" || inserted == "'")
			&& nextChar == inserted) {
			return CommandSelection(s + 1, s + 1);
		}

		final close = switch inserted {
			case "(": ")";
			case "[": "]";
			case "{": "}";
			case "\"": "\"";
			case "'": "'";
			default: null;
		};
		if (close == null)
			return null;

		// Wrap selected text with the pair when a selection is active.
		if (s < e) {
			final selected = doc.sliceCodepoints(s, e);
			doc.replace(s, e, inserted + selected + close);
			return CommandSelection(s + 1, e + 1);
		}

		// Don't auto-close quotes/parens right before an identifier character.
		if (nextChar.length == 1 && isWordChar(nextChar))
			return null;
		doc.replace(s, e, inserted + close);
		return CommandSelection(s + 1, s + 1);
	}

	/** Smart Backspace: deletes both halves of an empty pair `()`, `[]`, `{}`, `""`, `''`. */
	public static function trySmartBackspace(doc:TextDocument, anchor:Int, focus:Int):Null<CommandSelection> {
		if (anchor != focus || anchor <= 0 || anchor >= doc.codepointCount)
			return null;
		final prev = doc.sliceCodepoints(anchor - 1, anchor);
		final next = doc.sliceCodepoints(anchor, anchor + 1);
		final isPair = (prev == "(" && next == ")")
			|| (prev == "[" && next == "]")
			|| (prev == "{" && next == "}")
			|| (prev == "\"" && next == "\"")
			|| (prev == "'" && next == "'");
		if (!isPair)
			return null;
		doc.replace(anchor - 1, anchor + 1, "");
		return CommandSelection(anchor - 1, anchor - 1);
	}

	static function leadingWhitespaceCount(text:String):Int {
		var count = 0;
		for (cp in text.codePoints()) {
			if (cp == "\t".code || cp == " ".code)
				count++;
			else
				break;
		}
		return count;
	}

	static function isWordChar(ch:String):Bool {
		if (ch.length != 1)
			return false;
		final c = ch.charCodeAt(0) ?? 0;
		return (c >= "a".code && c <= "z".code)
			|| (c >= "A".code && c <= "Z".code)
			|| (c >= "0".code && c <= "9".code)
			|| c == "_".code;
	}
}
