package editor.lsp;

import compiler.core.Source.SourceFile;

/** The LSP positions of offsets asked for in order, found in one pass over the text instead of a search and a line's scan each. */
private class PositionCursor {
	final source:SourceFile;
	var offset = 0;

	public var line(default, null) = 0;

	/** In UTF-16 units, as LSP counts. */
	public var character(default, null) = 0;

	public function new(source:SourceFile)
		this.source = source;

	/** Moves to `target`; one before the last, or outside the text, is looked up on its own (`SourceFile.lspPosition`). */
	public function moveTo(target:Int):Void {
		if (source.isAscii && target >= 0 && target <= source.byteLength) {
			var foundLine = source.lineAtFrom(target, line + 1);
			offset = target;
			line = foundLine - 1;
			character = source.columnOnLine(target, foundLine) - 1;
			return;
		}
		var bytes = source.bytes;
		if (target < offset || target > bytes.length) {
			var found = source.lspPosition(target);
			offset = target;
			line = found.line;
			character = found.character;
			return;
		}
		while (offset < target) {
			var code = bytes.get(offset++);
			if (code == "\n".code) {
				line++;
				character = 0;
			} else if (code < 0x80 || code >= 0xC0)
				// A sequence counts at its first byte: two units for the four-byte ones, one for the others.
				character += code >= 0xF0 ? 2 : 1;
		}
	}
}

/** Encodes tokens added in order, by their offsets in `source`, in LSP's relative encoding. */
class SemanticTokenEncoder {
	/**
	 * What an editor's grammar colors, and better than one type each can: `final` and `return` are both keywords, and a string holds
	 * expressions. Sent to an editor that has a grammar, they would only change colors it has already shown.
	 */
	static final SYNTAX_TYPES:Map<String, Bool> = [
		"keyword" => true,
		"modifier" => true,
		"comment" => true,
		"string" => true,
		"number" => true,
		"regexp" => true,
		"operator" => true
	];
	static final TOKEN_TYPE_INDICES:Map<String, Int> = indexOfLegend(LspFeatureHandlers.SEMANTIC_TOKEN_TYPES);
	static final TOKEN_MODIFIER_BITS:Map<String, Int> = bitsOfLegend(LspFeatureHandlers.SEMANTIC_TOKEN_MODIFIERS);

	static function indexOfLegend(names:Array<String>):Map<String, Int> {
		var result:Map<String, Int> = [];
		for (index in 0...names.length)
			result.set(names[index], index);
		return result;
	}

	static function bitsOfLegend(names:Array<String>):Map<String, Int> {
		var result:Map<String, Int> = [];
		for (index in 0...names.length)
			result.set(names[index], 1 << index);
		return result;
	}

	public final data:Array<Int> = [];

	final positions:PositionCursor;
	var previousLine = 0;
	var previousCharacter = 0;

	/** Leaves out the tokens of `SYNTAX_TYPES`, for an editor that colors them itself. */
	final augments:Bool;

	public function new(source:SourceFile, augments = false) {
		positions = new PositionCursor(source);
		this.augments = augments;
	}

	/** Adds the token from `start` to `end`; one that is empty, on several lines, or of a type the legend lacks is left out. */
	public function add(start:Int, end:Int, type:String, modifiers:Array<String>):Void {
		if (augments && SYNTAX_TYPES.exists(type))
			return;
		positions.moveTo(start);
		var line = positions.line, character = positions.character;
		positions.moveTo(end);
		var length = positions.character - character,
			typeIndex = TOKEN_TYPE_INDICES.get(type);
		if (positions.line != line || length <= 0 || typeIndex == null)
			return;
		var modifierBits = 0;
		for (modifier in modifiers) {
			var bit = TOKEN_MODIFIER_BITS.get(modifier);
			if (bit != null)
				modifierBits |= bit;
		}
		data.push(line - previousLine);
		data.push(line == previousLine ? character - previousCharacter : character);
		data.push(length);
		data.push(typeIndex);
		data.push(modifierBits);
		previousLine = line;
		previousCharacter = character;
	}
}
