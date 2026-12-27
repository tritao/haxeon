package compiler.formatter;

import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** The bracket structure the annotator found, which the roles are derived from. */
typedef TokenStructure = {
	final matching:Map<Int, Int>;
	final blockOpens:Map<Int, Bool>;
	final typeArgumentOpens:Map<Int, Bool>;
	final typeArgumentCloses:Map<Int, Bool>;
}

/**
 * What each token is, decided once for the whole file and keyed by the token's source offset, so every stage asks the same question
 * the same way: the line builder (which works with the file's tokens) and the break analyzer (which works with one logical line's) no
 * longer re-derive structure from their own slices of the token list, with their own indices.
 *
 * Every role reads the file, never a line: a walk back stops where the code it asks about ends (an unmatched bracket, a `;`, a `,`), not
 * where a logical line happens to begin.
 */
class TokenRoles {
	/** Bracket offset -> the offset of the bracket that matches it: `(`, `[`, `{` and type argument `<` / `>`. */
	public final partner = new Map<Int, Int>();

	/** The `)` of an `if`, `for`, `while` or `catch` header, after which a body begins. */
	public final controlHeaderCloses = new Map<Int, Bool>();

	/** The `}` of a `do` block, after which its `while` belongs to the same statement. */
	public final doBlockCloses = new Map<Int, Bool>();

	/** The `(` of a function's parameters: `function name(`, `function new(`, `function name<T>(`, `function(`. */
	public final parameterOpens = new Map<Int, Bool>();

	/** The `:` that ends a `case ...:` or `default:` header. */
	public final caseColons = new Map<Int, Bool>();

	/** The `?` of a conditional expression (not of an optional parameter, field, or postfix `?`). */
	public final ternaryQuestions = new Map<Int, Bool>();

	/** Postfix error-propagation `?` (`expr?`), which attaches directly to the operand with no space before it. */
	public final postfixQuestions = new Map<Int, Bool>();

	/** The `:` of a conditional expression, paired with its `?`. */
	public final ternaryColons = new Map<Int, Bool>();

	/** A `:` written with a space after it: a case header's, an object field's, a conditional's. A type annotation's is not. */
	public final spacedColons = new Map<Int, Bool>();

	/** The `->` of an old-style function type, written tight (`Int->Void`); a lambda's and a new-style type's are spaced. */
	public final tightArrows = new Map<Int, Bool>();

	/** The `^` of an abstract `dimension` clause exponent (`Length^2`, `Time^-2`), written tight unlike bitwise XOR. */
	public final tightCarets = new Map<Int, Bool>();

	/** The last token of a metadata expression: `@:keep`, `@name`, `@:native("x")`. */
	public final metadataEnds = new Map<Int, Bool>();

	/** A `+` or `-` that is a sign, not an addition: `-1`, `(-x)`, `for (...) -1`. */
	public final unarySigns = new Map<Int, Bool>();

	/** Contextual prefix keywords (`async` before `(...) ->`, `await` before ` (...)`) that take a space before `(`. */
	public final spacedPrefixKeywords = new Map<Int, Bool>();

	final tokens:Array<FormatToken>;
	final syntax:TokenStructure;

	/** Indices of the code tokens, and each code token's position among them. */
	final code:Array<Int> = [];

	final position = new Map<Int, Int>();

	public static function compute(tokens:Array<FormatToken>, syntax:TokenStructure):TokenRoles
		return new TokenRoles(tokens, syntax);

	function new(tokens:Array<FormatToken>, syntax:TokenStructure) {
		this.tokens = tokens;
		this.syntax = syntax;
		for (index in 0...tokens.length)
			if (FormatTokenTools.isSyntax(tokens[index])) {
				position.set(index, code.length);
				code.push(index);
			}
		for (index => other in syntax.matching)
			partner.set(tokens[index].start, tokens[other].start);
		for (step in 0...code.length) {
			var index = code[step], token = tokens[index];
			switch kind(step) {
				case TokenKind.RightParen:
					if (keywordBefore(step, [TokenKind.If, TokenKind.For, TokenKind.While, TokenKind.Catch]))
						controlHeaderCloses.set(token.start, true);
				case TokenKind.RightBrace:
					if (keywordBefore(step, [TokenKind.Do]))
						doBlockCloses.set(token.start, true);
				case TokenKind.LeftParen:
					if (opensParameters(step))
						parameterOpens.set(token.start, true);
				case TokenKind.Question:
					// After metadata (`@:escaping ?callback:T`) or contextual `escaping` (`escaping ?callback:T`), `?` marks an optional parameter.
					if (isAfterOperandForQuestion(index)
						&& !(step > 0 && (endsMetadata(step - 1) || isEscapingModifierBeforeQuestion(step)))) {
						if (endsSafeCastOperator(step) || isPostfixQuestion(step))
							postfixQuestions.set(token.start, true);
						else
							ternaryQuestions.set(token.start, true);
					}
				case TokenKind.Plus | TokenKind.Minus:
					if (isUnary(index))
						unarySigns.set(token.start, true);
				case TokenKind.Caret:
					if (inDimensionClause(step))
						tightCarets.set(token.start, true);
				case TokenKind.Identifier:
					if (isSpacedPrefixKeyword(step))
						spacedPrefixKeywords.set(token.start, true);
				default:
			}
			if (endsMetadata(step))
				metadataEnds.set(token.start, true);
		}
		// Colons need the questions; arrows need the colons.
		for (step in 0...code.length)
			if (kind(step) == TokenKind.Colon) {
				var start = tokens[code[step]].start;
				if (SyntaxAnnotator.endsCaseHeader(tokens, code, step))
					caseColons.set(start, true);
				if (pairsWithQuestion(step))
					ternaryColons.set(start, true);
			}
		for (step in 0...code.length)
			if (kind(step) == TokenKind.Colon) {
				var start = tokens[code[step]].start;
				if (caseColons.exists(start) || colonNeedsSpace(step) || namesArgument(step))
					spacedColons.set(start, true);
			}
		for (step in 0...code.length)
			if (kind(step) == TokenKind.Arrow && step > 0 && kind(step - 1) != TokenKind.RightParen
				&& inTypePosition(step))
				tightArrows.set(tokens[code[step]].start, true);
	}

	inline function kind(step:Int):Null<TokenKind>
		return FormatTokenTools.syntaxKind(tokens[code[step]]);

	function opensTypeArguments(step:Int):Bool
		return syntax.typeArgumentOpens.exists(tokens[code[step]].start);

	function closesTypeArguments(step:Int):Bool
		return syntax.typeArgumentCloses.exists(tokens[code[step]].start);

	/** The code position of the bracket matching the one at `step`, or -1. */
	function matchOf(step:Int):Int {
		var other = syntax.matching.get(code[step]);
		if (other == null)
			return -1;
		return position.get(other) ?? -1;
	}

	/** Whether the bracket at `step` closes a group whose opener follows one of `keywords`. */
	function keywordBefore(step:Int, keywords:Array<TokenKind>):Bool {
		var open = matchOf(step);
		if (open <= 0)
			return false;
		var before = kind(open - 1);
		return before != null && keywords.indexOf(before) >= 0;
	}

	function opensParameters(step:Int):Bool {
		var before = step - 1;
		if (before >= 0 && closesTypeArguments(before)) {
			// Skip the type parameters of `function name<T>(`.
			var open = matchOf(before);
			if (open < 0)
				return false;
			before = open - 1;
		}
		// The name: an identifier, or `new` for a constructor.
		if (before >= 0 && (kind(before) == TokenKind.Identifier || kind(before) == TokenKind.New))
			before--;
		return before >= 0 && kind(before) == TokenKind.Function;
	}

	function inDimensionClause(step:Int):Bool {
		var cursor = step - 1, parenDepth = 0;
		while (cursor >= 0) {
			var k = kind(cursor);
			switch k {
				case TokenKind.RightParen:
					parenDepth++;
				case TokenKind.LeftParen:
					if (parenDepth > 0)
						parenDepth--;
					else
						return false;
				case TokenKind.LeftBrace | TokenKind.RightBrace | TokenKind.Semicolon | TokenKind.Assign
					| TokenKind.Comma | TokenKind.Colon:
					return false;
				case TokenKind.Identifier if (parenDepth == 0 && tokens[code[cursor]].text == "dimension"):
					return cursor > 0 && (kind(cursor - 1) == TokenKind.RightParen
						|| kind(cursor - 1) == TokenKind.Identifier);
				default:
			}
			cursor--;
		}
		return false;
	}

	function isSpacedPrefixKeyword(step:Int):Bool {
		if (step + 1 >= code.length || kind(step + 1) != TokenKind.LeftParen)
			return false;
		var token = tokens[code[step]];
		if (token.text == "async") {
			var close = matchOf(step + 1);
			return close >= 0 && close + 1 < code.length && kind(close + 1) == TokenKind.Arrow;
		}
		if (token.text == "await") {
			var open = tokens[code[step + 1]];
			if (token.end == open.start)
				return false;
			var close = matchOf(step + 1);
			if (close < 0 || close == step + 2)
				return false;
			var depth = 0;
			for (cursor in (step + 2)...close) {
				switch kind(cursor) {
					case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
						depth++;
					case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
						depth--;
					case TokenKind.Comma if (depth == 0):
						return false;
					default:
				}
			}
			return true;
		}
		return false;
	}

	/** Whether `escaping` right before `?` at `step` is a contextual parameter modifier rather than a ternary condition. */
	function isEscapingModifierBeforeQuestion(step:Int):Bool {
		if (step < 2 || kind(step - 1) != TokenKind.Identifier || tokens[code[step - 1]].text != "escaping")
			return false;
		var beforeEscaping = kind(step - 2);
		var startsParameter = beforeEscaping == TokenKind.LeftParen || beforeEscaping == TokenKind.Comma
			|| beforeEscaping == TokenKind.Final || beforeEscaping == TokenKind.Var
			|| endsMetadata(step - 2);
		if (!startsParameter)
			return false;
		var depth = 0, cursor = step - 2;
		while (cursor >= 0) {
			switch kind(cursor) {
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth++;
				case TokenKind.LeftBracket | TokenKind.LeftBrace:
					if (depth == 0)
						return false;
					depth--;
				case TokenKind.LeftParen:
					if (depth == 0) {
						if (parameterOpens.exists(tokens[code[cursor]].start))
							return true;
						var close = matchOf(cursor);
						return close >= 0 && close + 1 < code.length && kind(close + 1) == TokenKind.Arrow;
					}
					depth--;
				default:
			}
			cursor--;
		}
		return false;
	}

	/** `?` is ternary or postfix only right after an operand; elsewhere it marks an optional parameter or field. */
	function isAfterOperandForQuestion(index:Int):Bool {
		var previous = previousToken(index);
		if (previous < 0)
			return false;
		return switch FormatTokenTools.syntaxKind(tokens[previous]) {
			case TokenKind.Identifier, TokenKind.RightParen, TokenKind.RightBracket, TokenKind.RightBrace,
				TokenKind.Integer, TokenKind.Float, TokenKind.QuantityLiteral,
				TokenKind.StringLiteral, TokenKind.RegexLiteral, TokenKind.BoolTrue, TokenKind.BoolFalse,
				TokenKind.This, TokenKind.Increment,
				TokenKind.Decrement, TokenKind.TypeInt, TokenKind.TypeBool, TokenKind.TypeFloat, TokenKind.TypeString:
				true;
			case TokenKind.Question:
				postfixQuestions.exists(tokens[previous].start);
			default:
				false;
		};
	}

	/**
	 * Whether `?` at syntax step `step` is the one of `value as? Type` (`Parser.startsSafeCast`), which is written against its
	 * `as` as a postfix `?` is against its operand.
	 */
	function endsSafeCastOperator(step:Int):Bool {
		if (step < 2)
			return false;
		var word = tokens[code[step - 1]];
		return word.text == "as" && word.end == tokens[code[step]].start && isAfterOperandForQuestion(code[step - 1]);
	}

	/** Whether `?` at syntax step `step` (already known to follow an operand) is postfix error propagation rather than ternary. */
	function isPostfixQuestion(step:Int):Bool {
		var nextKind = step + 1 < code.length ? kind(step + 1) : TokenKind.Eof;
		if (nextKind == null)
			return true;
		var unconditional = switch nextKind {
			case TokenKind.Semicolon, TokenKind.Comma, TokenKind.RightParen, TokenKind.RightBracket,
				TokenKind.RightBrace, TokenKind.Colon, TokenKind.Eof, TokenKind.Else, TokenKind.Catch, TokenKind.In,
				TokenKind.While, TokenKind.Case, TokenKind.Default, TokenKind.Plus, TokenKind.Star, TokenKind.Slash,
				TokenKind.Percent, TokenKind.EqualEqual, TokenKind.NotEqual, TokenKind.Less, TokenKind.Greater,
				TokenKind.LessEqual, TokenKind.GreaterEqual, TokenKind.AndAnd, TokenKind.OrOr, TokenKind.Ampersand,
				TokenKind.Pipe, TokenKind.Caret, TokenKind.NullCoalesce, TokenKind.Dot, TokenKind.QuestionDot,
				TokenKind.DotDotEquals, TokenKind.Assign, TokenKind.PlusAssign, TokenKind.MinusAssign,
				TokenKind.StarAssign, TokenKind.SlashAssign, TokenKind.PercentAssign, TokenKind.AndAssign,
				TokenKind.OrAssign, TokenKind.XorAssign, TokenKind.Question, TokenKind.Arrow:
				true;
			default:
				false;
		};
		if (unconditional)
			return true;
		var ambiguous = nextKind == TokenKind.Minus || nextKind == TokenKind.LeftParen
			|| nextKind == TokenKind.LeftBracket
			|| (nextKind == TokenKind.Identifier
			&& (tokens[code[step + 1]].text == "is" || (tokens[code[step + 1]].text == "as"
			&& step + 2 < code.length && kind(step + 2) == TokenKind.Question)));
		if (!ambiguous)
			return false;
		// Count unmatched open ternary `?` operators before `step` at the same bracket depth.
		var openTernaries = 0, depth = 0, unmatchedColons = 0, back = step - 1;
		while (back >= 0) {
			switch kind(back) {
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth++;
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
					if (depth == 0)
						break;
					depth--;
				case TokenKind.Comma | TokenKind.Semicolon if (depth == 0):
					break;
				case TokenKind.Colon if (depth == 0):
					unmatchedColons++;
				case TokenKind.Question if (depth == 0 && ternaryQuestions.exists(tokens[code[back]].start)):
					if (unmatchedColons > 0)
						unmatchedColons--;
					else
						openTernaries++;
				default:
			}
			back--;
		}
		var neededColons = openTernaries + 1, colons = 0, forward = step + 1;
		depth = 0;
		while (forward < code.length) {
			var k = kind(forward++);
			if (depth > 0) {
				switch k {
					case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace: depth++;
					case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace: depth--;
					default:
				}
				continue;
			}
			switch k {
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
					depth++;
				case TokenKind.Semicolon, TokenKind.Comma, TokenKind.RightParen, TokenKind.RightBracket,
					TokenKind.RightBrace, TokenKind.Else, TokenKind.Catch, TokenKind.Case, TokenKind.Default,
					TokenKind.Eof:
					return true;
				case TokenKind.Colon:
					colons++;
					if (colons >= neededColons)
						return false;
				default:
			}
		}
		return true;
	}

	/** A sign follows something that cannot end an operand: an opener, a separator, an operator, a keyword that starts an expression. */
	function isUnary(index:Int):Bool {
		var previous = previousToken(index);
		if (previous < 0)
			return true;
		var before = tokens[previous];
		if (!FormatTokenTools.isSyntax(before))
			return false;
		var kind = FormatTokenTools.syntaxKind(before);
		// After the `)` of a control header (`for (...) -1` in a comprehension) an expression begins.
		if (kind == TokenKind.RightParen) {
			var previousStep = position.get(previous);
			return previousStep != null && keywordBefore(previousStep, [
				TokenKind.If,
				TokenKind.For,
				TokenKind.While,
				TokenKind.Catch
			]);
		}
		if (kind == TokenKind.Question)
			return !postfixQuestions.exists(before.start);
		return switch kind {
			case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace, TokenKind.RightBrace,
				TokenKind.Semicolon, TokenKind.Comma,
				TokenKind.Assign, TokenKind.Colon, TokenKind.DotDotEquals, TokenKind.Return, TokenKind.Defer,
				TokenKind.Throw,
				TokenKind.Case, TokenKind.In,
				TokenKind.Arrow, TokenKind.Else, TokenKind.Do, TokenKind.PlusAssign, TokenKind.MinusAssign,
				TokenKind.StarAssign,
				TokenKind.SlashAssign, TokenKind.PercentAssign, TokenKind.AndAssign, TokenKind.OrAssign,
				TokenKind.XorAssign:
				true;
			default:
				TokenRoles.isBinaryOperator(kind);
		};
	}

	/** The nearest token before `index` that is not whitespace or a line break (a comment counts). */
	function previousToken(index:Int):Int {
		var previous = index - 1;
		while (previous >= 0 && (tokens[previous].kind == FormatTokenKind.Whitespace
			|| tokens[previous].kind == FormatTokenKind.Newline))
			previous--;
		return previous;
	}

	function endsMetadata(step:Int):Bool {
		var cursor = step;
		if (kind(cursor) == TokenKind.RightParen) {
			var open = matchOf(cursor);
			// Arguments open right after the name; a parenthesis after a space is the expression the metadata is on.
			if (open < 1 || tokens[code[open - 1]].end != tokens[code[open]].start)
				return false;
			cursor = open - 1;
		}
		if (cursor < 0 || kind(cursor) != TokenKind.Identifier)
			return false;
		var before = cursor - 1;
		if (before >= 0 && kind(before) == TokenKind.Colon)
			before--;
		return before >= 0 && kind(before) == TokenKind.At;
	}

	/**
	 * A conditional's colon: an unmatched `?` of the same expression comes before it, at the same bracket depth, before a `,` or `;`
	 * ends the expression. Nested conditionals pair up (`a ? b : c ? d : e`).
	 */
	function pairsWithQuestion(colon:Int):Bool {
		var depth = 0, unmatchedColons = 0, step = colon - 1;
		while (step >= 0) {
			switch kind(step) {
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth++;
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
					if (depth == 0)
						return false;
					depth--;
				case TokenKind.Comma | TokenKind.Semicolon if (depth == 0):
					return false;
				case TokenKind.Colon if (depth == 0):
					unmatchedColons++;
				case TokenKind.Question if (depth == 0 && ternaryQuestions.exists(tokens[code[step]].start)):
					if (unmatchedColons == 0)
						return true;
					unmatchedColons--;
				default:
			}
			step--;
		}
		return false;
	}

	/**
	 * Whether a non-case colon is spaced: an object field's or a conditional's. Inside type arguments (`Array<{a:Int}>`) and in a
	 * typedef it annotates a type; inside an object literal (the nearest enclosing brace that is not a block) it names a field.
	 */
	/**
	 * Whether `colon` follows the name of a named argument (`f(width: 10)`): an identifier first in an argument of a call,
	 * not a parameter of a function or of an enum constructor's declaration (`Case(a:Int)`), whose colons are types.
	 */
	function namesArgument(colon:Int):Bool {
		if (colon < 2 || kind(colon - 1) != TokenKind.Identifier)
			return false;
		var open = colon - 2;
		if (kind(open) == TokenKind.Comma) {
			var depth = 0;
			open--;
			while (open >= 0) {
				if (closesTypeArguments(open))
					depth++;
				else if (opensTypeArguments(open)) {
					if (depth == 0)
						return false;
					depth--;
				} else
					switch kind(open) {
						case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
							depth++;
						case TokenKind.LeftParen if (depth == 0):
							break;
						case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
							if (depth == 0)
								return false;
							depth--;
						case TokenKind.Semicolon if (depth == 0):
							return false;
						default:
					}
				open--;
			}
		}
		if (open < 1 || kind(open) != TokenKind.LeftParen || parameterOpens.exists(tokens[code[open]].start))
			return false;
		var callee = open - 1;
		return switch kind(callee) {
			// `)` ends a callee (`f(a)(b: 1)`), but not a control header: `for (i in 0...3)(i:Float)` is a body.
			case TokenKind.RightParen: !closesControlHeader(callee);
			case TokenKind.RightBracket: true;
			case TokenKind.Identifier: !inEnumBody(callee);
			default: closesTypeArguments(callee);
		};
	}

	/** Whether the `)` at `close` ends the header of `for`, `if`, `while`, `switch` or `catch`. */
	function closesControlHeader(close:Int):Bool {
		var depth = 0, cursor = close;
		while (cursor >= 0) {
			switch kind(cursor) {
				case TokenKind.RightParen:
					depth++;
				case TokenKind.LeftParen:
					depth--;
					if (depth == 0)
						return cursor > 0 && switch kind(cursor - 1) {
							case TokenKind.For | TokenKind.If | TokenKind.While | TokenKind.Switch
								| TokenKind.Catch: true;
							default: false;
						};
				default:
			}
			cursor--;
		}
		return false;
	}

	/** Whether `step` is directly inside an enum's body, where `Name(` declares a constructor. */
	function inEnumBody(step:Int):Bool {
		var depth = 0, cursor = step - 1;
		while (cursor >= 0) {
			switch kind(cursor) {
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth++;
				case TokenKind.LeftParen | TokenKind.LeftBracket:
					if (depth == 0)
						return false;
					depth--;
				case TokenKind.LeftBrace:
					if (depth > 0)
						depth--;
					else {
						// The header before the body's brace, back to the end of the previous declaration.
						var header = cursor - 1;
						while (header >= 0) {
							switch kind(header) {
								case TokenKind.Enum:
									return true;
								case TokenKind.Semicolon | TokenKind.RightBrace | TokenKind.LeftBrace:
									return false;
								default:
							}
							header--;
						}
						return false;
					}
				default:
			}
			cursor--;
		}
		return false;
	}

	function colonNeedsSpace(colon:Int):Bool {
		// The nearest enclosing brace that is not a block, if any; the walk goes on past it, since a structure type inside type
		// arguments (`Array<{a:Int}>`) is still a type.
		var depth = 0, step = colon - 1, typeDepth = 0, objectBrace = -1;
		while (step >= 0) {
			if (closesTypeArguments(step))
				typeDepth++;
			else if (opensTypeArguments(step)) {
				if (typeDepth == 0)
					return false;
				typeDepth--;
			} else
				switch kind(step) {
					case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
						depth++;
					case TokenKind.LeftParen | TokenKind.LeftBracket:
						if (depth > 0)
							depth--;
					case TokenKind.LeftBrace:
						if (depth > 0)
							depth--;
						else {
							var start = tokens[code[step]].start;
							if (syntax.blockOpens.get(start) != false)
								// A block: the code inside it does not see the braces around it.
								break;
							if (objectBrace < 0)
								objectBrace = step;
						}
					case TokenKind.Typedef:
						return false;
					case TokenKind.Semicolon if (depth == 0):
						break;
					default:
				}
			step--;
		}
		// A brace in a type position (`function f():{a:Int}`, `var v:{a:Int}`) is a structure type, not an object literal.
		// A brace in a type position (`function f():{a:Int}`, `var v:{a:Int}`) is a structure type, not an object literal.
		if (objectBrace >= 0)
			return !(insideTypedef(objectBrace) || inTypePosition(objectBrace))
				|| ternaryColons.exists(tokens[code[colon]].start);
		return ternaryColons.exists(tokens[code[colon]].start);
	}

	/** Whether the brace at `step` is the body of a `typedef` (its fields are type annotations). */
	function insideTypedef(step:Int):Bool {
		var cursor = step - 1;
		while (cursor >= 0) {
			switch kind(cursor) {
				case TokenKind.Typedef:
					return true;
				case TokenKind.Semicolon | TokenKind.LeftBrace | TokenKind.RightBrace:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	/**
	 * Whether the token at `step` is part of a type: walking back at its bracket depth reaches a type annotation's `:`, an enclosing
	 * type argument list, or the `=` of a `typedef`, before anything that ends a type (`,`, `;`, `return`, an enclosing bracket).
	 */
	function inTypePosition(step:Int):Bool {
		var depth = 0, cursor = step - 1;
		while (cursor >= 0) {
			if (closesTypeArguments(cursor))
				depth++;
			else if (opensTypeArguments(cursor)) {
				if (depth == 0)
					return true;
				depth--;
			} else
				switch kind(cursor) {
					case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
						depth++;
					case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
						if (depth == 0)
							return false;
						depth--;
					case TokenKind.Colon if (depth == 0):
						var start = tokens[code[cursor]].start;
						return !spacedColons.exists(start);
					case TokenKind.Assign if (depth == 0):
						return cursor >= 2 && kind(cursor - 2) == TokenKind.Typedef;
					case TokenKind.Comma | TokenKind.Semicolon | TokenKind.Return if (depth == 0):
						return false;
					default:
				}
			cursor--;
		}
		return false;
	}

	public static function isBinaryOperator(kind:Null<TokenKind>):Bool
		return kind != null
			&& (kind == TokenKind.AndAnd || kind == TokenKind.OrOr || kind == TokenKind.Plus || kind == TokenKind.Minus
			|| kind == TokenKind.Star || kind == TokenKind.Slash || kind == TokenKind.Percent
			|| kind == TokenKind.Ampersand
			|| kind == TokenKind.Pipe || kind == TokenKind.Caret || kind == TokenKind.NullCoalesce
			|| kind == TokenKind.Less
			|| kind == TokenKind.Greater || kind == TokenKind.LessEqual || kind == TokenKind.GreaterEqual
			|| kind == TokenKind.EqualEqual || kind == TokenKind.NotEqual || kind == TokenKind.Assign);
}
