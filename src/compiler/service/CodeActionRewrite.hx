package compiler.service;

import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.service.LanguageService.TextEdit;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;

private typedef ClassLookup = {
	final state:ModuleState;
	final decl:AstClass;
}

private typedef InitializerSite = {
	final open:Int;
	final close:Int;
	final typeName:String;

	/** Written `: T = {a: 1}`: fields take `:`, not `=`. */
	final literal:Bool;
}

private typedef ExpressionSite = {
	final text:String;
	final type:Null<CompilerType>;

	/** `type` as written, or the callee's declared result where an error left the call untyped. */
	final display:String;

	/** First and last token of the expression. */
	final first:Int;

	final last:Int;

	/** A bare local or parameter, which `if (x != null)` narrows. */
	final local:Bool;
}

/**
 * Everyday `refactor.rewrite` assists: fill missing initializer fields, expand a `Result` into a switch, guard or coalesce a
 * nullable, toggle `var`/`final`, and invert an `if`.
 */
@:allow(compiler.service)
class CodeActionRewrite {
	static function addRewriteActions(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		if (state.ast == null)
			return;
		state = service.ensureBodiesIndexed(state, null, start);
		var tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return;
		addFillFieldsAction(service, state, tokens, start, end, result);
		if (end - start > 256)
			return;
		var cursor = tokenCovering(tokens, start, end);
		if (cursor < 0)
			return;
		addInvertIfAction(service, state, tokens, cursor, result);
		addVarFinalAction(service, state, tokens, cursor, result);
		addNullAndResultActions(service, state, tokens, cursor, result);
	}

	/** The token at the cursor: the one holding `start`, or ending there when no token begins at it. */
	static function tokenCovering(tokens:TokenTable, start:Int, end:Int):Int {
		var ending = -1;
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			if (tokens.start(tok) > start)
				break;
			if (start < tokens.end(tok))
				return end <= tokens.end(tok) || tokens.start(tok) == start ? index : -1;
			if (tokens.end(tok) == start && tokens.kind(tok) == TokenKind.Identifier)
				ending = index;
		}
		return ending;
	}

	static inline function kindAt(tokens:TokenTable, index:Int):TokenKind
		return tokens.kind(TokenId.ofRow(index));

	static inline function textAt(tokens:TokenTable, index:Int):String
		return tokens.text(TokenId.ofRow(index));

	static inline function startAt(tokens:TokenTable, index:Int):Int
		return tokens.start(TokenId.ofRow(index));

	static inline function endAt(tokens:TokenTable, index:Int):Int
		return tokens.end(TokenId.ofRow(index));

	static function action(state:ModuleState, id:String, title:String, edits:Array<{from:Int, to:Int, text:String}>,
			result:Array<CodeAction>):Void {
		var file = state.source;
		var textEdits:Array<TextEdit> = [
			for (edit in edits)
				{
					path: file.path,
					span: new SourceSpan(file, edit.from, edit.to),
					replacement: CodeActionSyntax.matchLineEnding(edit.text, file.text),
					revision: state.revision,
					stale: false
				}
		];
		result.push({
			id: "refactor.rewrite:" + id,
			title: title,
			diagnostic: null,
			preferred: false,
			kind: "refactor.rewrite",
			edits: textEdits
		});
	}

	// --- Fill missing fields ---

	static function addFillFieldsAction(service:LanguageService, state:ModuleState, tokens:TokenTable, start:Int,
			end:Int, result:Array<CodeAction>):Void {
		var site = findInitializer(tokens, start, end),
			ast = LanguageService.effectiveAst(state);
		if (site == null || ast == null)
			return;
		var written:Map<String, Bool> = [];
		var depth = 0;
		for (i in site.open + 1...site.close) {
			switch kindAt(tokens, i) {
				case LeftBrace, LeftParen, LeftBracket:
					depth++;
				case RightBrace, RightParen, RightBracket:
					depth--;
				case Identifier if (depth == 0):
					var previous = kindAt(tokens, i - 1);
					if (previous == TokenKind.LeftBrace || previous == TokenKind.Comma)
						written.set(textAt(tokens, i), true);
				default:
			}
		}
		var entries:Array<String> = [];
		var found = lookupClass(service, state, site.typeName);
		if (found != null) {
			var fields:Array<AstField> = [];
			collectStoredFields(service, found, fields, 0);
			var separator = site.literal ? ": " : " = ";
			for (field in fields)
				if (!written.exists(field.name))
					entries.push(field.name + separator
						+ placeholder(service, found.state, field.type ?? InferredType, found.decl.typeParameters));
		} else if (site.literal)
			// A structure `typedef`: its literal must write every field that is not optional.
			for (alias in ast.aliases)
				if (alias.name == site.typeName)
					switch alias.type {
						case AnonymousType(fields):
							for (field in fields)
								if (!field.optional && !written.exists(field.name))
									entries.push(field.name + ": "
										+ placeholder(service, state, field.type, alias.typeParameters));
						default:
					}
		if (entries.length == 0)
			return;

		var file = state.source;
		var openEnd = endAt(tokens, site.open), closeStart = startAt(tokens, site.close);
		var hasFields = site.close > site.open + 1;
		var insertAt = hasFields ? endAt(tokens, site.close - 1) : openEnd;
		var trailingComma = hasFields && kindAt(tokens, site.close - 1) == TokenKind.Comma;
		var multiline = file.slice(openEnd, closeStart).contains("\n");
		var text:String, to = insertAt;
		if (multiline) {
			var closeLine = SourceEdits.lineStartAt(file, closeStart);
			var indent = CodeActionSyntax.leadingWhitespace(file, closeLine) + "\t";
			if (hasFields) {
				var fieldStart = startAt(tokens, site.open + 1);
				var fieldLine = SourceEdits.lineStartAt(file, fieldStart);
				if (SourceEdits.isBlank(file, fieldLine, fieldStart))
					indent = file.slice(fieldLine, fieldStart);
			}
			text = (hasFields && !trailingComma ? "," : "")
				+ [for (entry in entries) "\n" + indent + entry].join(",")
				+ (trailingComma ? "," : "");
		} else {
			var list = entries.join(", ");
			if (!hasFields) {
				var spaced = openEnd < closeStart;
				text = spaced ? " " + list : list;
				to = spaced ? closeStart : insertAt;
				if (spaced)
					text += " ";
			} else
				text = (trailingComma ? " " : ", ") + list;
		}
		action(state, "fill-fields:" + startAt(tokens, site.open), "Fill missing fields",
			[{from: insertAt, to: to, text: text}], result);
	}

	/** The innermost object initializer the selection is in, from its `new` or type name to its closing brace. */
	static function findInitializer(tokens:TokenTable, start:Int, end:Int):Null<InitializerSite> {
		var best:Null<InitializerSite> = null;
		for (open in 1...tokens.length) {
			if (kindAt(tokens, open) != TokenKind.LeftBrace)
				continue;
			if (startAt(tokens, open) > end + 256)
				break;
			var head = initializerHead(tokens, open);
			if (head == null || start < startAt(tokens, head.from))
				continue;
			var close = CodeActionSyntax.findMatchingRightBrace(tokens, open, tokens.length - 1);
			if (close < 0 || end > endAt(tokens, close))
				continue;
			best = {
				open: open,
				close: close,
				typeName: head.name,
				literal: head.literal
			};
		}
		return best;
	}

	static function initializerHead(tokens:TokenTable, open:Int):Null<{from:Int, name:String, literal:Bool}> {
		var next = open + 1 < tokens.length ? kindAt(tokens, open + 1) : TokenKind.Eof;
		var cursor = open - 1;
		var literal = false;
		if (kindAt(tokens, cursor) == TokenKind.Assign) {
			// `final value:Type = {…}`.
			literal = true;
			cursor--;
		}
		if (next != TokenKind.RightBrace) {
			if (next != TokenKind.Identifier || open + 2 >= tokens.length)
				return null;
			var after = kindAt(tokens, open + 2);
			var fieldStart = literal ? after == TokenKind.Colon : after == TokenKind.Assign || after == TokenKind.Comma
				|| after == TokenKind.RightBrace;
			if (!fieldStart)
				return null;
		}
		// `new T(args) {…}`.
		if (!literal && cursor >= 0 && kindAt(tokens, cursor) == TokenKind.RightParen) {
			cursor = CodeActionSyntax.findMatchingLeftParen(tokens, cursor) - 1;
			if (cursor < 0)
				return null;
		}
		if (cursor >= 0 && kindAt(tokens, cursor) == TokenKind.Greater) {
			var depth = 0;
			while (cursor >= 0) {
				var kind = kindAt(tokens, cursor);
				if (kind == TokenKind.Greater)
					depth++;
				else if (kind == TokenKind.Less && --depth == 0)
					break;
				cursor--;
			}
			cursor--;
		}
		if (cursor < 0 || kindAt(tokens, cursor) != TokenKind.Identifier)
			return null;
		var name = textAt(tokens, cursor);
		while (cursor >= 2 && kindAt(tokens, cursor - 1) == TokenKind.Dot
			&& kindAt(tokens, cursor - 2) == TokenKind.Identifier) {
			cursor -= 2;
			name = textAt(tokens, cursor) + "." + name;
		}
		if (!CodeActionSyntax.isCapitalizedIdentifier(LanguageService.sourceName(name)) || cursor < 1)
			return null;
		var before = kindAt(tokens, cursor - 1);
		if (literal)
			return before == TokenKind.Colon ? {from: cursor - 1, name: name, literal: true} : null;
		return switch before {
			case New: {from: cursor - 1, name: name, literal: false};
			// A declaration's header or a return type: its brace opens a body.
			case Class, Struct, Interface, Enum, Typedef, Colon, Extends, Implements, Less: null;
			default: {from: cursor, name: name, literal: false};
		};
	}

	static function lookupClass(service:LanguageService, current:ModuleState, name:String,
			depth:Int = 0):Null<ClassLookup> {
		if (depth > 4)
			return null;
		var shortName = LanguageService.sourceName(name);
		var states = [current];
		var ast = LanguageService.effectiveAst(current);
		if (ast != null)
			for (entry in ast.imports) {
				var imported = service.compiler.modules.get(entry.path);
				if (imported != null)
					states.push(imported);
			}
		for (module in service.compiler.modules)
			states.push(module);
		for (module in states) {
			var moduleAst:Null<AstProgram> = LanguageService.effectiveAst(module);
			if (moduleAst == null)
				continue;
			for (candidate in moduleAst.classes)
				if (candidate.name == shortName)
					return {state: module, decl: candidate};
			for (alias in moduleAst.aliases)
				if (alias.name == shortName)
					switch alias.type {
						case NamedType(target), AppliedType(target, _):
							return lookupClass(service, module, target, depth + 1);
						default:
							return null;
					}
		}
		return null;
	}

	/** The fields an initializer can assign and nothing else does: stored, writable, without a default; a base's first. */
	static function collectStoredFields(service:LanguageService, found:ClassLookup, out:Array<AstField>,
			depth:Int):Void {
		var base = found.decl.base;
		if (base != null && depth < 8)
			switch base {
				case NamedType(name), AppliedType(name, _):
					var parent = lookupClass(service, found.state, name);
					if (parent != null)
						collectStoredFields(service, parent, out, depth + 1);
				default:
			}
		var isStruct = found.decl.isStruct == true;
		for (field in found.decl.fields) {
			if (field.isStatic || field.initializer != null || field.isInline || field.type == null)
				continue;
			if (field.writeAccess != null && !field.writeAccess.match(DefaultAccess))
				continue;
			if (field.isFinal)
				continue;
			// A class keeps its private members to itself.
			if (!isStruct && (field.visibility == Private || field.visibility == Unwritten))
				continue;
			out.push(field);
		}
	}

	static function placeholder(service:LanguageService, state:ModuleState, type:AstType,
			typeParameters:Array<String>):String {
		return switch type {
			case IntType: "0";
			case FloatType: "0.0";
			case BoolType: "false";
			case StringType: "\"\"";
			case ArrayType(_), MapType(_, _): "[]";
			case NullableType(_): "null";
			case NamedType(name) if (typeParameters.indexOf(name) < 0):
				switch name {
					case "Int64", "Int8", "Int16", "Int32", "UInt8", "UInt16", "UInt32", "UInt64": "0";
					case "Float32", "Float64": "0.0";
					default: namedPlaceholder(service, state, name);
				}
			case AppliedType(name, _):
				name == "Array" || name == "Map" ? "[]" : "null";
			default: "null";
		};
	}

	static function namedPlaceholder(service:LanguageService, state:ModuleState, name:String):String {
		var ast = LanguageService.effectiveAst(state);
		if (ast != null)
			for (enumDecl in (ast.enums:Array<AstEnum>))
				if (enumDecl.name == name) {
					for (item in enumDecl.cases)
						if (item.params.length == 0)
							return name + "." + item.name;
					return "null";
				}
		var found = lookupClass(service, state, name);
		if (found != null && found.decl.isStruct == true) {
			var fields:Array<AstField> = [];
			collectStoredFields(service, found, fields, 0);
			if (fields.length == 0 && found.decl.methods.filter(method -> method.name == "new").length == 0)
				return 'new $name()';
		}
		return "null";
	}

	// --- Invert if ---

	static function addInvertIfAction(service:LanguageService, state:ModuleState, tokens:TokenTable, cursor:Int,
			result:Array<CodeAction>):Void {
		var ifTok = -1, scan = cursor, steps = 0;
		while (scan >= 0 && steps < 64) {
			var kind = kindAt(tokens, scan);
			if (kind == TokenKind.If) {
				ifTok = scan;
				break;
			}
			if (kind == TokenKind.LeftBrace || kind == TokenKind.RightBrace || kind == TokenKind.Semicolon)
				break;
			scan--;
			steps++;
		}
		if (ifTok < 0 || ifTok + 1 >= tokens.length || kindAt(tokens, ifTok + 1) != TokenKind.LeftParen)
			return;
		var last = tokens.length - 1;
		var open = ifTok + 1,
			close = CodeActionSyntax.findMatchingRightParen(tokens, open, last);
		if (close < 0 || cursor > close || close + 1 >= last || kindAt(tokens, close + 1) != TokenKind.LeftBrace)
			return;
		var thenClose = CodeActionSyntax.findMatchingRightBrace(tokens, close + 1, last);
		if (thenClose < 0 || thenClose + 2 > last || kindAt(tokens, thenClose + 1) != TokenKind.Else)
			return;
		var elseStart = thenClose + 2;
		var elseEnd = ifChainEnd(tokens, elseStart);
		if (elseEnd < 0)
			return;
		var file = state.source;
		var thenText = file.slice(startAt(tokens, close + 1), endAt(tokens, thenClose));
		var elseText = file.slice(startAt(tokens, elseStart), endAt(tokens, elseEnd));
		if (kindAt(tokens, elseStart) == TokenKind.If) {
			// `else if` moves into braces, so its own `else` cannot take the branch that follows.
			var lineStart = SourceEdits.lineStartAt(file, startAt(tokens, ifTok));
			var indent = CodeActionSyntax.leadingWhitespace(file, lineStart);
			elseText = "{\n" + indent + "\t" + elseText.replace("\n", "\n\t") + "\n" + indent + "}";
		}
		var condition = negate(service, state, tokens, open + 1, close - 1);
		action(state, "invert-if:" + startAt(tokens, ifTok), "Invert if condition", [
			{from: startAt(tokens, open + 1), to: endAt(tokens, close - 1), text: condition},
			{from: startAt(tokens, close + 1), to: endAt(tokens, thenClose), text: elseText},
			{from: startAt(tokens, elseStart), to: endAt(tokens, elseEnd), text: thenText}
		], result);
	}

	/** The last token of the `else` branch at `first`: a block, or an `if` with its blocks and `else`s; -1 for anything else. */
	static function ifChainEnd(tokens:TokenTable, first:Int):Int {
		var last = tokens.length - 1;
		if (kindAt(tokens, first) == TokenKind.LeftBrace)
			return CodeActionSyntax.findMatchingRightBrace(tokens, first, last);
		if (kindAt(tokens, first) != TokenKind.If || first + 1 > last
			|| kindAt(tokens, first + 1) != TokenKind.LeftParen)
			return -1;
		var close = CodeActionSyntax.findMatchingRightParen(tokens, first + 1, last);
		if (close < 0 || close + 1 > last || kindAt(tokens, close + 1) != TokenKind.LeftBrace)
			return -1;
		var thenClose = CodeActionSyntax.findMatchingRightBrace(tokens, close + 1, last);
		if (thenClose < 0 || thenClose + 2 > last || kindAt(tokens, thenClose + 1) != TokenKind.Else)
			return thenClose;
		return ifChainEnd(tokens, thenClose + 2);
	}

	static function negate(service:LanguageService, state:ModuleState, tokens:TokenTable, first:Int,
			last:Int):String {
		var file = state.source;
		var text = file.slice(startAt(tokens, first), endAt(tokens, last));
		if (first == last && textAt(tokens, first) == "true")
			return "false";
		if (first == last && textAt(tokens, first) == "false")
			return "true";
		if (kindAt(tokens, first) == TokenKind.Not && isPrimary(tokens, first + 1, last)) {
			var from = first + 1, to = last;
			if (kindAt(tokens, from) == TokenKind.LeftParen
				&& CodeActionSyntax.findMatchingRightParen(tokens, from, to) == to) {
				from++;
				to--;
			}
			return file.slice(startAt(tokens, from), endAt(tokens, to));
		}
		if (isPrimary(tokens, first, last))
			return "!" + text;
		if (CodeActionInline.expressionPrecedence(tokens, first, last) == 4) {
			var depth = 0, comparison = -1, count = 0;
			for (i in first...last + 1) {
				switch kindAt(tokens, i) {
					case LeftParen, LeftBracket, LeftBrace:
						depth++;
					case RightParen, RightBracket, RightBrace:
						depth--;
					case EqualEqual, NotEqual, Less, LessEqual, Greater, GreaterEqual if (depth == 0):
						comparison = i;
						count++;
					default:
				}
			}
			if (count == 1) {
				var kind = kindAt(tokens, comparison);
				var flipped:Null<String> = switch kind {
					case EqualEqual: "!=";
					case NotEqual: "==";
					case Less: ">=";
					case LessEqual: ">";
					case Greater: "<=";
					case GreaterEqual: "<";
					default: null;
				};
				// Every ordering with NaN is false, so only a comparison without Floats has an opposite.
				var ordering = kind != TokenKind.EqualEqual && kind != TokenKind.NotEqual;
				if (flipped != null && !(ordering && mayBeFloat(service, state, tokens, first, last)))
					return file.slice(startAt(tokens, first), startAt(tokens, comparison)) + flipped
						+ file.slice(endAt(tokens, comparison), endAt(tokens, last));
			}
		}
		return '!($text)';
	}

	static function mayBeFloat(service:LanguageService, state:ModuleState, tokens:TokenTable, first:Int,
			last:Int):Bool {
		var model = service.modelOf(state);
		if (model == null)
			return true;
		for (i in first...last + 1) {
			var type = model.index.typeAt(startAt(tokens, i));
			if (type != null && Monomorphs.follow(type).match(TFloat | TQuantity(_)))
				return true;
		}
		return false;
	}

	/** A name, field chain, call, index or parenthesized expression: what `!` applies to without parentheses. */
	static function isPrimary(tokens:TokenTable, first:Int, last:Int):Bool {
		var i = first;
		if (i > last)
			return false;
		switch kindAt(tokens, i) {
			case Identifier, This, LeftParen:
			default:
				return false;
		}
		var depth = 0;
		while (i <= last) {
			switch kindAt(tokens, i) {
				case LeftParen, LeftBracket:
					depth++;
				case RightParen, RightBracket:
					depth--;
				case Dot, QuestionDot, Identifier, This if (depth == 0):
					if (i > first && kindAt(tokens, i) == TokenKind.Identifier) {
						var previous = kindAt(tokens, i - 1);
						if (previous != TokenKind.Dot && previous != TokenKind.QuestionDot)
							return false;
					}
				default:
					if (depth == 0)
						return false;
			}
			i++;
		}
		return true;
	}

	// --- var <-> final ---

	static function addVarFinalAction(service:LanguageService, state:ModuleState, tokens:TokenTable, cursor:Int,
			result:Array<CodeAction>):Void {
		var nameTok = kindAt(tokens, cursor) == TokenKind.Var || kindAt(tokens, cursor) == TokenKind.Final
			? cursor + 1 : cursor;
		if (nameTok < 1 || nameTok >= tokens.length || kindAt(tokens, nameTok) != TokenKind.Identifier)
			return;
		var keyword = kindAt(tokens, nameTok - 1);
		if (keyword != TokenKind.Var && keyword != TokenKind.Final)
			return;
		if (nameTok >= 2 && textAt(tokens, nameTok - 2) == "scoped")
			return;
		var model = service.modelOf(state);
		if (model == null)
			return;
		var local:Null<compiler.semantic.SemanticIndex.SemanticCompletionLocal> = null;
		for (candidate in model.index.declaredLocals())
			if (candidate.declaration.start == startAt(tokens, nameTok)
				&& candidate.declaration.end == endAt(tokens, nameTok)) {
				local = candidate;
				break;
			}
		if (local == null || CodeActionInline.parseSingleVarInitializer(tokens, nameTok) == null)
			return;
		var toFinal = keyword == TokenKind.Var;
		if (toFinal) {
			var symbol = model.index.symbolIdAt(local.declaration.start);
			if (symbol == null)
				return;
			var structValue = isStructType(service, state, Monomorphs.follow(local.type));
			for (occurrence in model.index.locations(symbol)) {
				if (occurrence.start == local.declaration.start)
					continue;
				var token = CodeActionSyntax.findTokenAt(tokens, occurrence.start, occurrence.end);
				// A field of a struct is part of the local itself, and a use that is not a plain token may write it.
				if (token < 0 || CodeActionSyntax.isWriteOccurrence(tokens, token)
					|| (structValue && token + 1 < tokens.length && kindAt(tokens, token + 1) == TokenKind.Dot))
					return;
			}
		}
		var from = startAt(tokens, nameTok - 1), to = endAt(tokens, nameTok - 1);
		action(state, (toFinal ? "var-to-final:" : "final-to-var:") + from,
			toFinal ? "Convert var to final" : "Convert final to var",
			[{from: from, to: to, text: toFinal ? "final" : "var"}], result);
	}

	static function isStructType(service:LanguageService, state:ModuleState, type:CompilerType):Bool {
		return switch type {
			case TInstance(_, _, _):
				var display = LanguageService.compilerTypeName(type);
				var angle = CodeActionText.find(display, "<");
				var found = lookupClass(service, state, angle < 0 ? display : CodeActionText.substr(display, 0, angle));
				found != null && found.decl.isStruct == true;
			default: false;
		};
	}

	// --- Null and Result ---

	static function addNullAndResultActions(service:LanguageService, state:ModuleState, tokens:TokenTable, cursor:Int,
			result:Array<CodeAction>):Void {
		var site = expressionAt(service, state, tokens, cursor);
		if (site == null)
			return;
		var type = site.type;
		if (site.display.startsWith("Result<"))
			addExpandResultAction(service, state, tokens, site, result);
		else if (type != null)
			switch type {
				case TNullable(element) if (site.local):
					addNullCheckAction(state, tokens, site, result);
					addCoalesceAction(state, tokens, site, Monomorphs.follow(element), result);
				default:
			}
	}

	/** The local or parameter at `cursor`, or the call there when it is a statement of its own. */
	static function expressionAt(service:LanguageService, state:ModuleState, tokens:TokenTable,
			cursor:Int):Null<ExpressionSite> {
		if (kindAt(tokens, cursor) != TokenKind.Identifier || cursor < 1 || cursor + 1 >= tokens.length)
			return null;
		var model = service.modelOf(state);
		if (model == null)
			return null;
		var previous = kindAt(tokens, cursor - 1), next = kindAt(tokens, cursor + 1);
		if (next == TokenKind.LeftParen) {
			var close = CodeActionSyntax.findMatchingRightParen(tokens, cursor + 1, tokens.length - 1);
			if (close < 0 || close + 1 >= tokens.length || kindAt(tokens, close + 1) != TokenKind.Semicolon)
				return null;
			var first = cursor;
			while (first >= 2 && kindAt(tokens, first - 1) == TokenKind.Dot
				&& kindAt(tokens, first - 2) == TokenKind.Identifier)
				first -= 2;
			if (statementStart(tokens, first) != first)
				return null;
			var callType = model.index.typeAt(startAt(tokens, close));
			var followed = callType == null ? null : Monomorphs.follow(callType);
			var display = followed == null ? "" : LanguageService.compilerTypeName(followed);
			if (followed == null && first == cursor) {
				var ast = LanguageService.effectiveAst(state);
				if (ast != null)
					for (fn in ast.functions)
						if (fn.name == textAt(tokens, cursor))
							display = CodeActionSyntax.formatStubType(fn.result, null);
			}
			return {
				text: state.source.slice(startAt(tokens, first), endAt(tokens, close)),
				type: followed,
				display: display,
				first: first,
				last: close,
				local: false
			};
		}
		if (previous == TokenKind.Dot || previous == TokenKind.QuestionDot)
			return null;
		var name = textAt(tokens, cursor);
		for (local in model.index.completionContext(startAt(tokens, cursor)).locals)
			if (local.name == name)
				return {
					text: name,
					type: Monomorphs.follow(local.type),
					display: LanguageService.compilerTypeName(Monomorphs.follow(local.type)),
					first: cursor,
					last: cursor,
					local: true
				};
		return null;
	}

	/** The first token of the statement holding `index`. */
	static function statementStart(tokens:TokenTable, index:Int):Int {
		var depth = 0, i = index - 1;
		while (i >= 0) {
			var kind = kindAt(tokens, i);
			if (kind == TokenKind.RightParen || kind == TokenKind.RightBracket)
				depth++;
			else if ((kind == TokenKind.LeftParen || kind == TokenKind.LeftBracket) && depth > 0)
				depth--;
			else if (depth == 0 && (kind == TokenKind.LeftBrace || kind == TokenKind.RightBrace
				|| kind == TokenKind.Semicolon
				|| (kind == TokenKind.Colon && CodeActionSyntax.isCaseOrDefaultColon(tokens, i))))
				return i + 1;
			i--;
		}
		return 0;
	}

	/** The `;` ending the simple statement that starts at `first`, or -1 when it is not one. */
	static function statementEnd(tokens:TokenTable, first:Int):Int {
		var depth = 0;
		for (i in first...tokens.length) {
			switch kindAt(tokens, i) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (--depth < 0)
						return -1;
				case Semicolon if (depth == 0):
					return i;
				default:
			}
		}
		return -1;
	}

	/** The statement holding `site` when it has its own lines in a function body, with its indentation. */
	static function statementLines(state:ModuleState, tokens:TokenTable,
			site:ExpressionSite):Null<{
				first:Int,
				semi:Int,
				indent:String
			}> {
		var first = statementStart(tokens, site.first);
		if (first <= 0 || !CodeActionSyntax.isInsideFunctionBody(tokens, enclosingBrace(tokens, first)))
			return null;
		var semi = statementEnd(tokens, first);
		if (semi < site.last)
			return null;
		var file = state.source;
		var from = startAt(tokens, first), lineStart = SourceEdits.lineStartAt(file, from);
		if (!SourceEdits.isBlank(file, lineStart, from)
			|| !SourceEdits.isBlank(file, endAt(tokens, semi), SourceEdits.lineEndAt(file, endAt(tokens, semi))))
			return null;
		return {first: first, semi: semi, indent: file.slice(lineStart, from)};
	}

	static function enclosingBrace(tokens:TokenTable, index:Int):Int {
		var depth = 0, i = index - 1;
		while (i >= 0) {
			switch kindAt(tokens, i) {
				case RightBrace:
					depth++;
				case LeftBrace:
					if (depth == 0)
						return i;
					depth--;
				default:
			}
			i--;
		}
		return 0;
	}

	static function declaresSite(tokens:TokenTable, first:Int, site:ExpressionSite):Bool {
		var kind = kindAt(tokens, first);
		return (kind == TokenKind.Var || kind == TokenKind.Final) && site.local && textAt(tokens,
			first + 1) == site.text;
	}

	static function addExpandResultAction(service:LanguageService, state:ModuleState, tokens:TokenTable,
			site:ExpressionSite, result:Array<CodeAction>):Void {
		var statement = statementLines(state, tokens, site);
		if (statement == null)
			return;
		var model = service.modelOf(state);
		if (model == null)
			return;
		var visible:Map<String, Bool> = [
			for (local in model.index.completionContext(startAt(tokens, statement.semi)).locals)
				local.name => true
		];
		function fresh(base:String):String {
			var name = base, index = 2;
			while (visible.exists(name))
				name = base + index++;
			return name;
		}
		var indent = statement.indent;
		var ok = site.display.startsWith("Result<Void,") ? "Ok()" : 'Ok(${fresh("value")})';
		var body = 'switch (${site.text}) {\n$indent\tcase $ok:\n$indent\tcase Err(${fresh("error")}):\n$indent}';
		var whole = site.first == statement.first && site.last + 1 == statement.semi;
		var edit = if (whole) {
			from: startAt(tokens, statement.first),
			to: endAt(tokens, statement.semi),
			text: body
		} else {
			var after = declaresSite(tokens, statement.first, site);
			var at = after ? endAt(tokens, statement.semi) : startAt(tokens, statement.first);
			{from: at, to: at, text: after ? "\n" + indent + body : body + "\n" + indent};
		};
		action(state, "expand-result:" + startAt(tokens, site.first), "Expand Result switch", [edit], result);
	}

	static function addNullCheckAction(state:ModuleState, tokens:TokenTable, site:ExpressionSite,
			result:Array<CodeAction>):Void {
		var statement = statementLines(state, tokens, site);
		if (statement == null)
			return;
		var file = state.source, indent = statement.indent;
		var from = startAt(tokens, statement.first), to = endAt(tokens, statement.semi);
		var edit:{from:Int, to:Int, text:String};
		if (declaresSite(tokens, statement.first, site))
			edit = {from: to, to: to, text: '\n${indent}if (${site.text} != null) {\n$indent}'};
		else {
			// Braces end a declaration's scope, and a guarded `return` leaves a path without one.
			switch kindAt(tokens, statement.first) {
				case Identifier, This:
				default:
					return;
			}
			var text = file.slice(from, to).replace("\n", "\n\t");
			edit = {from: from, to: to, text: 'if (${site.text} != null) {\n$indent\t$text\n$indent}'};
		}
		action(state, "null-check:" + startAt(tokens, site.first), 'Wrap in null check \'${site.text} != null\'',
			[edit],
			result);
	}

	static function addCoalesceAction(state:ModuleState, tokens:TokenTable, site:ExpressionSite, element:CompilerType,
			result:Array<CodeAction>):Void {
		var fallback:Null<String> = switch element {
			case TInt, TInt64: "0";
			case TFloat: "0.0";
			case TBool: "false";
			case TString: "\"\"";
			case TArray(_): "[]";
			default: null;
		};
		if (fallback == null)
			return;
		var previous = kindAt(tokens, site.first - 1), next = kindAt(tokens, site.last + 1);
		if (previous == TokenKind.Var || previous == TokenKind.Final || previous == TokenKind.Dollar
			|| CodeActionSyntax.isWriteOccurrence(tokens, site.first) || next == TokenKind.NullCoalesce
			|| next == TokenKind.EqualEqual || next == TokenKind.NotEqual || next == TokenKind.Colon)
			return;
		var from = startAt(tokens, site.first), to = endAt(tokens, site.last);
		if (from > 0 && state.source.bytes.get(from - 1) == "$".code)
			return;
		var text = '${site.text} ?? $fallback';
		var bare = (previous == TokenKind.Assign || previous == TokenKind.Return || previous == TokenKind.LeftParen
			|| previous == TokenKind.Comma)
			&& (next == TokenKind.Semicolon || next == TokenKind.RightParen || next == TokenKind.Comma);
		action(state, "coalesce:" + from, 'Coalesce \'${site.text}\' with \'?? $fallback\'',
			[{from: from, to: to, text: bare ? text : '($text)'}], result);
	}
}
