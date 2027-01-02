package compiler.service;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A static that can change and does not say why it may be shared. */
typedef SharedMutableStatic = {
	/** The offset of its name, where it is reported. */
	final start:Int;

	/** The static's name. */
	final name:String;

	/** `var` or `final`, as declared. */
	final kind:String;
}

/**
 * Finds the statics that can change and do not say why they may be shared (rule `shared-mutable-static`). A process that runs
 * one job after another, such as a compile server, or several at once on threads, keeps whatever a static holds from one job
 * for the next. A static that can change is either moved into an object the job owns, or says why it may be shared with
 * `@:processWide("reason")` (a cache of something that cannot change, an identity table, a count for diagnostics) or
 * `@:threadScoped("reason")` (one a job sets and clears on its own thread), and the reason is not empty.
 *
 * A static that can change is a `static var` (a module-level `var` too) that has storage, so not a property both of whose
 * accessors are written without it (`(get, never)`) and no `@:isVar`; or a `static final` (a module-level `final` too) that
 * starts as an empty collection (`[]`) or a new container (`new Map()`, `new StringBuf()`, a lock: `CONTAINERS`). An `inline`
 * one is a constant, a `final` holding a constant table (`[1, 2]`) or any other object is not one (a span, a profile: a value
 * whose fields are final), and neither is a `final` declared read-only (a type named `ReadOnly...`, such as `ReadOnlyArray` or
 * `ReadOnlyMap`): an empty value its owners share, which the type keeps them from writing into.
 *
 * The tokens lex every branch of a conditional, so a declaration in an inactive branch is checked too. A module-level
 * declaration is one outside every brace; a file whose branches open braces they do not close (`#if a class A { #else class B {
 * #end`) reads as more deeply nested, so its module-level declarations go unseen rather than its fields being taken for them.
 */
class SharedMutableStatics {
	/** What the rule says of a static it finds. */
	public static function message(shared:SharedMutableStatic):String
		return 'static ${shared.kind} ${shared.name} can keep state from one job for the next: move it into an object the job '
			+ 'owns, or say why it may be shared with @:processWide("reason") or @:threadScoped("reason")';

	/** `code` is a file's code tokens, every branch of its conditionals included (`FormatTokenTools.code`). */
	public static function find(code:Array<FormatToken>):Array<SharedMutableStatic> {
		var found:Array<SharedMutableStatic> = [], depth = 0;
		for (index in 0...code.length) {
			var kind = FormatTokenTools.codeKind(code[index]);
			if (kind == TokenKind.LeftBrace)
				depth++;
			else if (kind == TokenKind.RightBrace)
				depth--;
			else if ((kind == TokenKind.Var || kind == TokenKind.Final) && index + 1 < code.length
				&& is(code[index + 1], TokenKind.Identifier)) {
				var declaration = declarationBefore(code, index);
				if (declaration.isInline || (!declaration.isStatic && depth != 0) || declaration.saysWhy)
					continue;
				var changes = kind == TokenKind.Var ? hasStorage(code, index + 2,
					declaration.isVar) : startsMutable(code,
					index + 2);
				if (changes)
					found.push({
						start: code[index + 1].start,
						name: code[index + 1].text,
						kind: kind == TokenKind.Var ? "var" : "final"
					});
			}
		}
		return found;
	}

	/**
	 * What the modifiers and metadata before the `var` or `final` at `index` say: whether it is static or inline, has `@:isVar`,
	 * and gives a reason to be shared.
	 */
	static function declarationBefore(code:Array<FormatToken>, index:Int):{
		isStatic:Bool,
		isInline:Bool,
		isVar:Bool,
		saysWhy:Bool
	} {
		var result = {
			isStatic: false,
			isInline: false,
			isVar: false,
			saysWhy: false
		};
		var at = index - 1;
		while (at >= 0) {
			var token = code[at], kind = FormatTokenTools.codeKind(token);
			if (kind == TokenKind.Static)
				result.isStatic = true;
			else if (kind == TokenKind.Inline)
				result.isInline = true;
			else if (kind == TokenKind.Public || kind == TokenKind.Private
				|| (kind == TokenKind.Identifier && MODIFIERS.indexOf(token.text) >= 0)) {} else {
				// Metadata, `@:name` or `@:name(arguments)`, read from its end.
				var close = at, open = -1;
				if (kind == TokenKind.RightParen) {
					open = matchingOpen(code, at);
					if (open < 0)
						break;
					at = open - 1;
				}
				if (at < 0 || !is(code[at], TokenKind.Identifier))
					break;
				var name = code[at].text;
				if (at >= 1 && is(code[at - 1], TokenKind.Colon))
					at--;
				if (at < 1 || !is(code[at - 1], TokenKind.At))
					break;
				at--;
				if (name == "isVar")
					result.isVar = true;
				else if ((name == "processWide" || name == "threadScoped") && open >= 0 && close == open + 2
					&& is(code[open + 1], TokenKind.StringLiteral) && code[open + 1].text.byteLength() > 2)
					result.saysWhy = true;
			}
			at--;
		}
		return result;
	}

	/** Words Haxe reads as modifiers of a field, which its lexer leaves identifiers. */
	static final MODIFIERS:std.collections.ReadonlyArray<String> = ["override", "dynamic", "macro", "extern"];

	/**
	 * Whether the `var` whose name ends before `index` has storage: it does unless it is a property both of whose accessors do
	 * without it (`get`, `set`, `never`) and it has no `@:isVar`.
	 */
	static function hasStorage(code:Array<FormatToken>, index:Int, isVar:Bool):Bool {
		if (isVar || index >= code.length || !is(code[index], TokenKind.LeftParen))
			return true;
		var close = matchingClose(code, index);
		for (at in index + 1...close)
			if (code[at].text == "default" || code[at].text == "null")
				return true;
		return false;
	}

	/**
	 * Whether the `final` whose name ends before `index` starts as an empty collection or a new object, and is not declared
	 * read-only.
	 */
	static function startsMutable(code:Array<FormatToken>, index:Int):Bool {
		var at = index;
		if (at < code.length && is(code[at], TokenKind.Colon)) {
			// The type's last name before its parameters: `haxe.ds.ReadOnlyArray<String>` is a ReadOnlyArray.
			at++;
			var typeName = "";
			while (at < code.length && (is(code[at], TokenKind.Identifier) || is(code[at], TokenKind.Dot))) {
				if (is(code[at], TokenKind.Identifier))
					typeName = code[at].text;
				at++;
			}
			if (typeName.startsWith("ReadOnly") || typeName.startsWith("Readonly"))
				return false;
			var nesting = 0;
			while (at < code.length) {
				var kind = FormatTokenTools.codeKind(code[at]);
				if (nesting == 0 && (kind == TokenKind.Assign || kind == TokenKind.Semicolon))
					break;
				if (kind == TokenKind.Less || kind == TokenKind.LeftParen || kind == TokenKind.LeftBrace)
					nesting++;
				else if (kind == TokenKind.Greater || kind == TokenKind.RightParen || kind == TokenKind.RightBrace)
					nesting--;
				at++;
			}
		}
		if (at + 1 >= code.length || !is(code[at], TokenKind.Assign))
			return false;
		if (is(code[at + 1], TokenKind.LeftBracket))
			return at + 2 < code.length && is(code[at + 2], TokenKind.RightBracket);
		if (!is(code[at + 1], TokenKind.New))
			return false;
		// The type's last name: `new haxe.ds.StringMap()` is a StringMap.
		var name = "";
		at += 2;
		while (at < code.length && (is(code[at], TokenKind.Identifier) || is(code[at], TokenKind.Dot))) {
			if (is(code[at], TokenKind.Identifier))
				name = code[at].text;
			at++;
		}
		return CONTAINERS.indexOf(name) >= 0;
	}

	/** The library's types whose values change after `new`: collections, buffers, and the thread-local slot and locks. */
	static final CONTAINERS:std.collections.ReadonlyArray<String> = [
		"Array", "List", "Map", "StringMap", "IntMap", "ObjectMap", "EnumValueMap", "HashMap", "BalancedTree",
		"GenericStack", "Vector",
		"StringBuf", "BytesBuffer", "Tls", "ThreadLocal", "Mutex", "Lock", "Deque"
	];

	static function matchingOpen(code:Array<FormatToken>, close:Int):Int {
		var nesting = 0, at = close;
		while (at >= 0) {
			var kind = FormatTokenTools.codeKind(code[at]);
			if (kind == TokenKind.RightParen)
				nesting++;
			else if (kind == TokenKind.LeftParen && --nesting == 0)
				return at;
			at--;
		}
		return -1;
	}

	static function matchingClose(code:Array<FormatToken>, open:Int):Int {
		var nesting = 0, at = open;
		while (at < code.length) {
			var kind = FormatTokenTools.codeKind(code[at]);
			if (kind == TokenKind.LeftParen)
				nesting++;
			else if (kind == TokenKind.RightParen && --nesting == 0)
				return at;
			at++;
		}
		return code.length;
	}

	static function is(token:FormatToken, kind:TokenKind):Bool
		return FormatTokenTools.codeKind(token) == kind;
}
