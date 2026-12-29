package lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.LocalBindingChecker;
import lint.ShadowedLocalRename.ShadowRename;

/** A `var` statement whose locals are never reassigned (rule `prefer-final`): `--fix` writes its keyword `final`. */
typedef FinalCandidate = {
	/** Where its `var` keyword is written. */
	final start:Int;

	/** The locals it declares, in order. */
	final names:Array<String>;
}

/** A local declared where a local or parameter of the same name is already visible (rule `shadowed-local`). */
typedef ShadowedLocal = {
	/** Where the inner name is written. */
	final start:Int;

	final name:String;

	/** What the inner and the outer binding are: "local", "parameter", "loop variable", ... */
	final what:String;

	final outerWhat:String;

	/** Where the outer binding's name is written. */
	final outerStart:Int;
}

/** What LocalBindingLint finds in a file. */
typedef LocalBindings = {
	final finals:Array<FinalCandidate>;
	final shadows:Array<ShadowedLocal>;

	/** How `--fix` renames each of `shadows`, in the same order; empty unless `find` is asked for them. */
	final renames:Array<ShadowRename>;
}

/**
 * The two opt-in lint rules that read a body's bindings (LintCommand): `prefer-final` and `shadowed-local`. Each function
 * body is walked the way the typer scopes it (`BindingWalker`), so a name resolves to the declaration it means, however
 * a sibling block, loop, catch, lambda or case pattern declares it again.
 *
 * - `prefer-final` names each `var` statement all of whose locals have an initializer and are never written. A write is what
 *   the parser rejects for a `final` local (`LocalBindingChecker`): an assignment, a compound assignment, `++` or `--`, in the
 *   body or in a lambda or local function inside it. Writing a field or an element of a local (`p.x = 1`, `list[0] = 1`) does
 *   not rebind it, and a `final` allows it, as in Haxe. A statement declaring several locals (`var a = 1, b = 2;`) has one
 *   keyword, so it is named only when every one of them qualifies. A local whose name the code `#if` leaves out mentions may
 *   be written under another configuration, so it is not named.
 * - `shadowed-local` names each local, loop, catch, comprehension or pattern variable, lambda parameter or local function
 *   declared where another local or parameter of the function with its name is visible: from then on the inner one hides it.
 *   The alternatives of one case pattern (`case A(x) | B(x):`) bind one name, and are not named against each other; nor is a
 *   name starting with `_`. `--fix` renames the inner one where that is provably safe (ShadowedLocalRename).
 *
 * Bodies are parsed with no defines: the code `#if` leaves out is not walked. A file that does not parse is not judged.
 */
class LocalBindingLint extends BindingWalker {
	/** What `prefer-final` says of a statement it finds. */
	public static function finalMessage(candidate:FinalCandidate):String
		return candidate.names.length == 1
			? 'local "${candidate.names[0]}" is never reassigned; declare it final'
			: 'locals ${[for (name in candidate.names) '"$name"'].join(", ")} are never reassigned; declare them final';

	final source:SourceFile;
	final inactive:Array<Int>;

	/** The kind of each declaration seen, and where its name is written. */
	final kinds:Map<Int, BindingKind> = [];

	/** Declarations written (rebound), by identity. */
	final writes:Map<Int, Bool> = [];

	/** For each `var` keyword: the declarations of its statement, and whether each has an initializer. */
	final statementsAt:Map<Int, Array<{declaration:Int, name:String, initialized:Bool}>> = [];

	final keywordOrder:Array<Int> = [];

	/** The declarations already reported as shadowing, so a body walked again (an inline function's) reports once. */
	final reported:Map<Int, Bool> = [];

	final shadows:Array<ShadowedLocal> = [];

	/** While a case's patterns are bound: how many bindings were visible before them. Its own alternatives are above it. */
	var patternFloor = -1;

	function new(source:SourceFile, inactive:Array<Int>) {
		super();
		this.source = source;
		this.inactive = inactive;
	}

	/** What both rules find in the file at `path` with text `text`, with the shadows' fixes if `renames`; null when it does not parse. */
	public static function find(path:String, text:String, renames = false):Null<LocalBindings> {
		var file = new SourceFile(path, text);
		var parsed:Null<{program:AstProgram, inactive:Array<Int>}> = try {
			var conditional = ConditionalCompilation.process(file, [], false);
			{
				program: new Parser(new Lexer(file, conditional.text).tokenizeTable(), null, conditional.inactive)
					.parseProgram(),
				inactive: conditional.inactive
			};
		} catch (_:haxe.Exception) null;
		if (parsed == null)
			return null;
		var lint = new LocalBindingLint(file, parsed.inactive);
		for (fn in functionsOf(parsed.program))
			lint.walkDeclaration(() -> lint.walkFunctionBody(fn.arguments, fn.body));
		for (initializer in initializersOf(parsed.program))
			lint.walkDeclaration(() -> lint.expression(initializer));
		return {
			finals: lint.finals(),
			shadows: lint.shadows,
			renames: renames && lint.shadows.length > 0 ? ShadowedLocalRename.plan(file, parsed.program,
				[for (shadow in lint.shadows) {start: shadow.start, name: shadow.name}]) : []
		};
	}

	static function functionsOf(program:AstProgram):Array<AstFunction> {
		var all = program.functions.copy();
		for (declaration in program.classes)
			all = all.concat(declaration.methods);
		for (declaration in program.interfaces)
			all = all.concat(declaration.methods);
		for (declaration in program.abstracts)
			all = all.concat(declaration.methods);
		for (declaration in program.enums)
			if (declaration.methods != null)
				all = all.concat(declaration.methods);
		return all;
	}

	/** The initializers of fields, where a lambda may declare locals. */
	static function initializersOf(program:AstProgram):Array<AstExpression> {
		var all:Array<AstExpression> = [];
		function add(fields:Null<Array<compiler.syntax.Ast.AstField>>)
			if (fields != null)
				for (field in fields)
					if (field.initializer != null)
						all.push(field.initializer);
		add(program.fields);
		for (declaration in program.classes)
			add(declaration.fields);
		for (declaration in program.abstracts)
			add(declaration.fields);
		for (declaration in program.enums)
			add(declaration.fields);
		return all;
	}

	/** Walks one declaration's code from an empty scope. */
	function walkDeclaration(walk:() -> Void):Void {
		var scope = enterScope();
		walk();
		leaveScope(scope);
	}

	function finals():Array<FinalCandidate> {
		var found:Array<FinalCandidate> = [];
		for (keyword in keywordOrder) {
			var locals = statementsAt.get(keyword), names:Array<String> = [], qualifies = true;
			if (locals == null)
				continue;
			for (local in locals) {
				if (!local.initialized || writes.exists(local.declaration)
					|| mentionedInactive(local.name)) {
					qualifies = false;
					break;
				}
				if (names.indexOf(local.name) < 0)
					names.push(local.name);
			}
			if (qualifies)
				found.push({start: keyword, names: names});
		}
		return found;
	}

	/** Whether code `#if` leaves out writes `name` as a word: it may assign the local under another configuration. */
	function mentionedInactive(name:String):Bool {
		var index = 0;
		while (index < inactive.length) {
			if (LocalBindingChecker.wordAt(source.bytes, name, inactive[index], inactive[index + 1]) >= 0)
				return true;
			index += 2;
		}
		return false;
	}

	/** Records a `var` statement's local under its keyword, when the source writes `var` there (not a generated one). */
	function recordVariable(statementStart:Int, declaration:Int, name:String, initialized:Bool):Void {
		if (!isVarKeyword(statementStart))
			return;
		var locals = statementsAt.get(statementStart);
		if (locals == null) {
			statementsAt.set(statementStart, locals = []);
			keywordOrder.push(statementStart);
		}
		for (local in locals)
			if (local.declaration == declaration)
				return;
		locals.push({declaration: declaration, name: name, initialized: initialized});
	}

	function isVarKeyword(at:Int):Bool {
		var bytes = source.bytes;
		return at >= 0 && at + 3 < bytes.length && bytes.get(at) == "v".code && bytes.get(at + 1) == "a".code
			&& bytes.get(at + 2) == "r".code && !LocalBindingChecker.isIdentifierPart(bytes.get(at + 3));
	}

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		switch body.stmtKindAt(id) {
			case SVarDeclaration:
				var arg2 = body.stmtArg2At(id),
					nameSpan = arg2 >= 0 ? body.extraSpanAt(arg2) : body.extraSpanAt(body.poolAt(~arg2 + 1));
				recordVariable(body.stmtSpanAt(id).start, nameSpan.start, body.strings[body.stmtArg0At(id)], true);
			case SUninitializedDeclaration:
				recordVariable(body.stmtSpanAt(id).start, body.extraSpanAt(body.stmtArg2At(id)).start,
					body.strings[body.stmtArg0At(id)], false);
			default:
		}
		super.columnarStatement(body, id);
	}

	override function statement(value:AstStatement):Void {
		switch value {
			case VarDeclaration(name, _, _, span, nameSpan):
				recordVariable(span.start, nameSpan.start, name, true);
			case UninitializedDeclaration(name, _, span, nameSpan):
				recordVariable(span.start, nameSpan.start, name, false);
			default:
		}
		super.statement(value);
	}

	override function written(name:String, declaration:Int, span:SourceSpan):Void {
		// A write to a field or element of a local does not rebind it.
		if (declaration != BindingWalker.NONE && !name.contains("."))
			writes.set(declaration, true);
	}

	override function bindCasePatterns(patterns:Array<AstExpression>, span:SourceSpan):Void {
		var outer = patternFloor;
		patternFloor = bindingNames.length;
		super.bindCasePatterns(patterns, span);
		patternFloor = outer;
	}

	override function bindColumnarCasePatterns(body:AstBody, start:Int, count:Int, span:SourceSpan):Void {
		var outer = patternFloor;
		patternFloor = bindingNames.length;
		super.bindColumnarCasePatterns(body, start, count, span);
		patternFloor = outer;
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		kinds.set(declaration, kind);
		// The parser's own names, an inline function's parameters declared again at a call, and `_` are not the author's.
		if (nameSpan == null || name.isEmpty() || StringTools.startsWith(name, "_") || reported.exists(declaration)
			|| (inlining != null && inlining.expanding.length > 0))
			return;
		// The binding just declared is the last; the alternatives of a case pattern bind one name, so start below them.
		var index = bindingNames.length - 1;
		if (kind == Pattern && patternFloor >= 0 && patternFloor < index)
			index = patternFloor;
		while (index > 0) {
			index--;
			var outer = bindingDeclarations[index];
			if (bindingNames[index] != name || outer == declaration)
				continue;
			// A declaration the parser generated (a temporary's is negative) hides nothing the author wrote.
			if (outer < 0)
				return;
			reported.set(declaration, true);
			shadows.push({
				start: nameSpan.start,
				name: name,
				what: describe(kind),
				outerWhat: describe(kinds.get(outer) ?? Local),
				outerStart: outer
			});
			return;
		}
	}

	static function describe(kind:BindingKind):String
		return switch kind {
			case Parameter: "parameter";
			case Local: "local";
			case Loop: "loop variable";
			case Catch: "catch variable";
			case Pattern: "pattern variable";
			case Comprehension: "comprehension variable";
		};
}
