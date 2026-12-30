package compiler.service;

import compiler.core.Diagnostic;
import compiler.core.Paths;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;

/** The file a use is in, and the function and class around it. */
private typedef UseSite = {
	final service:LanguageService;
	final state:ModuleState;
	final ast:AstProgram;
	final tokens:TokenTable;
	final fn:Null<AstFunction>;
	final cls:Null<AstClass>;
}

private typedef MissingName = {
	/** The receiver's type as the diagnostic spells it, or null for an unqualified call. */
	final owner:Null<String>;

	final name:String;
	final isStatic:Bool;
}

/**
 * Quick fixes that declare what a use site names and nothing declares: a function, a method or a field. Types come from
 * what is written around the use, because the function holding it did not type.
 */
@:allow(compiler.service)
class CodeActionGenerate {
	static function addGenerateFixes(service:LanguageService, state:ModuleState, diagnostic:Diagnostic,
			result:Array<CodeAction>):Void {
		var missing = missingName(diagnostic.message), ast = state.ast;
		if (missing == null || ast == null || !CodeActionSyntax.isSimpleIdentifier(missing.name))
			return;
		var tokens = LanguageService.effectiveTokens(state),
			use = nameToken(tokens, diagnostic.span, missing.name, missing.owner != null);
		if (use < 0)
			return;
		var site = siteAt(service, state, ast, tokens, CodeActionRewrite.startAt(tokens, use));
		var close = -1;
		if (use + 1 < tokens.length && kindAt(tokens, use + 1) == TokenKind.LeftParen) {
			close = CodeActionSyntax.findMatchingRightParen(tokens, use + 1, tokens.length - 1);
			if (close < 0)
				return;
		}
		var first = receiverStart(tokens, use), last = close < 0 ? use : close;
		if (missing.owner == null) {
			if (close >= 0)
				addFunctionFix(site, diagnostic, missing.name, use, first, close, result);
			return;
		}
		var target = targetClass(service, state, missing.owner);
		if (target == null)
			return;
		if (close >= 0) {
			var returns = expectedType(site, first, last) ?? "Dynamic";
			var scope = target.state == state ? site.cls : null;
			var stub = functionStub(site, target.state, target.decl, scope, "public "
				+ (missing.isStatic ? "static " : ""), missing.name, use + 1, close, returns);
			addMember(target.state, target.decl, diagnostic, "create-method:" + missing.name,
				'Create method \'${missing.name}\'', stub, result);
		} else {
			var written = assignedType(site, last) ?? expectedType(site, first, last);
			var type = written == null || written == "Void" ? "Dynamic" : visibleType(site, target.state, written);
			// Null safety wants a value from the start: the type's plain default, or `null` with the type saying so.
			var initial = CodeActionRewrite.placeholder(service, target.state, typeNamed(type), []);
			if (initial == "null" && type != "Dynamic" && !type.startsWith("Null<"))
				type = 'Null<$type>';
			var stub = 'public ${missing.isStatic ? "static " : ""}var ${missing.name}:$type = $initial';
			addMember(target.state, target.decl, diagnostic, "create-field:" + missing.name,
				'Create field \'${missing.name}\'', stub + ";", result);
		}
	}

	static function missingName(message:String):Null<MissingName> {
		var unknown = "Unknown function \"";
		if (message.startsWith(unknown) && message.endsWith("\"")) {
			var name = CodeActionText.substring(message, unknown.byteLength(), message.byteLength() - 1);
			return {owner: null, name: name, isStatic: false};
		}
		for (prefix in ["Unknown field \"", "Unknown static field \""])
			if (message.startsWith(prefix) && message.endsWith("\"")) {
				var path = CodeActionText.substring(message, prefix.byteLength(), message.byteLength() - 1);
				var dot = CodeActionText.findLast(path, ".");
				return dot <= 0 ? null : {
					owner: CodeActionText.substr(path, 0, dot),
					name: CodeActionText.substr(path, dot + 1),
					isStatic: prefix != "Unknown field \""
				};
			}
		var marker = " has no field ", at = CodeActionText.find(message, marker);
		if (at <= 0)
			return null;
		var owner = CodeActionText.substr(message, 0, at),
			name = CodeActionText.substr(message, at + marker.byteLength());
		var isStatic = owner.startsWith("Class<") && owner.endsWith(">");
		if (isStatic)
			owner = CodeActionText.substring(owner, "Class<".byteLength(), owner.byteLength() - 1);
		return {owner: owner, name: name, isStatic: isStatic};
	}

	/** The token naming the missing member or function, within the diagnostic. */
	static function nameToken(tokens:TokenTable, span:SourceSpan, name:String, member:Bool):Int {
		for (index in 0...tokens.length) {
			var from = CodeActionRewrite.startAt(tokens, index);
			if (from < span.start || kindAt(tokens, index) != TokenKind.Identifier || textAt(tokens, index) != name)
				continue;
			if (from >= span.end)
				break;
			var dotted = index > 0 && kindAt(tokens, index - 1) == TokenKind.Dot;
			if (dotted == member)
				return index;
		}
		return -1;
	}

	static inline function kindAt(tokens:TokenTable, index:Int):TokenKind
		return CodeActionRewrite.kindAt(tokens, index);

	static inline function textAt(tokens:TokenTable, index:Int):String
		return CodeActionRewrite.textAt(tokens, index);

	static function slice(site:UseSite, first:Int, last:Int):String
		return site.state.source.slice(CodeActionRewrite.startAt(site.tokens, first),
			CodeActionRewrite.endAt(site.tokens, last));

	static function siteAt(service:LanguageService, state:ModuleState, ast:AstProgram, tokens:TokenTable,
			position:Int):UseSite {
		for (cls in ast.classes)
			if (position >= cls.span.start && position <= cls.span.end) {
				var around:Null<AstFunction> = null;
				for (method in cls.methods)
					if (position >= method.span.start && position <= method.span.end)
						around = method;
				return {service: service, state: state, ast: ast, tokens: tokens, fn: around, cls: cls};
			}
		var around:Null<AstFunction> = null;
		for (fn in ast.functions)
			if (position >= fn.span.start && position <= fn.span.end)
				around = fn;
		return {service: service, state: state, ast: ast, tokens: tokens, fn: around, cls: null};
	}

	/** The first token of the chain `a.b().name` that ends at `name`. */
	static function receiverStart(tokens:TokenTable, name:Int):Int {
		var first = name;
		while (first >= 2 && kindAt(tokens, first - 1) == TokenKind.Dot) {
			var before = first - 2;
			if (kindAt(tokens, before) == TokenKind.RightParen) {
				before = CodeActionSyntax.findMatchingLeftParen(tokens, before) - 1;
				if (before < 0)
					break;
			}
			if (kindAt(tokens, before) != TokenKind.Identifier && kindAt(tokens, before) != TokenKind.This)
				break;
			first = before;
		}
		return first;
	}

	/** The workspace class `owner` names; null for one that may not be edited. */
	static function targetClass(service:LanguageService, state:ModuleState,
			owner:String):Null<{
				state:ModuleState,
				decl:AstClass
			}> {
		var angle = CodeActionText.find(owner, "<");
		var found = CodeActionRewrite.lookupClass(service, state,
			angle < 0 ? owner : CodeActionText.substr(owner, 0, angle));
		if (found == null || found.decl.isExtern == true || found.state.ast == null
			|| found.decl.span.file.physicalPath != found.state.source.physicalPath)
			return null;
		return Paths.keyContains(Paths.key(service.stdlib), Paths.key(found.state.source.physicalPath)) ? null : {
			state: found.state,
			decl: found.decl
		};
	}

	// --- Stubs ---

	static function addFunctionFix(site:UseSite, diagnostic:Diagnostic, name:String, use:Int, first:Int, close:Int,
			result:Array<CodeAction>):Void {
		var returns = expectedType(site, first, close) ?? "Dynamic";
		var cls = site.cls, fn = site.fn;
		var modifiers = cls != null && fn != null && fn.isStatic ? "static " : "";
		var stub = functionStub(site, site.state, cls, cls, modifiers, name, use + 1, close, returns);
		var id = "create-function:" + name, title = 'Create function \'$name\'';
		if (cls != null) {
			addMember(site.state, cls, diagnostic, id, title, stub, result);
			return;
		}
		if (fn == null)
			return;
		var file = site.state.source, end = fn.span.end;
		// An expression body's `;` belongs to it.
		for (index in use...site.tokens.length)
			if (CodeActionRewrite.startAt(site.tokens, index) >= end) {
				if (kindAt(site.tokens, index) == TokenKind.Semicolon)
					end = CodeActionRewrite.endAt(site.tokens, index);
				break;
			}
		var indent = CodeActionSyntax.leadingWhitespace(file, SourceEdits.lineStartAt(file, fn.span.start));
		var at = SourceEdits.lineEndAt(file, end);
		if (at > 0 && file.bytes.get(at - 1) == "\r".code)
			at--;
		var text = "\n\n" + indent + stub.replace("\n", "\n" + indent);
		push(site.state, diagnostic, id, title, at, CodeActionSyntax.matchLineEnding(text, file.text), result);
	}

	/** `function name(params):returns { throw … }`, its parameters typed after the arguments between the parentheses. */
	static function functionStub(site:UseSite, target:ModuleState, targetClass:Null<AstClass>, sameScope:Null<AstClass>,
			modifiers:String, name:String, open:Int, close:Int, returns:String):String {
		var tokens = site.tokens, params:Array<String> = [], used:Map<String, Bool> = [];
		var first = open + 1, depth = 0;
		for (index in open + 1...close + 1) {
			switch kindAt(tokens, index) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
					continue;
				case RightParen, RightBracket, RightBrace if (index < close):
					depth--;
					continue;
				case Comma if (depth == 0):
				default:
					if (index < close)
						continue;
			}
			if (index <= first)
				break;
			var from = first, written:Null<String> = null;
			first = index + 1;
			if (index - from > 2 && kindAt(tokens, from) == TokenKind.Identifier
				&& kindAt(tokens, from + 1) == TokenKind.Colon) {
				written = textAt(tokens, from);
				from += 2;
			}
			var last = index - 1;
			if (written == null && kindAt(tokens, last) == TokenKind.Identifier)
				written = textAt(tokens, last);
			var param = written == null || used.exists(written) ? "arg" + params.length : written;
			used.set(param, true);
			var type = typeOf(site, from, last, 0);
			params.push(param + ":" + (type == null || type == "Void" ? "Dynamic" : visibleType(site, target, type)));
		}
		var result = returns == "Void" ? returns : visibleType(site, target, returns);
		return '${modifiers}function $name(${params.join(", ")}):$result {\n\tthrow Exception("Not implemented");\n}';
	}

	/** `type` where every name in it means something in `target`; `Dynamic` otherwise. */
	static function visibleType(site:UseSite, target:ModuleState, type:String):String {
		var names:Map<String, Bool> = [
			for (name in [
				"Int",
				"Int64",
				"Float",
				"Bool",
				"String",
				"Void",
				"Array",
				"Map",
				"Null",
				"Dynamic",
				"Result",
				"Option",
				"Exception",
				"Bytes"
			])
				name => true
		];
		var ast = LanguageService.effectiveAst(target);
		if (ast != null) {
			for (decl in ast.classes)
				names.set(decl.name, true);
			for (decl in ast.enums)
				names.set(decl.name, true);
			for (decl in ast.interfaces)
				names.set(decl.name, true);
			for (decl in ast.aliases)
				names.set(decl.name, true);
			for (entry in ast.imports)
				names.set(entry.alias != null ? entry.alias : LanguageService.sourceName(entry.path), true);
		}
		var word = 0;
		for (index in 0...type.byteLength() + 1) {
			var c = index < type.byteLength() ? CodeActionText.byteAt(type, index) : 0;
			if (CodeActionSyntax.isSimpleIdentifier("_" + (c == 0
				? "" : CodeActionText.substring(type, index, index + 1)))
				&& c != 0)
				continue;
			if (index > word && !names.exists(CodeActionText.substring(type, word, index)))
				return "Dynamic";
			word = index + 1;
		}
		return type;
	}

	static function addMember(state:ModuleState, decl:AstClass, diagnostic:Diagnostic, id:String, title:String,
			stub:String, result:Array<CodeAction>):Void {
		var file = decl.span.file, brace = LanguageServiceCodeActions.findDeclarationCloseBrace(file, decl.span);
		if (brace < 0)
			return;
		var insertion = LanguageServiceCodeActions.memberInsertion(file, decl.span.start, brace, decl.fields,
			decl.methods, [stub]);
		push(state, diagnostic, id, title, insertion.offset, insertion.text, result);
	}

	static function push(state:ModuleState, diagnostic:Diagnostic, id:String, title:String, at:Int, text:String,
			result:Array<CodeAction>):Void {
		var file = state.source, actionId = diagnostic.code + ":" + id;
		if (result.exists(action -> action.id == actionId))
			return;
		result.push({
			id: actionId,
			title: title,
			diagnostic: diagnostic,
			preferred: false,
			kind: "quickfix",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, at, at),
					replacement: text,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	// --- Types at the use ---

	/** What the context of the expression `first...last` asks of it, or null where it asks nothing that is written. */
	static function expectedType(site:UseSite, first:Int, last:Int):Null<String> {
		var tokens = site.tokens;
		if (first <= 0 || last + 1 >= tokens.length)
			return null;
		var previous = kindAt(tokens, first - 1), next = kindAt(tokens, last + 1);
		if (next == TokenKind.Semicolon)
			switch previous {
				case LeftBrace, RightBrace, Semicolon, Else:
					return "Void";
				case RightParen:
					var open = CodeActionSyntax.findMatchingLeftParen(tokens, first - 1);
					if (open > 0
						&& (kindAt(tokens, open - 1) == TokenKind.If || kindAt(tokens, open - 1) == TokenKind.While
						|| kindAt(tokens, open - 1) == TokenKind.For))
						return "Void";
				case Colon if (CodeActionSyntax.isCaseOrDefaultColon(tokens, first - 1)):
					return "Void";
				default:
			}
		switch previous {
			case Return:
				var fn = site.fn;
				return fn == null || fn.result.match(InferredType)
					? null : CodeActionSyntax.formatStubType(fn.result, null);
			case Not, AndAnd, OrOr:
				return "Bool";
			case LeftParen if (first >= 2 && (kindAt(tokens, first - 2) == TokenKind.If
				|| kindAt(tokens, first - 2) == TokenKind.While)):
				return "Bool";
			case Assign:
				var start = CodeActionRewrite.statementStart(tokens, first);
				if (kindAt(tokens, start) == TokenKind.Var || kindAt(tokens, start) == TokenKind.Final)
					return start + 2 < first - 1 && kindAt(tokens,
						start + 2) == TokenKind.Colon ? slice(site, start + 3, first - 2) : null;
				return typeOf(site, start, first - 2, 0);
			case Plus, Minus, Star, Slash, Percent, Less, Greater, LessEqual, GreaterEqual, EqualEqual, NotEqual:
				return first >= 2 ? typeOf(site, first - 2, first - 2, 0) : null;
			default:
		}
		return switch next {
			case AndAnd, OrOr: "Bool";
			case Plus, Minus, Star, Slash, Percent, Less, Greater, LessEqual, GreaterEqual, EqualEqual, NotEqual
				if (last + 2 < tokens.length): typeOf(site, last + 2, last + 2, 0);
			default: null;
		};
	}

	/** The type of the value assigned to the member ending at `last`. */
	static function assignedType(site:UseSite, last:Int):Null<String> {
		if (last + 1 >= site.tokens.length)
			return null;
		switch kindAt(site.tokens, last + 1) {
			case Assign, PlusAssign, MinusAssign, StarAssign, SlashAssign:
				var semi = CodeActionRewrite.statementEnd(site.tokens, last + 2);
				return semi < 0 ? null : typeOf(site, last + 2, semi - 1, 0);
			case Increment, Decrement:
				return "Int";
			default:
				return null;
		}
	}

	/** The type of the expression `first...last` as far as its literals and the declarations it names say. */
	static function typeOf(site:UseSite, first:Int, last:Int, depth:Int):Null<String> {
		var tokens = site.tokens;
		if (depth > 6 || first > last)
			return null;
		if (kindAt(tokens, first) == TokenKind.LeftParen
			&& CodeActionSyntax.findMatchingRightParen(tokens, first, last) == last)
			return typeOf(site, first + 1, last - 1, depth + 1);
		if (kindAt(tokens, first) == TokenKind.New) {
			var end = first + 1;
			while (end + 1 <= last && kindAt(tokens, end + 1) != TokenKind.LeftParen
				&& kindAt(tokens, end + 1) != TokenKind.LeftBrace)
				end++;
			return end > last ? null : slice(site, first + 1, end);
		}
		var nested = 0, operators:Array<Int> = [];
		for (index in first...last + 1)
			switch kindAt(tokens, index) {
				case LeftParen, LeftBracket, LeftBrace:
					nested++;
				case RightParen, RightBracket, RightBrace:
					nested--;
				case EqualEqual, NotEqual, LessEqual, GreaterEqual, AndAnd, OrOr if (nested == 0):
					return "Bool";
				case Question, NullCoalesce if (nested == 0):
					return null;
				case Plus, Minus, Star, Slash, Percent if (nested == 0 && index > first):
					operators.push(index);
				default:
			}
		if (operators.length > 0) {
			var operands:Array<String> = [], from = first;
			for (operator in operators) {
				operands.push(typeOf(site, from, operator - 1, depth + 1) ?? "");
				from = operator + 1;
			}
			operands.push(typeOf(site, from, last, depth + 1) ?? "");
			if (operands.indexOf("String") >= 0)
				return "String";
			for (operand in operands)
				if (operand != "Int" && operand != "Float")
					return null;
			return operands.indexOf("Float") >= 0 || operators.exists(index -> kindAt(tokens, index) == TokenKind.Slash)
				? "Float" : "Int";
		}
		switch kindAt(tokens, first) {
			case Not:
				return "Bool";
			case Minus:
				return typeOf(site, first + 1, last, depth + 1);
			default:
		}
		if (first == last)
			return switch kindAt(tokens, first) {
				case Integer: "Int";
				case Float: "Float";
				case StringLiteral: "String";
				case BoolTrue, BoolFalse: "Bool";
				case This: site.cls == null ? null : site.cls.name;
				case Identifier: namedType(site, textAt(tokens, first), first, depth);
				default: null;
			};
		if (kindAt(tokens, first) == TokenKind.LeftBracket && kindAt(tokens, last) == TokenKind.RightBracket) {
			var end = first + 1, inner = 0;
			while (end < last && !(inner == 0 && kindAt(tokens, end) == TokenKind.Comma)) {
				switch kindAt(tokens, end) {
					case LeftParen, LeftBracket, LeftBrace: inner++;
					case RightParen, RightBracket, RightBrace: inner--;
					default:
				}
				end++;
			}
			var element = typeOf(site, first + 1, end - 1, depth + 1);
			return element == null ? null : 'Array<$element>';
		}
		var name = last, call = false;
		if (kindAt(tokens, last) == TokenKind.RightParen) {
			name = CodeActionSyntax.findMatchingLeftParen(tokens, last) - 1;
			call = true;
		}
		if (name < first || kindAt(tokens, name) != TokenKind.Identifier)
			return null;
		var member = textAt(tokens, name), owner = site.cls;
		if (name > first) {
			if (kindAt(tokens, name - 1) != TokenKind.Dot)
				return null;
			var receiver = typeOf(site, first, name - 2, depth + 1) ?? slice(site, first, name - 2);
			var found = CodeActionRewrite.lookupClass(site.service, site.state, receiver);
			if (found == null)
				return null;
			owner = found.decl;
		}
		if (owner != null)
			if (call) {
				for (method in owner.methods)
					if (method.name == member)
						return declared(method.result);
			} else
				for (field in owner.fields)
					if (field.name == member)
						return declared(field.type);
		if (call && name == first)
			for (fn in site.ast.functions)
				if (fn.name == member)
					return declared(fn.result);
		return null;
	}

	static function declared(type:Null<AstType>):Null<String>
		return type == null || type.match(InferredType) ? null : CodeActionSyntax.formatStubType(type, null);

	static function typeNamed(type:String):AstType
		return switch type {
			case "Int": IntType;
			case "Float": FloatType;
			case "Bool": BoolType;
			case "String": StringType;
			default: type.startsWith("Array<") || type.startsWith("Map<") ? AppliedType("Array", []) : NamedType(type);
		};

	/** A local, parameter or field `name` read at token `use`. */
	static function namedType(site:UseSite, name:String, use:Int, depth:Int):Null<String> {
		var tokens = site.tokens, model = site.service.modelOf(site.state);
		if (model != null)
			for (local in model.index.completionContext(CodeActionRewrite.startAt(tokens, use)).locals)
				if (local.name == name) {
					var type = Monomorphs.follow(local.type);
					if (CodeActionSyntax.isUsefulExplicitType(type))
						return LanguageService.compilerTypeName(type);
				}
		var fn = site.fn;
		if (fn != null) {
			var index = use - 1;
			while (index > 0 && CodeActionRewrite.startAt(tokens, index) >= fn.span.start) {
				if (textAt(tokens, index) == name && (kindAt(tokens, index - 1) == TokenKind.Var
					|| kindAt(tokens, index - 1) == TokenKind.Final)) {
					var semi = CodeActionRewrite.statementEnd(tokens, index);
					if (semi < 0)
						return null;
					var assign = index + 1;
					while (assign < semi && kindAt(tokens, assign) != TokenKind.Assign)
						assign++;
					if (kindAt(tokens, index + 1) == TokenKind.Colon)
						return slice(site, index + 2, assign - 1);
					return typeOf(site, assign + 1, semi - 1, depth + 1);
				}
				index--;
			}
			for (argument in fn.arguments)
				if (argument.name == name)
					return declared(argument.type);
		}
		var cls = site.cls;
		if (cls != null)
			for (field in cls.fields)
				if (field.name == name)
					return declared(field.type);
		return null;
	}
}
