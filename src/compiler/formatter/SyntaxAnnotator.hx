package compiler.formatter;

import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

enum FormatNodeKind {
	Block;
	Parenthesized;
	ParameterList;
	ArgumentList;
	Call;
	ArrayLiteral;
	ObjectLiteral;
	TypeArgumentList;
	BinaryExpression;
	ConditionalExpression;
	Assignment;
	MemberChain;
	Condition;
}

typedef FormatNode = {
	final kind:FormatNodeKind;
	final start:Int;
	final end:Int;
	final parent:Null<Int>;
}

typedef SyntaxInfo = {
	final nodes:Array<FormatNode>;
	final matching:Map<Int, Int>;
	final blockOpens:Map<Int, Bool>;
	final blockCloses:Map<Int, Bool>;

	/** Source offsets of the `<` that open type argument lists, and of the `>` that close them. */
	final typeArgumentOpens:Map<Int, Bool>;

	final typeArgumentCloses:Map<Int, Bool>;

	/** Source offsets of the commas that separate the fields of a declaration list. */
	final declarationCommas:Map<Int, Bool>;

	/** What each token is (TokenRoles), decided once for the file. */
	final roles:TokenRoles;
}

private typedef OpenNode = {
	final tokenIndex:Int;
	final kind:FormatNodeKind;
	final block:Bool;
	final declarations:Bool;
}

/** Adds just enough CST-like structure for formatting decisions. */
class SyntaxAnnotator {
	public static function annotate(tokens:Array<FormatToken>):SyntaxInfo {
		var nodes:Array<FormatNode> = [],
			matching:Map<Int, Int> = [],
			blockOpens:Map<Int, Bool> = [],
			blockCloses:Map<Int, Bool> = [],
			stack:Array<OpenNode> = [],
			syntaxIndexes:Array<Int> = [],
			typeArguments = TypeArguments.find(tokens);
		var typeArgumentOpens:Map<Int, Bool> = [],
			typeArgumentCloses:Map<Int, Bool> = [],
			declarationCommas:Map<Int, Bool> = [],
			// Type argument lists open around the current token: their commas separate types, never declarations.
			typeArgumentDepth = 0;

		for (index in 0...tokens.length)
			if (FormatTokenTools.isSyntax(tokens[index]))
				syntaxIndexes.push(index);

		for (position in 0...syntaxIndexes.length) {
			var index = syntaxIndexes[position],
				token = tokens[index],
				kind = FormatTokenTools.syntaxKind(token);
			if (kind == null)
				continue;
			switch kind {
				case TokenKind.LeftBrace:
					var block = isBlockOpen(tokens, syntaxIndexes, position),
						nodeKind = block ? FormatNodeKind.Block : FormatNodeKind.ObjectLiteral;
					blockOpens.set(token.start, block);
					stack.push({
						tokenIndex: index,
						kind: nodeKind,
						block: block,
						declarations: block && isDeclarationList(tokens, syntaxIndexes, position)
					});
				case TokenKind.LeftParen:
					var parenthesisKind = parenthesisKind(tokens, syntaxIndexes, position);
					stack.push({tokenIndex: index, kind: parenthesisKind, block: false, declarations: false});
				case TokenKind.LeftBracket:
					var previous = previousKind(tokens, syntaxIndexes, position),
						array = previous == null || previous == TokenKind.Assign || previous == TokenKind.Return
							|| previous == TokenKind.Comma
							|| previous == TokenKind.LeftParen || previous == TokenKind.LeftBracket;
					stack.push({
						tokenIndex: index,
						kind: array ? FormatNodeKind.ArrayLiteral : FormatNodeKind.Parenthesized,
						block: false,
						declarations: false
					});
				case TokenKind.Less:
					var close = typeArguments.opens.get(index);
					if (close != null) {
						var closeIndex:Int = close;
						nodes.push({
							kind: FormatNodeKind.TypeArgumentList,
							start: index,
							end: closeIndex,
							parent: null
						});
						matching.set(index, close);
						matching.set(close, index);
						typeArgumentOpens.set(token.start, true);
						typeArgumentCloses.set(tokens[close].start, true);
						typeArgumentDepth++;
					}
				case TokenKind.Greater | TokenKind.GreaterEqual if (typeArguments.closes.exists(index)):
					typeArgumentDepth--;
				case TokenKind.Comma:
					if (typeArgumentDepth == 0 && stack.length > 0 && stack[stack.length - 1].declarations)
						declarationCommas.set(token.start, true);
				case TokenKind.RightBrace, TokenKind.RightParen, TokenKind.RightBracket:
					closeNode(tokens, stack, nodes, matching, blockCloses, index);
				default:
			}
		}
		annotateExpressionNodes(tokens, syntaxIndexes, nodes);
		return {
			nodes: nodes,
			matching: matching,
			blockOpens: blockOpens,
			blockCloses: blockCloses,
			typeArgumentOpens: typeArgumentOpens,
			typeArgumentCloses: typeArgumentCloses,
			declarationCommas: declarationCommas,
			roles: TokenRoles.compute(tokens, {
				matching: matching,
				blockOpens: blockOpens,
				typeArgumentOpens: typeArgumentOpens,
				typeArgumentCloses: typeArgumentCloses
			})
		};
	}

	static function closeNode(tokens:Array<FormatToken>, stack:Array<OpenNode>, nodes:Array<FormatNode>,
			matching:Map<Int, Int>, blockCloses:Map<Int, Bool>,
			closeIndex:Int):Void {
		if (stack.length == 0)
			return;
		var open = stack[stack.length - 1];
		var compatible = switch tokens[closeIndex].kind {
			case FormatTokenKind.Syntax(TokenKind.RightBrace): open.kind == FormatNodeKind.Block
				|| open.kind == FormatNodeKind.ObjectLiteral;
			case FormatTokenKind.Syntax(TokenKind.RightParen):
				open.kind == FormatNodeKind.Parenthesized
					|| open.kind == FormatNodeKind.Condition
					|| open.kind == FormatNodeKind.ParameterList
					|| open.kind == FormatNodeKind.ArgumentList;
			case FormatTokenKind.Syntax(TokenKind.RightBracket): open.kind == FormatNodeKind.ArrayLiteral
				|| open.kind == FormatNodeKind.Parenthesized;
			default: false;
		};
		if (!compatible)
			return;
		stack.pop();
		var parent:Null<Int> = null;
		if (stack.length > 0)
			parent = stack[stack.length - 1].tokenIndex;
		nodes.push({
			kind: open.kind,
			start: open.tokenIndex,
			end: closeIndex,
			parent: parent
		});
		if (open.kind == FormatNodeKind.ArgumentList)
			nodes.push({
				kind: FormatNodeKind.Call,
				start: open.tokenIndex,
				end: closeIndex,
				parent: parent
			});
		matching.set(open.tokenIndex, closeIndex);
		matching.set(closeIndex, open.tokenIndex);
		if (open.kind == FormatNodeKind.Block)
			blockCloses.set(tokens[closeIndex].start, true);
	}

	/**
		A `{` after `=` or `<` is normally an object literal, but one whose own body holds `;` is a list of field
		declarations, as in `typedef T = {var x:Int; var y:Int;}` or `Array<{var x:Int;}>`, and lays out like a block.
	**/
	static function isDeclarationList(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, position:Int):Bool {
		var previous = previousKind(tokens, syntaxIndexes, position);
		if (previous != TokenKind.Assign && previous != TokenKind.Less)
			return false;
		var inTypedef = false;
		if (previous == TokenKind.Assign) {
			var cursor = position - 1;
			while (cursor >= 0) {
				var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
				if (kind == TokenKind.Typedef) {
					inTypedef = true;
					break;
				}
				if (kind == TokenKind.Semicolon || kind == TokenKind.LeftBrace || kind == TokenKind.RightBrace)
					break;
				cursor--;
			}
			if (!inTypedef)
				return false;
		}
		// Walk every token, comments included, to the matching brace.
		var depth = 0;
		for (cursor in syntaxIndexes[position]...tokens.length) {
			var token = tokens[cursor];
			switch FormatTokenTools.syntaxKind(token) {
				case TokenKind.LeftBrace, TokenKind.LeftParen, TokenKind.LeftBracket:
					depth++;
				case TokenKind.RightBrace, TokenKind.RightParen, TokenKind.RightBracket:
					depth--;
					if (depth == 0)
						return false;
				case TokenKind.Semicolon:
					if (depth == 1)
						return true;
				default:
					// A comment between the fields of a typedef body can only be kept by laying the fields out one per line.
					if (inTypedef && depth == 1 && (token.kind.match(FormatTokenKind.DocComment)
						|| token.kind.match(FormatTokenKind.LineComment)))
						return true;
			}
		}
		return false;
	}

	static function isBlockOpen(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, position:Int):Bool {
		if (isDeclarationList(tokens, syntaxIndexes, position))
			return true;
		if (startsObjectInitializer(tokens, syntaxIndexes, position)
			|| startsRecordUpdate(tokens, syntaxIndexes, position))
			return false;
		var previous = previousKind(tokens, syntaxIndexes, position);
		if (previous == null || previous == TokenKind.Try || previous == TokenKind.Catch
			|| previous == TokenKind.Final)
			return true;
		// `case A: {` opens the arm's block, `x -> {` a lambda's body and `if (c) {` or `else {` a branch, unless the brace starts
		// an object literal (`case A: {x: 1}`, `x -> {y: x}`, `else {x: 1}`), as Haxe decides it: no block starts with `name:`.
		// After a conditional's `?` the brace is likewise an object literal (`c ? {a: 1} : b`) or a block expression.
		if ((previous == TokenKind.Colon && endsCaseHeader(tokens, syntaxIndexes, position - 1)
			|| previous == TokenKind.Arrow
			|| previous == TokenKind.Question
			|| previous == TokenKind.RightParen
			|| previous == TokenKind.Else)
			&& !startsObjectLiteral(tokens, syntaxIndexes, position))
			return true;
		// So is a brace after a name that starts with `name:`: an enum case's constant values (`Pair {components: 2};`).
		if (previous == TokenKind.Identifier && startsObjectLiteral(tokens, syntaxIndexes, position))
			return false;
		// A brace after `case` or between a case's alternatives is a structure pattern (`case {x: 0} | {y: 1}:`), never a block.
		return switch previous {
			case TokenKind.Assign, TokenKind.Colon, TokenKind.Comma, TokenKind.LeftParen, TokenKind.LeftBracket,
				TokenKind.Arrow, TokenKind.Return, TokenKind.Question, TokenKind.RightParen, TokenKind.Else,
				TokenKind.Less, TokenKind.Case, TokenKind.Pipe: false;
			default: true;
		};
	}

	static function parenthesisKind(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, position:Int):FormatNodeKind {
		var previous = previousKind(tokens, syntaxIndexes, position);
		if (previous == TokenKind.If || previous == TokenKind.While || previous == TokenKind.For
			|| previous == TokenKind.Switch || previous == TokenKind.Catch)
			return FormatNodeKind.Condition;
		var lookback = position - 1;
		while (lookback >= 0 && position - lookback < 10) {
			var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[lookback]]);
			if (kind == TokenKind.Function)
				return FormatNodeKind.ParameterList;
			if (kind == TokenKind.Semicolon || kind == TokenKind.LeftBrace || kind == TokenKind.RightBrace)
				break;
			lookback--;
		}
		if (previous == TokenKind.Identifier || previous == TokenKind.New || previous == TokenKind.RightParen
			|| previous == TokenKind.RightBracket
			|| previous == TokenKind.Dot)
			return FormatNodeKind.ArgumentList;
		return FormatNodeKind.Parenthesized;
	}

	/** Whether the `:` at syntax position `colon` ends a `case ...:` or `default:` header. */
	public static function endsCaseHeader(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, colon:Int):Bool {
		var depth = 0, position = colon - 1;
		while (position >= 0) {
			switch FormatTokenTools.syntaxKind(tokens[syntaxIndexes[position]]) {
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth++;
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
					if (depth == 0)
						return false;
					depth--;
				case TokenKind.Case | TokenKind.Default if (depth == 0):
					return true;
				case TokenKind.Semicolon | TokenKind.Colon if (depth == 0):
					return false;
				default:
			}
			position--;
		}
		return false;
	}

	/** Whether the `{` at syntax position `open` starts an object literal: `{}`, `{name:` or `{"name":`. */
	static function startsObjectLiteral(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, open:Int):Bool {
		if (open + 1 >= syntaxIndexes.length)
			return false;
		var first = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[open + 1]]);
		if (first == TokenKind.RightBrace)
			return false;
		return (first == TokenKind.Identifier || first == TokenKind.StringLiteral)
			&& open + 2 < syntaxIndexes.length
			&& FormatTokenTools.syntaxKind(tokens[syntaxIndexes[open + 2]]) == TokenKind.Colon;
	}

	/** Whether the `{` at syntax position `open` opens the fields of `target with { ... }`: `with` follows the end of an expression. */
	static function startsRecordUpdate(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, open:Int):Bool {
		if (open < 2 || tokens[syntaxIndexes[open - 1]].text != "with")
			return false;
		return switch FormatTokenTools.syntaxKind(tokens[syntaxIndexes[open - 2]]) {
			case TokenKind.Identifier, TokenKind.This, TokenKind.RightParen, TokenKind.RightBracket,
				TokenKind.RightBrace,
				TokenKind.Question: true;
			default: false;
		};
	}

	/** Whether the `{` at syntax position `open` opens an object initializer (`new T { a = 1 }`, `T { a = 1 }`, or `T(x) { a = 1 }`). */
	static function startsObjectInitializer(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, open:Int):Bool {
		if (open < 1 || open + 1 >= syntaxIndexes.length)
			return false;
		var first = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[open + 1]]);
		var looksLikeInitializer = first == TokenKind.RightBrace
			|| (first == TokenKind.Identifier && open + 2 < syntaxIndexes.length
			&& switch FormatTokenTools.syntaxKind(tokens[syntaxIndexes[open + 2]]) {
				case TokenKind.Assign, TokenKind.Comma, TokenKind.RightBrace: true;
				default: false;
			});
		if (!looksLikeInitializer)
			return false;
		var cursor = open - 1;
		if (FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) == TokenKind.RightParen) {
			var depth = 0;
			while (cursor >= 0) {
				var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
				if (kind == TokenKind.RightParen)
					depth++;
				else if (kind == TokenKind.LeftParen) {
					depth--;
					if (depth == 0) {
						cursor--;
						break;
					}
				}
				cursor--;
			}
		}
		// In `function new(...) { field = ...; }` there is no type between `new` and the argument list.
		if (cursor >= 0 && FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) == TokenKind.New)
			return false;
		if (cursor >= 0 && FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) == TokenKind.Greater) {
			var depth = 0;
			while (cursor >= 0) {
				var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
				if (kind == TokenKind.Greater)
					depth++;
				else if (kind == TokenKind.Less) {
					depth--;
					if (depth == 0) {
						cursor--;
						break;
					}
				}
				cursor--;
			}
		}
		// The type name keeps a constructor whose body starts `x = 1` (`function new() {`) from reading as an initializer.
		if (cursor < 0 || FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) != TokenKind.Identifier)
			return false;
		var lastIdentifier = tokens[syntaxIndexes[cursor]].text;
		cursor--;
		while (cursor >= 1 && FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) == TokenKind.Dot
			&& FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor - 1]]) == TokenKind.Identifier) {
			cursor -= 2;
		}
		if (cursor < 0)
			return isTypeIdentifierText(lastIdentifier);
		var before = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
		if (before == TokenKind.New)
			return true;
		// A function's return type is followed by its body, which may start `x = 1` (`function f():T {`).
		if (before == TokenKind.Colon && endsFunctionParameters(tokens, syntaxIndexes, cursor - 1))
			return false;
		if (before == TokenKind.Identifier || before == TokenKind.Class || before == TokenKind.Struct
			|| before == TokenKind.Interface || before == TokenKind.Enum || before == TokenKind.Extends
			|| before == TokenKind.Implements || before == TokenKind.Switch || before == TokenKind.Function
			|| before == TokenKind.Catch || before == TokenKind.While || before == TokenKind.If
			|| before == TokenKind.For || before == TokenKind.Case)
			return false;
		return isTypeIdentifierText(lastIdentifier);
	}

	/** Whether the `)` at syntax position `close` ends a function's parameter list (`function f<T>(...)`, `function(...)`). */
	static function endsFunctionParameters(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, close:Int):Bool {
		if (close < 0 || FormatTokenTools.syntaxKind(tokens[syntaxIndexes[close]]) != TokenKind.RightParen)
			return false;
		var cursor = close, depth = 0;
		while (cursor >= 0) {
			var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
			if (kind == TokenKind.RightParen)
				depth++;
			else if (kind == TokenKind.LeftParen && --depth == 0)
				break;
			cursor--;
		}
		cursor--;
		if (cursor >= 0 && FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]) == TokenKind.Greater) {
			depth = 0;
			while (cursor >= 0) {
				var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
				if (kind == TokenKind.Greater)
					depth++;
				else if (kind == TokenKind.Less && --depth == 0)
					break;
				cursor--;
			}
			cursor--;
		}
		if (cursor < 0)
			return false;
		var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor]]);
		return kind == TokenKind.Function
			|| ((kind == TokenKind.Identifier || kind == TokenKind.New) && cursor >= 1
			&& FormatTokenTools.syntaxKind(tokens[syntaxIndexes[cursor - 1]]) == TokenKind.Function);
	}

	static function isTypeIdentifierText(name:Null<String>):Bool {
		if (name == null || name.length == 0)
			return false;
		var first = name.charCodeAt(0);
		return first != null && first >= 65 && first <= 90;
	}

	static function previousKind(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, position:Int):Null<TokenKind> {
		if (position <= 0)
			return null;
		return FormatTokenTools.syntaxKind(tokens[syntaxIndexes[position - 1]]);
	}

	static function annotateExpressionNodes(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>,
			nodes:Array<FormatNode>):Void {
		var segmentStart = 0, parens = 0, brackets = 0, braces = 0;
		for (position in 0...syntaxIndexes.length) {
			var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[position]]);
			switch kind {
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					parens = Std.int(Math.max(0, parens - 1));
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					brackets = Std.int(Math.max(0, brackets - 1));
				case TokenKind.LeftBrace:
					braces++;
				case TokenKind.RightBrace:
					if (parens == 0 && brackets == 0 && braces == 0) {
						addExpressionNodes(tokens, syntaxIndexes, segmentStart, position, nodes);
						segmentStart = position + 1;
					}
					braces = Std.int(Math.max(0, braces - 1));
				case TokenKind.Semicolon:
					if (parens == 0 && brackets == 0 && braces == 0) {
						addExpressionNodes(tokens, syntaxIndexes, segmentStart, position, nodes);
						segmentStart = position + 1;
					}
				default:
			}
		}
		addExpressionNodes(tokens, syntaxIndexes, segmentStart, syntaxIndexes.length, nodes);
	}

	static function addExpressionNodes(tokens:Array<FormatToken>, syntaxIndexes:Array<Int>, start:Int, end:Int,
			nodes:Array<FormatNode>):Void {
		if (start >= end)
			return;
		var hasBinary = false,
			hasAssignment = false,
			hasConditional = false,
			hasMember = false;
		for (position in start...end) {
			var kind = FormatTokenTools.syntaxKind(tokens[syntaxIndexes[position]]);
			if (isAssignment(kind))
				hasAssignment = true;
			else if (isBinary(kind))
				hasBinary = true;
			if (kind == TokenKind.Question)
				hasConditional = true;
			if (kind == TokenKind.Dot)
				hasMember = true;
		}
		var first = syntaxIndexes[start], last = syntaxIndexes[end - 1];
		if (hasAssignment)
			nodes.push({
				kind: FormatNodeKind.Assignment,
				start: first,
				end: last,
				parent: null
			});
		if (hasConditional)
			nodes.push({
				kind: FormatNodeKind.ConditionalExpression,
				start: first,
				end: last,
				parent: null
			});
		if (hasBinary)
			nodes.push({
				kind: FormatNodeKind.BinaryExpression,
				start: first,
				end: last,
				parent: null
			});
		if (hasMember)
			nodes.push({
				kind: FormatNodeKind.MemberChain,
				start: first,
				end: last,
				parent: null
			});
	}

	static function isAssignment(kind:Null<TokenKind>):Bool
		return kind == TokenKind.Assign || kind == TokenKind.PlusAssign || kind == TokenKind.MinusAssign
			|| kind == TokenKind.StarAssign
			|| kind == TokenKind.SlashAssign || kind == TokenKind.PercentAssign || kind == TokenKind.AndAssign
			|| kind == TokenKind.OrAssign
			|| kind == TokenKind.XorAssign;

	static function isBinary(kind:Null<TokenKind>):Bool
		return kind == TokenKind.AndAnd || kind == TokenKind.OrOr || kind == TokenKind.EqualEqual
			|| kind == TokenKind.NotEqual || kind == TokenKind.Less
			|| kind == TokenKind.Greater || kind == TokenKind.LessEqual || kind == TokenKind.GreaterEqual
			|| kind == TokenKind.Plus
			|| kind == TokenKind.Minus || kind == TokenKind.Star || kind == TokenKind.Slash || kind == TokenKind.Percent
			|| kind == TokenKind.Ampersand
			|| kind == TokenKind.Pipe || kind == TokenKind.Caret || kind == TokenKind.NullCoalesce;
}
