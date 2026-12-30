package compiler.semantic;

import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;

/**
 * Token-level scanner that identifies type references in annotations, inheritance clauses,
 * typedefs, type arguments, and import paths for `SemanticIndex.indexTypeReferences`.
 */
@:allow(compiler.semantic.SemanticIndex)
class SemanticTypeRefs {
	static function index(tokens:TokenTable, resolveType:String->Null<SemanticSymbolId>,
			bind:(SemanticSymbolId, SourceSpan) -> Void, checkpoint:Void->Void):Void {
		for (row in 0...tokens.length) {
			checkpoint();
			var token = TokenId.ofRow(row);
			if (tokens.kind(token) != TokenKind.Identifier || !isTypeReferenceToken(tokens, row))
				continue;
			var name = qualifiedTokenName(tokens, row), id = resolveType(name);
			if (id == null)
				id = resolveType(tokens.text(token));
			if (id != null)
				bind(id, tokens.span(token));
		}
	}

	static function isTypeReferenceToken(tokens:TokenTable, index:Int):Bool {
		if (index <= 0)
			return false;
		var previous = tokens.kind(TokenId.ofRow(index - 1));
		if (previous == TokenKind.Colon
			|| previous == TokenKind.Extends
			|| previous == TokenKind.Implements
			|| previous == TokenKind.Less)
			return true;
		if (previous == TokenKind.Assign)
			return precededBy(tokens, TokenKind.Typedef, index);
		if (previous == TokenKind.Dot)
			return typePathStartsInContext(tokens, index);
		if (previous == TokenKind.Comma)
			return insideTypeArguments(tokens, index)
				|| precededByEither(tokens, TokenKind.Extends, TokenKind.Implements, index);
		return precededBy(tokens, TokenKind.Import, index) && followedBy(tokens, TokenKind.Semicolon, index);
	}

	static function qualifiedTokenName(tokens:TokenTable, index:Int):String {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == TokenKind.Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == TokenKind.Identifier)
			start -= 2;
		var parts:Array<String> = [];
		for (cursor in start...index + 1)
			if (tokens.kind(TokenId.ofRow(cursor)) == TokenKind.Identifier)
				parts.push(tokens.text(TokenId.ofRow(cursor)));
		return parts.join(".");
	}

	static function typePathStartsInContext(tokens:TokenTable, index:Int):Bool {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == TokenKind.Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == TokenKind.Identifier)
			start -= 2;
		if (start == 0)
			return false;
		var kind = tokens.kind(TokenId.ofRow(start - 1));
		return kind == TokenKind.Colon
			|| kind == TokenKind.Extends
			|| kind == TokenKind.Implements
			|| kind == TokenKind.Less
			|| (kind == TokenKind.Assign && precededBy(tokens, TokenKind.Typedef, start))
			|| precededBy(tokens, TokenKind.Import, start);
	}

	static function insideTypeArguments(tokens:TokenTable, index:Int):Bool {
		var depth = 0, cursor = index - 1;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case TokenKind.Greater:
					depth++;
				case TokenKind.Less:
					if (depth == 0)
						return true;
					depth--;
				case TokenKind.Semicolon, TokenKind.LeftBrace, TokenKind.RightBrace, TokenKind.Assign:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function precededBy(tokens:TokenTable, kind:TokenKind, index:Int):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate == TokenKind.Semicolon || candidate == TokenKind.LeftBrace
				|| candidate == TokenKind.RightBrace)
				return false;
			cursor--;
		}
		return false;
	}

	static function precededByEither(tokens:TokenTable, left:TokenKind, right:TokenKind, index:Int):Bool
		return precededBy(tokens, left, index) || precededBy(tokens, right, index);

	static function followedBy(tokens:TokenTable, kind:TokenKind, index:Int):Bool {
		var cursor = index + 1;
		while (cursor < tokens.length) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate != TokenKind.Dot && candidate != TokenKind.Identifier)
				return false;
			cursor++;
		}
		return false;
	}
}
