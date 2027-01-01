package compiler.backend.c;

import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;

/** A call an IR-inlined row went through: the function inlined there, and where it was called; `file` is "" for no place in source. */
typedef CInlineCall = {
	final name:String;
	final file:String;
	final line:Int;
}

/**
 * What the C code from column `column` on of the Haxe line `file`:`line` of a function was inlined through (ADR 0026,
 * decision 4). `column` is 0 for the first chain of a line, which covers every column before the next site's. The columns of
 * a line no site covers are of the function's own code.
 */
typedef CInlineSite = {
	final file:String;
	final line:Int;
	final column:Int;

	/** Innermost first; not empty. */
	final calls:Array<CInlineCall>;
}

/**
 * The IR inline chains of the function `CFunctionLower` is writing. A debugger's line table gives a program counter the Haxe
 * file and line of its C line, which does not say which inlined copy of that line it is in: the same helper may be inlined
 * twice into one function. The line table also gives the C column, and all of the code of a macro's arguments has the column
 * of the macro's name. So each C line of a Haxe line reached through different calls is written as `HLC_AT(line)`
 * (hlc_prelude.h) after as many spaces as the number of its chain, which gives every chain a column of its own for one byte
 * a chain. Other lines are written as they are. The chains and columns go into `image.c`'s table (`CInlineTable`).
 */
class CInlineSites {
	/** GCC records no column past 4095, so a line's chains past this many are left without columns of their own. */
	static inline final COLUMN_LIMIT = 4000;

	var active = false;
	var sources:Null<SourceAnchors> = null;

	/** The chains seen, by index, and by their text; the empty chain is 0. */
	final chains:Array<Array<CInlineCall>> = [];

	final chainTexts:Map<String, Int> = [];
	final chainOfPosition:Map<Int, Int> = [];

	/** The Haxe lines written, by index: each one's file and line, and its chains in the order first seen. */
	final lineTexts:Map<String, Int> = [];

	final files:Array<String> = [];
	final lines:Array<Int> = [];
	final lineChains:Array<Array<Int>> = [];
	var currentLine = -1;
	var currentChain = 0;

	/** Of each C line written: where it starts in the text, its Haxe line and its chain. */
	final offsets:Array<Int> = [];

	final offsetLines:Array<Int> = [];
	final offsetChains:Array<Int> = [];

	public function new() {}

	/** Starts a function; `inlined` is whether any of its rows was inlined, without which nothing is recorded. */
	public function start(inlined:Bool, anchors:SourceAnchors):Void {
		active = inlined;
		sources = anchors;
		chains.truncate(0);
		chains.push([]);
		chainTexts.clear();
		chainOfPosition.clear();
		lineTexts.clear();
		files.truncate(0);
		lines.truncate(0);
		lineChains.truncate(0);
		offsets.truncate(0);
		offsetLines.truncate(0);
		offsetChains.truncate(0);
		currentLine = -1;
		currentChain = 0;
	}

	/** The C lines written from here on are of `file`:`line`, for the row at `position`. */
	public function at(file:String, line:Int, position:IrPosition):Void {
		if (!active)
			return;
		var text = '$line:$file', found = lineTexts.get(text);
		if (found == null) {
			found = files.length;
			lineTexts.set(text, found);
			files.push(file);
			lines.push(line);
			lineChains.push([]);
		}
		currentLine = found;
		currentChain = position.isInlined() ? chainOf(position) : 0;
	}

	/** A C line starts at `offset` of the text. */
	public function startLine(offset:Int):Void {
		if (!active || currentLine < 0)
			return;
		var of = lineChains[currentLine];
		if (of.indexOf(currentChain) < 0)
			of.push(currentChain);
		offsets.push(offset);
		offsetLines.push(currentLine);
		offsetChains.push(currentChain);
	}

	function chainOf(position:IrPosition):Int {
		var known = chainOfPosition.get(position.toInt());
		if (known != null)
			return known;
		var calls:Array<CInlineCall> = [], text = "", at = position;
		while (at.isInlined()) {
			var name = IrSymbol.at(at.inlinedFunction()).name, call = at.inlinedAt(), file = "", line = 0;
			var anchors = sources;
			if (call.located() && anchors != null) {
				file = anchors.path(call.anchor());
				line = anchors.line(call.anchor()) + call.line();
			}
			calls.push({name: name, file: file, line: line});
			text += '$name\t$file\t$line\n';
			at = call;
		}
		var index = chainTexts.get(text);
		if (index == null) {
			index = chains.length;
			chainTexts.set(text, index);
			chains.push(calls);
		}
		chainOfPosition.set(position.toInt(), index);
		return index;
	}

	/**
	 * Gives the C lines of the function, which `output` has from `from` on, their columns, and returns its sites: of each Haxe
	 * line, every inlined chain it has, or null when no line has one. `scratch` holds the text while it is written again.
	 */
	public function finish(output:CText, from:Int, scratch:CText):Null<Array<CInlineSite>> {
		if (!active)
			return null;
		active = false;
		var sites:Array<CInlineSite> = [], columns:Map<Int, Int> = [], stride = chains.length;
		for (line in 0...files.length) {
			var of = lineChains[line];
			// The function's own code first: what has no column (MSVC's line tables) reads as the first.
			var own = of.indexOf(0);
			if (own > 0) {
				of.splice(own, 1);
				of.insert(0, 0);
			}
			for (position in 0...of.length) {
				var chain = of[position];
				if (position >= COLUMN_LIMIT)
					break;
				if (of.length > 1)
					columns.set(line * stride + chain, position);
				if (chain != 0)
					// The tab that starts a line is column 1, so `HLC_AT` after `position` spaces is at column `position + 2`.
					sites.push({
						file: files[line],
						line: lines[line],
						column: position == 0 ? 0 : position + 2,
						calls: chains[chain]
					});
			}
		}
		for (_ in columns) {
			rewrite(output, from, scratch, columns, stride);
			break;
		}
		return sites.length == 0 ? null : sites;
	}

	function rewrite(output:CText, from:Int, scratch:CText, columns:Map<Int, Int>, stride:Int):Void {
		scratch.clear();
		scratch.addBytes(output.storage(), from, output.length - from);
		output.truncate(from);
		var copied = 0;
		for (index in 0...offsets.length) {
			var column = columns.get(offsetLines[index] * stride + offsetChains[index]);
			if (column == null)
				continue;
			// The statement is what is between the line's tab and its newline.
			var start = offsets[index] - from + 1, end = statementEnd(scratch, start);
			if (end < 0)
				continue;
			output.addBytes(scratch.storage(), copied, start - copied);
			for (_ in 0...column)
				output.addChar(" ".code);
			output.add("HLC_AT(");
			output.addBytes(scratch.storage(), start, end - start);
			output.addChar(")".code);
			copied = end;
		}
		output.addBytes(scratch.storage(), copied, scratch.length - copied);
	}

	/**
	 * Where the line of `text` from `start` ends, or -1 when it cannot be a macro's argument: a preprocessor directive, or
	 * parentheses that do not balance on the line.
	 */
	static function statementEnd(text:CText, start:Int):Int {
		var bytes = text.storage(), at = start, depth = 0, quote = 0;
		if (at < text.length && bytes.get(at) == "#".code)
			return -1;
		while (at < text.length) {
			var code = bytes.get(at);
			if (code == "\n".code)
				break;
			if (quote != 0) {
				if (code == "\\".code)
					at++;
				else if (code == quote)
					quote = 0;
			} else if (code == "\"".code || code == "'".code)
				quote = code;
			else if (code == "(".code)
				depth++;
			else if (code == ")".code && --depth < 0)
				return -1;
			at++;
		}
		return depth == 0 && quote == 0 ? at : -1;
	}
}
