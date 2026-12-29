package compiler.formatter;

import compiler.Utf16Text;
import compiler.formatter.Boundary.BreakLayout;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.UnwrappedLine.UnwrappedLineTools;
import compiler.syntax.Token.TokenKind;

typedef LayoutLine = {
	final start:Int;
	final end:Int;
	final indent:Int;
}

typedef LineLayout = {
	final lines:Array<LayoutLine>;
	final cost:Int;
}

private typedef LayoutPath = {
	final cost:Int;
	final lines:Array<LayoutLine>;
}

/** Dynamic-programming line breaker over the annotated break opportunities. */
class LayoutSolver {
	static inline final MAX_OVERFLOW_COST = 0x3FFFFFFF;

	public static function solve(line:UnwrappedLine, boundaries:Array<Boundary>, config:FormatConfig):LineLayout {
		if (line.tokens.length == 0)
			return {lines: [], cost: 0};
		var hasHardBreak = false;
		for (boundary in boundaries)
			if (boundary.mustBreak) {
				hasHardBreak = true;
				break;
			}
		var flatWidth = 0;
		for (index in 0...line.tokens.length) {
			var token = line.tokens[index];
			if (UnwrappedLineTools.isTrailingComment(line, token))
				continue;
			if (index > 0)
				flatWidth += boundaries[index - 1].spaces;
			flatWidth += Utf16Text.length(token.text);
		}
		if (!hasHardBreak && line.indent * config.indentWidth + flatWidth <= config.lineWidth)
			return {lines: [{start: 0, end: line.tokens.length - 1, indent: line.indent}], cost: 0};
		var memo:Map<String, LayoutPath> = [];

		// `indent` is the current physical line's, `base` the indent of the element it belongs to (see BreakLayout).
		// `bases` holds the base at each open bracket still open, which its close restores.
		function solveFrom(start:Int, indent:Int, base:Int, bases:Array<Int>):LayoutPath {
			var key = start + ":" + indent + ":" + base + ":" + bases.join(",");
			var cached = memo.get(key);
			if (cached != null)
				return cached;
			var best:Null<LayoutPath> = null;
			// A comment that trails code is not measured: it stays on its line whatever the width (BreakAnalyzer), so counting it would only
			// make the solver break the code before it to make room it cannot get.
			var width = 0;
			for (end in start...line.tokens.length) {
				var token = line.tokens[end];
				if (!UnwrappedLineTools.isTrailingComment(line, token)) {
					if (end > start)
						width += boundaries[end - 1].spaces;
					width += Utf16Text.length(token.text);
				}
				var columns = indent * config.indentWidth + width,
					overflow = columns > config.lineWidth ? columns - config.lineWidth : 0,
					localCost = overflow == 0 ? 0 : (overflow > 1000 ? MAX_OVERFLOW_COST : 1000 * overflow * overflow);
				if (end == line.tokens.length - 1) {
					var terminal:LayoutPath = {cost: localCost, lines: [{start: start, end: end, indent: indent}]};
					best = choose(best, terminal);
					break;
				}
				var boundary = boundaries[end];
				if (boundary.mustBreak || boundary.canBreak) {
					var placed = place(boundary.layout, indent, base, bases, line, config),
						next = solveFrom(end + 1, placed.indent, placed.base, placed.bases),
						combined:Array<LayoutLine> = [{start: start, end: end, indent: indent}];
					combined = combined.concat(next.lines);
					var totalCost = localCost >= MAX_OVERFLOW_COST || next.cost >= MAX_OVERFLOW_COST
						? MAX_OVERFLOW_COST
						: (localCost + boundary.penalty > MAX_OVERFLOW_COST - next.cost
						? MAX_OVERFLOW_COST : localCost + boundary.penalty + next.cost);
					var candidate:LayoutPath = {
						cost: totalCost,
						lines: combined
					};
					best = choose(best, candidate);
				}
				if (boundary.mustBreak)
					break;
			}
			if (best == null)
				best = {cost: MAX_OVERFLOW_COST, lines: [{start: start, end: line.tokens.length - 1, indent: indent}]};
			memo.set(key, best);
			return best;
		}

		var result = solveFrom(0, line.indent, line.indent, []);
		return {lines: result.lines, cost: result.cost};
	}

	/** The cheaper layout; on a tie the one found later, which breaks later, so a wrapped list fills its first line. */
	static function choose(current:Null<LayoutPath>, candidate:LayoutPath):LayoutPath {
		if (current == null || candidate.cost <= current.cost)
			return candidate;
		return current;
	}

	/**
	 * The indent of the line after a break, the base of the element it starts, and the bases of the brackets still open. A close
	 * restores the base its open saw, so a group opened on a wrapped line (`f(a,` then `b, [` ... `]`) leaves the elements after it
	 * at their own level, not at the wrap's.
	 */
	static function place(layout:BreakLayout, indent:Int, base:Int, bases:Array<Int>, line:UnwrappedLine,
			config:FormatConfig):{
				indent:Int,
				base:Int,
				bases:Array<Int>
			} {
		var levels = FormatConfigTools.continuationLevels(config);
		return switch layout {
			case Wrap(count): {indent: base + count * levels, base: base, bases: bases};
			case Open: {indent: indent + levels, base: indent + levels, bases: bases.concat([base])};
			case Separator: {indent: base, base: base, bases: bases};
			case Close:
				var closing = Std.int(Math.max(line.indent, base - levels));
				{
					indent: closing, base: bases.length > 0 ? bases[bases.length - 1] : closing,
					bases: bases.slice(0, bases.length - 1)
				};
			case At(fixed): {indent: fixed, base: fixed, bases: bases};
		};
	}
}
