package compiler.types.analysis;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.TokenTable;
import compiler.syntax.TokenTable.TokenId;
import compiler.types.analysis.BindingWalker.BindingKind;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;

/** A local the walk saw declared, and what the body did with it. */
private class LocalUse {
	public final name:String;
	public final kind:BindingKind;
	public final span:SourceSpan;
	public final isFunction:Bool;

	/** The pattern bindings of one case that share this name: a read of any of them reads all (`|` binds the name again). */
	public final group:Null<String>;

	public var read = false;
	public var written = false;

	public function new(name:String, kind:BindingKind, span:SourceSpan, isFunction:Bool, group:Null<String>) {
		this.name = name;
		this.kind = kind;
		this.span = span;
		this.isFunction = isFunction;
		this.group = group;
	}
}

/**
 * The parser's check of a body's locals, one walk per body:
 *
 * - It rejects writes to the locals Haxe does not let a body write: final locals and named local functions (`function f() {}`,
 *   which Haxe binds as a function, not a variable).
 * - It warns about each local the body never reads (`W1005`, docs/design/DEAD_CODE_WARNINGS.md): a variable, loop or
 *   comprehension variable, catch variable, pattern binding or named local function. Writing a local is not reading it, and a
 *   compound assignment (`x += 1`) reads it only to write it. Parameters are not reported, nor `scoped` locals (held for their
 *   cleanup), nor names starting with `_`, nor the locals the parser generates.
 *
 * It checks source binding identities before canonicalization erases declaration syntax. The result depends only on the
 * module's text, so it is the same for every entry point and typing order.
 */
class LocalBindingChecker extends BindingWalker {
	final finals:Map<String, Bool>;
	final functions:Map<String, Bool> = [];
	final file:Null<SourceFile>;
	final tokens:Null<TokenTable>;

	/** The locals declared, in declaration order, and by declaration. */
	final order:Array<String> = [];

	final locals:Map<String, LocalUse> = [];

	/** Declarations never reported: inline functions' parameters, `scoped` locals and the locals the parser generates. */
	final exempt:Map<String, Bool> = [];

	/** The pattern groups something read, and, while reporting, those already reported. */
	final readGroups:Map<String, Bool> = [];

	/** The case whose patterns are being bound, for grouping their bindings by name. */
	var patternCase:Null<String> = null;

	function new(finals:Map<String, Bool>, file:Null<SourceFile>, tokens:Null<TokenTable>) {
		super();
		this.finals = finals;
		this.file = file;
		this.tokens = tokens;
	}

	/**
	 * Checks a body and adds its unused-local warnings to `warnings`; without `file` (the standard library, a recovering parse)
	 * it only checks writes. `tokens` are the module's, to tell a name written in a branch `#if` left out.
	 */
	public static function check(arguments:Array<AstArgument>, statements:Array<AstStatement>, finals:Map<String, Bool>,
			?file:SourceFile, ?tokens:TokenTable, ?warnings:Array<Diagnostic>):Void {
		var checker = new LocalBindingChecker(finals, file, tokens);
		checker.walkFunction(arguments, statements);
		if (warnings != null)
			checker.report(warnings);
	}

	override function declared(name:String, declaration:String, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>):Void {
		var isFunction = false;
		switch initializer {
			case Lambda(arguments, _, _, _, _, named):
				if (named == true) {
					functions.set(declaration, true);
					isFunction = true;
				}
				// An inline function's parameters are declared again as locals at each call (`BindingWalker.inlineCall`).
				for (argument in arguments)
					exempt.set(BindingWalker.key(argument.name, argument.span), true);
			default:
		}
		var source = file;
		if (source == null || locals.exists(declaration))
			return;
		var group = kind == Pattern && patternCase != null ? patternCase + ":" + name : null;
		order.push(declaration);
		locals.set(declaration, new LocalUse(name, kind, nameSpan(source, declaration), isFunction, group));
	}

	override function used(name:String, declaration:Null<String>, span:SourceSpan):Void
		markRead(declaration);

	override function written(name:String, declaration:Null<String>, span:SourceSpan):Void {
		if (declaration == null)
			return;
		// A write to a field or element of a local reads the local.
		if (name.indexOf(".") >= 0) {
			markRead(declaration);
			return;
		}
		if (finals.exists(declaration))
			throw new CompileError(new Diagnostic(DiagnosticCode.READ_ONLY_BINDING,
				'Cannot reassign final local "$name"', span));
		if (functions.exists(declaration))
			throw new CompileError(new Diagnostic(DiagnosticCode.READ_ONLY_BINDING,
				'Cannot access function $name for writing', span));
		var local = locals.get(declaration);
		if (local != null)
			local.written = true;
	}

	function markRead(declaration:Null<String>):Void {
		if (declaration == null)
			return;
		var local = locals.get(declaration);
		if (local == null)
			return;
		local.read = true;
		var group = local.group;
		if (group != null)
			readGroups.set(group, true);
	}

	override function statement(value:AstStatement):Void
		switch value {
			case TemporaryDeclaration(local, _, _, span):
				exempt.set(BindingWalker.key(local.name, span), true);
				super.statement(value);
			// A scoped local is held for its cleanup at the end of the scope; it need not be read.
			case ScopedDeclaration(name, _, _, span):
				exempt.set(BindingWalker.key(name, span), true);
				super.statement(value);
			// `x++;` writes `x`; nothing reads the value.
			case Expression(PostfixIncrement(Variable(name, _), _, span), _):
				written(name, resolve(name), span);
			// `x += v` reads `x` only to write it: the parser spells it `x = x + v` with the read at the target.
			case Assignment(name, assigned, span):
				var operand = compoundOperand(name, assigned, span);
				if (operand == null)
					super.statement(value);
				else {
					expression(operand);
					written(name, resolve(name), span);
				}
			default:
				super.statement(value);
		}

	override function expression(value:AstExpression):Void
		switch value {
			// The value of `(x += v)` is the local's new value, which the enclosing expression reads.
			case AssignmentValue(Assignment(name, _, _), span):
				used(name, resolve(name), span);
				super.expression(value);
			default:
				super.expression(value);
		}

	override function bindCasePatterns(patterns:Array<AstExpression>, span:SourceSpan):Void {
		var outer = patternCase;
		patternCase = Std.string(span.start);
		super.bindCasePatterns(patterns, span);
		patternCase = outer;
	}

	override function bindPattern(pattern:AstExpression, span:SourceSpan):Void {
		switch pattern {
			case TemporaryVariable(local, variableSpan):
				exempt.set(BindingWalker.key(local.name, variableSpan), true);
			default:
		}
		super.bindPattern(pattern, span);
	}

	/** The value a compound assignment combines with the local's own value, or null for any other assignment. */
	static function compoundOperand(name:String, assigned:AstExpression, span:SourceSpan):Null<AstExpression> {
		var left:Null<AstExpression> = null, right:Null<AstExpression> = null;
		switch assigned {
			case Add(l, r, _), Sub(l, r, _), Mul(l, r, _), Div(l, r, _), Mod(l, r, _), BitAnd(l, r, _), BitOr(l, r, _),
				BitXor(l, r, _), ShiftLeft(l, r, _), ShiftRight(l, r, _), UnsignedShiftRight(l, r, _):
				left = l;
				right = r;
			default:
				return null;
		}
		return switch left {
			// In `x = x + v` the read follows the `=`; only the compound form puts it at the assignment's start.
			case Variable(read, readSpan) if (read == name && readSpan.start == span.start): right;
			default: null;
		};
	}

	function report(warnings:Array<Diagnostic>):Void {
		for (declaration in order) {
			var local = locals.get(declaration);
			if (local == null || local.read || local.kind == Parameter || exempt.exists(declaration)
				|| !isSourceName(local.name) || mentionedInactive(local.name, local.span.start))
				continue;
			// A name bound by several alternatives of a case is one local: reported once, at its first binding, and renamed in
			// every alternative, which must bind the same names.
			var group = local.group, spans = [local.span];
			if (group != null) {
				if (readGroups.exists(group))
					continue;
				readGroups.set(group, true);
				for (other in order) {
					var alternative = locals.get(other);
					if (alternative != null && alternative != local && alternative.group == group)
						spans.push(alternative.span);
				}
			}
			var what = local.isFunction ? "local function" : "local";
			var message = local.written
				? 'Local ${local.name} is assigned but never read' : 'Unused $what ${local.name}';
			warnings.push(new Diagnostic(DiagnosticCode.UNUSED_LOCAL, message, local.span, Warning, [
				{
					id: "prefix-underscore",
					title: 'Rename to _${local.name}',
					edits: [for (span in spans) {span: span, replacement: "_" + local.name}]
				}
			]));
		}
	}

	/** Whether `name` is one a source can declare and does not opt out with `_`. Generated locals have other names. */
	static function isSourceName(name:String):Bool {
		if (name.length == 0)
			return false;
		var first = StringTools.fastCodeAt(name, 0);
		if (!(first >= "a".code && first <= "z".code) && !(first >= "A".code && first <= "Z".code))
			return false;
		for (index in 1...name.length)
			if (!isIdentifierPart(StringTools.fastCodeAt(name, index)))
				return false;
		return true;
	}

	public static inline function isIdentifierPart(code:Int):Bool
		return code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code
			|| code >= "0".code && code <= "9".code || code == "_".code;

	/**
	 * The span of the name a declaration key names: where the name is first written as a word from the declaration's start
	 * (after `var`, `for (`, `catch (` or `function`), or the declaration's start when the source does not have it there.
	 */
	static function nameSpan(source:SourceFile, declaration:String):SourceSpan {
		var separator = declaration.lastIndexOf("@"),
			name = declaration.substring(0, separator),
			start = Std.parseInt(declaration.substring(separator + 1)) ?? 0,
			at = wordAt(source.bytes, name, start);
		return at < 0 ? new SourceSpan(source, start, start) : new SourceSpan(source, at, at + name.length);
	}

	/**
	 * The first byte offset from `from` where `name` is written as a whole word, or -1. Spans count bytes, so the search does
	 * too: a name is ASCII, and no byte of a multi-byte character is one.
	 */
	public static function wordAt(bytes:haxe.io.Bytes, name:String, from:Int):Int {
		var length = name.length, last = bytes.length - length, first = StringTools.fastCodeAt(name, 0);
		var at = from < 0 ? 0 : from;
		while (at <= last) {
			if (bytes.get(at) == first && (at == 0 || !isIdentifierPart(bytes.get(at - 1)))
				&& (at + length >= bytes.length || !isIdentifierPart(bytes.get(at + length)))) {
				var index = 1;
				while (index < length && bytes.get(at + index) == StringTools.fastCodeAt(name, index))
					index++;
				if (index == length)
					return at;
			}
			at++;
		}
		return -1;
	}

	/**
	 * Whether `name` is written after `from` where the lexer made no token of it: in a branch `#if` left out, which may read the
	 * local under another configuration. A comment or a string has no token there either, which only leaves a warning out.
	 */
	function mentionedInactive(name:String, from:Int):Bool {
		var source = file, table = tokens;
		if (source == null || table == null || source.text.indexOf("#if") < 0)
			return false;
		var bytes = source.bytes, at = wordAt(bytes, name, from);
		while (at >= 0) {
			if (!tokenStartsAt(table, at))
				return true;
			at = wordAt(bytes, name, at + name.length);
		}
		return false;
	}

	static function tokenStartsAt(table:TokenTable, offset:Int):Bool {
		var low = 0, high = table.length - 1;
		while (low <= high) {
			var middle = (low + high) >> 1, start = table.start(TokenId.ofRow(middle));
			if (start == offset)
				return true;
			if (start < offset)
				low = middle + 1;
			else
				high = middle - 1;
		}
		return false;
	}
}
