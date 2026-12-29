package compiler.types.analysis;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.types.analysis.BindingWalker.BindingKind;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;

/** The parts of a module `#if` left out (`ConditionalSource.inactive`) that a body may read a local in: those before `end`. */
typedef InactiveCode = {
	final ranges:Array<Int>;

	/** Where the body ends. */
	final end:Int;
}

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
	final finals:Map<Int, Bool>;
	/** The named local functions; this and the two tables below are made with their first entry, which most bodies lack. */
	var functions:Null<Map<Int, Bool>> = null;
	final file:Null<SourceFile>;
	final inactive:Null<InactiveCode>;

	/** The locals declared, in declaration order, and by declaration. */
	final order:Array<Int> = [];

	final locals:Map<Int, LocalUse> = [];

	/** Declarations never reported: inline functions' parameters, `scoped` locals and the locals the parser generates. */
	var exempt:Null<Map<Int, Bool>> = null;

	/** The pattern groups something read, and, while reporting, those already reported. */
	var readGroups:Null<Map<String, Bool>> = null;

	/** The case whose patterns are being bound, for grouping their bindings by name. */
	var patternCase:Null<String> = null;

	function new(finals:Map<Int, Bool>, file:Null<SourceFile>, inactive:Null<InactiveCode>) {
		super();
		this.finals = finals;
		this.file = file;
		this.inactive = inactive;
	}

	/**
	 * Checks a body and adds its unused-local warnings to `warnings`; without them (the standard library, a recovering parse)
	 * it only checks writes and the declarations' identities. `inactive` is the code `#if` left out, where a name written may
	 * read the local under another configuration.
	 */
	public static function check(arguments:Array<AstArgument>, statements:Array<AstStatement>, finals:Map<Int, Bool>,
			?file:SourceFile, ?inactive:InactiveCode, ?warnings:Array<Diagnostic>):Void {
		var checker = new LocalBindingChecker(finals, file, inactive);
		checker.walkFunction(arguments, statements);
		if (warnings != null)
			checker.report(warnings);
	}

	public static function checkBody(arguments:Array<AstArgument>, body:AstBody, finals:Map<Int, Bool>,
			?file:SourceFile, ?inactive:InactiveCode, ?warnings:Array<Diagnostic>):Void {
		var checker = new LocalBindingChecker(finals, file, inactive);
		checker.walkFunctionBody(arguments, body);
		if (warnings != null)
			checker.report(warnings);
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		var isFunction = false;
		switch initializer {
			case Lambda(arguments, _, _, _, _, named):
				if (named == true) {
					declareFunction(declaration);
					isFunction = true;
				}
				// An inline function's parameters are declared again as locals at each call (`BindingWalker.inlineCall`).
				for (argument in arguments)
					exemption(argument.span.start);
			default:
		}
		var known = locals.get(declaration);
		if (known != null) {
			// Only the same binding is declared twice at one identity: an inline function's parameters at each call.
			if (known.name != name)
				throw new compiler.core.InternalError('"${known.name}" and "$name" are declared with one identity, $declaration',
					nameSpan);
			return;
		}
		var source = file;
		if (source == null)
			return;
		var group = kind == Pattern && patternCase != null ? patternCase + ":" + name : null;
		order.push(declaration);
		// Where the parser read the name; a declaration the parser generated has none, and is reported at its start.
		var at = nameSpan ?? declarationStart(source, declaration);
		locals.set(declaration, new LocalUse(name, kind, at, isFunction, group));
	}

	override function used(name:String, declaration:Int, span:SourceSpan):Void
		markRead(declaration);

	override function written(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration == BindingWalker.NONE)
			return;
		// A write to a field or element of a local reads the local.
		if (name.contains(".")) {
			markRead(declaration);
			return;
		}
		if (finals.exists(declaration))
			throw new CompileError(new Diagnostic(DiagnosticCode.READ_ONLY_BINDING,
				'Cannot reassign final local "$name"', span));
		var named = functions;
		if (named != null && named.exists(declaration))
			throw new CompileError(new Diagnostic(DiagnosticCode.READ_ONLY_BINDING,
				'Cannot access function $name for writing', span));
		var local = locals.get(declaration);
		if (local != null)
			local.written = true;
	}

	function markRead(declaration:Int):Void {
		var local = locals.get(declaration);
		if (local == null)
			return;
		local.read = true;
		var group = local.group;
		if (group != null)
			readGroup(group);
	}

	function declareFunction(declaration:Int):Void {
		var table = functions;
		if (table == null)
			functions = table = [];
		table.set(declaration, true);
	}

	function exemption(declaration:Int):Void {
		var table = exempt;
		if (table == null)
			exempt = table = [];
		table.set(declaration, true);
	}

	function isExempt(declaration:Int):Bool {
		var table = exempt;
		return table != null && table.exists(declaration);
	}

	function readGroup(group:String):Void {
		var table = readGroups;
		if (table == null)
			readGroups = table = [];
		table.set(group, true);
	}

	override function statement(value:AstStatement):Void
		switch value {
			case TemporaryDeclaration(local, _, _, _):
				exemption(local.declaration);
				super.statement(value);
			// A scoped local is held for its cleanup at the end of the scope; it need not be read.
			case ScopedDeclaration(_, _, _, _, nameSpan):
				exemption(nameSpan.start);
				super.statement(value);
			// `x++;` writes `x`; nothing reads the value.
			case Expression(PostfixIncrement(Variable(name, _), _, span), _):
				written(name, resolve(name), span);
			// `x += v` reads `x` only to write it: the parser marks it, and spells it `x = x + v`.
			case Assignment(name, assigned, span, true):
				var operand = compoundOperand(assigned);
				if (operand != null)
					expression(operand);
				written(name, resolve(name), span);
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
			case TemporaryVariable(local, _):
				exemption(local.declaration);
			default:
		}
		super.bindPattern(pattern, span);
	}

	override function declaredColumnar(body:AstBody, name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializerId:AstExprId, nameSpan:Null<SourceSpan>):Void {
		var isFunction = false;
		if (initializerId != AstExprId.NONE && body.exprKindAt(initializerId) == KLambda) {
			var coldData = body.cold;
			var lam = (coldData != null
				&& coldData.lambdas != null) ? coldData.lambdas[body.exprArg0At(initializerId)] : null;
			if (lam != null) {
				if (lam.isNamed == 2) {
					declareFunction(declaration);
					isFunction = true;
				}
				for (arg in lam.arguments)
					exemption(body.extraSpanAt(arg.span).start);
			}
		}
		var known = locals.get(declaration);
		if (known != null) {
			if (known.name != name)
				throw new compiler.core.InternalError('"${known.name}" and "$name" are declared with one identity, $declaration',
					nameSpan);
			return;
		}
		var source = file;
		if (source == null)
			return;
		var group = kind == Pattern && patternCase != null ? patternCase + ":" + name : null;
		order.push(declaration);
		var at = nameSpan ?? declarationStart(source, declaration);
		locals.set(declaration, new LocalUse(name, kind, at, isFunction, group));
	}

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		switch body.stmtKindAt(id) {
			case STemporaryDeclaration:
				var local = body.decodeTemporaryAt(body.stmtArg0At(id));
				exemption(local.declaration);
				super.columnarStatement(body, id);
			case SScopedDeclaration:
				var arg2 = body.stmtArg2At(id);
				var nameSpan = arg2 >= 0 ? body.extraSpanAt(arg2) : body.extraSpanAt(body.poolAt(~arg2 + 1));
				exemption(nameSpan.start);
				super.columnarStatement(body, id);
			case SExpression:
				var eId:AstExprId = body.stmtArg0At(id);
				if (body.exprKindAt(eId) == KPostfixIncrement) {
					var targetId:AstExprId = body.exprArg0At(eId);
					if (body.exprKindAt(targetId) == KVariable) {
						var name = body.strings[body.exprArg0At(targetId)];
						written(name, resolve(name), body.exprSpanAt(eId));
						return;
					}
				}
				super.columnarStatement(body, id);
			case SAssignment:
				var arg2 = body.stmtArg2At(id);
				if ((arg2 & 3) == 2) {
					var name = body.strings[body.stmtArg0At(id)];
					var operand = compoundOperandColumnar(body, body.stmtArg1At(id));
					if (operand != AstExprId.NONE)
						columnarExpression(body, operand);
					written(name, resolve(name), body.stmtSpanAt(id));
				} else {
					super.columnarStatement(body, id);
				}
			default:
				super.columnarStatement(body, id);
		}
	}

	override function columnarExpression(body:AstBody, id:AstExprId):Void {
		if (body.exprKindAt(id) == KAssignmentValue) {
			var storeId:AstStmtId = body.exprArg0At(id);
			if (body.stmtKindAt(storeId) == SAssignment) {
				var name = body.strings[body.stmtArg0At(storeId)];
				used(name, resolve(name), body.exprSpanAt(id));
			}
		}
		super.columnarExpression(body, id);
	}

	override function bindColumnarCasePatterns(body:AstBody, start:Int, count:Int, span:SourceSpan):Void {
		var outer = patternCase;
		patternCase = Std.string(span.start);
		super.bindColumnarCasePatterns(body, start, count, span);
		patternCase = outer;
	}

	override function bindColumnarPattern(body:AstBody, patternId:AstExprId, span:SourceSpan):Void {
		if (body.exprKindAt(patternId) == KTemporaryVariable)
			exemption(body.decodeTemporaryAt(body.exprArg0At(patternId)).declaration);
		super.bindColumnarPattern(body, patternId, span);
	}

	static function compoundOperandColumnar(body:AstBody, id:AstExprId):AstExprId
		return switch body.exprKindAt(id) {
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitOr | KBitXor | KShiftLeft | KShiftRight
				| KUnsignedShiftRight: body.exprArg1At(id);
			default: AstExprId.NONE;
		};

	/** The value a compound assignment (`x op= v`, spelled `x = x op v`) combines with the local's own value. */
	static function compoundOperand(assigned:AstExpression):Null<AstExpression>
		return switch assigned {
			case Add(_, right, _), Sub(_, right, _), Mul(_, right, _), Div(_, right, _), Mod(_, right, _),
				BitAnd(_, right, _),
				BitOr(_, right, _), BitXor(_, right, _), ShiftLeft(_, right, _), ShiftRight(_, right, _),
				UnsignedShiftRight(_, right, _): right;
			default: null;
		};

	function report(warnings:Array<Diagnostic>):Void {
		reportHiddenTypes(warnings);
		for (declaration in order) {
			var local = locals.get(declaration);
			if (local == null || local.read || local.kind == Parameter || isExempt(declaration)
				|| !isSourceName(local.name) || mentionedInactive(local.name, local.span.start))
				continue;
			// A name bound by several alternatives of a case is one local: reported once, at its first binding, and renamed in
			// every alternative, which must bind the same names.
			var group = local.group, spans = [local.span];
			if (group != null) {
				var read = readGroups;
				if (read != null && read.exists(group))
					continue;
				readGroup(group);
				for (other in order) {
					var alternative = locals.get(other);
					if (alternative != null && alternative != local && alternative.group == group)
						spans.push(alternative.span);
				}
			}
			var what = local.isFunction ? "local function" : "local";
			var message = local.written
				? 'Local ${local.name} is assigned but never read' : 'Unused $what ${local.name}';
			// The rename needs the name's span; a declaration known only by its start gets no fix.
			var named = [for (span in spans) if (span.end > span.start) span];
			warnings.push(new Diagnostic(DiagnosticCode.UNUSED_LOCAL, message, local.span, Warning,
				named.length == spans.length ? [
					{
						id: "prefix-underscore",
						title: 'Rename to _${local.name}',
						edits: [for (span in named) {span: span, replacement: "_" + local.name}]
					}
				] : []));
		}
	}

	/**
	 * W1008: a local named as a built-in type with statics hides them where it is in scope, so `Int.MAX` there names the local
	 * (`BuiltinMethods.staticOf`). Reported at each such local, parameters included.
	 */
	function reportHiddenTypes(warnings:Array<Diagnostic>):Void {
		for (declaration in order) {
			var local = locals.get(declaration);
			// A built-in type's name starts with a capital, which few locals' do.
			if (local == null || isExempt(declaration) || local.name.isEmpty()
				|| !isCapital(StringTools.fastCodeAt(local.name, 0)))
				continue;
			var statics = compiler.runtime.BuiltinMethods.staticsOf(local.name);
			if (statics == null || statics.length == 0)
				continue;
			var what = local.kind == Parameter ? "parameter" : local.isFunction ? "local function" : "local";
			warnings.push(new Diagnostic(DiagnosticCode.HIDDEN_BUILTIN_TYPE,
				'The $what ${local.name} hides the built-in type ${local.name}: ${local.name}.${statics[0]} here names the $what',
				local.span, Warning));
		}
	}

	static inline function isCapital(code:Int):Bool
		return code >= "A".code && code <= "Z".code;

	/** Whether `name` is one a source can declare and does not opt out with `_`. Generated locals have other names. */
	static function isSourceName(name:String):Bool {
		if (name.isEmpty())
			return false;
		// Read in place, allocating nothing: in an ASCII name a code unit is a byte, and any other is refused at its first unit
		// that is not.
		var first = StringTools.fastCodeAt(name, 0);
		if (!(first >= "a".code && first <= "z".code) && !(first >= "A".code && first <= "Z".code))
			return false;
		for (index in 1...name.byteLength())
			if (!isIdentifierPart(StringTools.fastCodeAt(name, index)))
				return false;
		return true;
	}

	public static inline function isIdentifierPart(code:Int):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
			|| (code >= "0".code && code <= "9".code) || code == "_".code;

	/** The start of a declaration, as an empty span: for one without the span of its name. A temporary's is none. */
	static function declarationStart(source:SourceFile, declaration:Int):SourceSpan {
		var start = declaration < 0 ? 0 : declaration;
		return new SourceSpan(source, start, start);
	}

	/**
	 * The first byte offset from `from` where `name` is written as a whole word, or -1. Spans count bytes, so the search does
	 * too: a name is ASCII, and no byte of a multi-byte character is one.
	 */
	/** The first offset from `from` before `limit` in `bytes` where `name` is written as a whole word, or -1. */
	public static function wordAt(bytes:haxe.io.Bytes, name:String, from:Int, limit:Int):Int {
		var length = name.byteLength(),
			last = (limit > bytes.length ? bytes.length : limit) - length,
			first = StringTools.fastCodeAt(name, 0);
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
	 * Whether `name` is written after `from`, before the body ends, in code `#if` left out (`inactive`), which may read the
	 * local under another configuration.
	 */
	function mentionedInactive(name:String, from:Int):Bool {
		var source = file, code = inactive;
		if (source == null || code == null)
			return false;
		var ranges = code.ranges, index = 0;
		while (index < ranges.length) {
			var start = ranges[index], end = ranges[index + 1];
			index += 2;
			if (end <= from)
				continue;
			if (start >= code.end)
				break;
			if (wordAt(source.bytes, name, start < from ? from : start, end < code.end ? end : code.end) >= 0)
				return true;
		}
		return false;
	}
}
