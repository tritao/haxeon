package compiler.syntax;

import std.Int64;
import std.text.StringBuilder;
import compiler.core.QualifiedName;
import compiler.core.DiagnosticCode;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstBodyArgument;
import compiler.syntax.AstBody.AstBodyCatch;
import compiler.syntax.AstBody.AstBodySwitchCase;
import compiler.syntax.AstBody.AstBodySwitchExprCase;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.syntax.Ast.AstVisibility;
import compiler.core.Diagnostic;
import compiler.core.HxonEmbed;
import compiler.core.InternalError;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstReference;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstUnit;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstImport;
import compiler.syntax.Ast.AstUsing;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.NativeLayoutQueryKind;
import compiler.core.Source.SourceSpan;
import compiler.core.Source.SourceFile;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable.TokenId;
import compiler.core.Diagnostic.CompileError;
import compiler.core.StdlibNames;
import runtime.NumberText;
import std.text.Format;

typedef RecoveredParse = {
	final program:AstProgram;
	final diagnostics:Array<compiler.core.Diagnostic>;
}

private typedef FieldProperty = {
	final read:AstFieldAccess;
	final write:AstFieldAccess;
}

/** Unqualified script variables can become fields or locals once the entry point is known. */
private class ScriptVariables {
	public final fieldIndexes:Map<Int, Bool> = [];
	public final names:Map<String, Int> = [];
	public var fieldError:Null<Diagnostic>;
	public var localError:Null<Diagnostic>;

	public function new() {}
}

/** The lambda numbering of a declaration, restored when the parser leaves it. */
private typedef LambdaNumbering = {
	final member:String;
	final counts:Array<Map<String, Int>>;
	final path:LambdaPath;
	final paths:Array<LambdaPath>;
}

/**
 * Where the cursor is in the body it is in (`Parser.openLambda`): its steps, outermost first. A call argument's step is kept
 * as its callee and position and spelled, `name(index)`, only when a lambda is named at it, which few arguments are.
 */
private class LambdaPath {
	final steps:Array<String>;

	/** Per step, the argument position it stands for, or -1 for a step kept as it is written. */
	final arguments:Array<Int>;

	public function new(?steps:Array<String>, ?arguments:Array<Int>) {
		this.steps = steps ?? [];
		this.arguments = arguments ?? [];
	}

	public var length(get, never):Int;

	inline function get_length():Int
		return steps.length;

	public function push(step:String):Void {
		steps.push(step);
		arguments.push(-1);
	}

	/** The step of argument `index` of a call of `callee`. */
	public function pushArgument(callee:String, index:Int):Void {
		steps.push(callee);
		arguments.push(index);
	}

	public function pop():Void {
		steps.pop();
		arguments.pop();
	}

	/** Drops the steps past the first `length`. */
	public function truncate(length:Int):Void {
		steps.truncate(length);
		arguments.truncate(length);
	}

	public function copy():LambdaPath
		return new LambdaPath(steps.copy(), arguments.copy());

	public function step(index:Int):String {
		var position = arguments[index], text = steps[index];
		return position < 0 ? text : QualifiedName.last(text) + "(" + position + ")";
	}

	/** The steps joined by `/`. */
	public function join():String {
		if (steps.length == 0)
			return "";
		var out = new StringBuilder();
		for (index in 0...steps.length) {
			if (index > 0)
				out.append("/");
			out.append(step(index));
		}
		return out.toString();
	}
}

/**
 * Where to resume lambda numbering after a parse is thrown away. The stacks are pushed and popped in turn, so the entries a
 * mark saw are still there when it is rewound to: it keeps each stack with its length and cuts it back, and the count maps'
 * contents come back by undoing the journal. A parse that threw may have left other stacks current, so the mark's come back.
 */
private typedef LambdaMark = {
	final counts:Array<Map<String, Int>>;
	final countsLength:Int;
	final undo:Int;
	final path:LambdaPath;
	final pathLength:Int;
	final paths:Array<LambdaPath>;
	final pathsLength:Int;
}

/** Every lambda count `openLambda` changed, with the value it had (-1: none), so a rewind can undo back to a mark. */
private class LambdaUndo {
	final maps:Array<Map<String, Int>> = [];
	final anchors:Array<String> = [];
	final previous:Array<Int> = [];

	public function new() {}

	public var length(get, never):Int;

	function get_length():Int
		return maps.length;

	public function record(map:Map<String, Int>, anchor:String, before:Int):Void {
		maps.push(map);
		anchors.push(anchor);
		previous.push(before);
	}

	public function undoTo(length:Int):Void {
		var index = maps.length;
		while (index > length) {
			index--;
			var before = previous[index];
			if (before < 0)
				maps[index].remove(anchors[index]);
			else
				maps[index].set(anchors[index], before);
		}
		maps.truncate(length);
		anchors.truncate(length);
		previous.truncate(length);
	}
}

/** What a parser reads: a token table, or the tokens a caller already has. */
abstract ParserTokens(TokenTable) to TokenTable {
	inline function new(table:TokenTable)
		this = table;

	@:from static inline function ofTable(table:TokenTable):ParserTokens
		return new ParserTokens(table);

	@:from static function ofTokens(tokens:Array<Token>):ParserTokens
		return new ParserTokens(TokenTable.ofTokens(tokens));
}

/** Scratch columns for successive, non-overlapping parses. A finished body owns its columns and source locations. */
@:allow(compiler.syntax.Parser)
class ParserScratch {
	// Each made when first asked for: the parser of an interpolated expression writes in the builder of the body around it.
	var madeBodies:Null<AstBodyBuilder> = null;
	var madeStandalone:Null<AstBodyBuilder> = null;

	public function new() {}

	function bodies():AstBodyBuilder {
		var made = madeBodies;
		if (made == null)
			made = madeBodies = new AstBodyBuilder();
		return made;
	}

	function standalone():AstBodyBuilder {
		var made = madeStandalone;
		if (made == null)
			made = madeStandalone = new AstBodyBuilder();
		return made;
	}

	function reset():Void {
		if (madeBodies != null)
			madeBodies.reset();
		if (madeStandalone != null)
			madeStandalone.reset();
	}

	public function release():Void {
		if (madeBodies != null) {
			madeBodies.release();
			madeBodies = null;
		}
		if (madeStandalone != null) {
			madeStandalone.release();
			madeStandalone = null;
		}
	}
}

/** Recursive-descent parser for the supported Haxe-compatible source subset. */
class Parser {
	static inline final MAX_RECOVERY_DIAGNOSTICS = 20;

	// The empty lists of declarations that have none of something, most of them: a list in a declaration is never added to.
	@:processWide("an empty list, only ever read")
	static final NO_METADATA:Array<compiler.syntax.Ast.AstMetadata> = [];

	@:processWide("an empty list, only ever read")
	static final NO_NAMES:Array<String> = [];

	@:processWide("an empty list, only ever read")
	static final NO_CONSTRAINTS:Array<AstTypeConstraint> = [];

	@:processWide("an empty list, only ever read")
	static final NO_TYPES:Array<AstType> = [];

	@:processWide("an empty list, only ever read")
	static final NO_ARGUMENTS:Array<AstArgument> = [];

	final tokens:TokenTable;

	/** The thread's names, for the dotted paths read here (`NameTable.member`). */
	final names:NameTable = Lexer.threadNames();

	final embedded:Null<compiler.core.EmbeddedText>;
	final builders:ParserScratch;
	var bodyBuilder(get, never):AstBodyBuilder;
	var standaloneBuilder(get, never):AstBodyBuilder;
	var activeBuilder:AstBodyBuilder;
	final stmtStack:Array<AstStmtId> = [];
	final exprStack:Array<AstExprId> = [];
	var lastSliceStart:Int = 0;

	/** The byte ranges `#if` left out of the source (`ConditionalSource.inactive`), where a local may be read elsewhere. */
	final inactive:Array<Int>;

	/** The source's tokens; ids from it on name `inserted` tokens. */
	final tokenCount:Int;

	/** Tokens recovery inserted, which the source lacks; the table is never changed. */
	final inserted:Array<Token> = [];
	final finalLocals:Map<Int, Bool> = [];

	/** The unused-local warnings of the bodies parsed (`LocalBindingChecker`): none for the standard library or a recovering parse. */
	public final warnings:Array<Diagnostic> = [];
	var position:Int = 0;

	/** Braceless `try` bodies being parsed: their last statement may omit the semicolon before `catch`. */
	var tryBodyDepth:Int = 0;

	/** Token positions of open ternary `?` operators whose `then` branch is currently being parsed. */
	final ternaryWhenTrueStarts:Array<Int> = [];

	/** Token index of an `if` that opens an expression `tryParseExpression` is trying (see `parseIfValueBranch`), or -1. */
	var statementIfStart:Int = -1;

	var recovering:Bool = false;

	/**
	 * Skip braced `{ ... }` function and property-accessor bodies by balanced-brace scanning instead of allocating
	 * statement/expression `AstBody` trees. Unless `skipAllBodies` is also true, bodies that typing a caller may
	 * inspect (constructors, `main`, `inline`, generic functions or members of generic/struct/abstract types,
	 * interface default methods, `@:noGc`/`@:hlNative`, and functions with inferred parameter or return types) are
	 * parsed normally so semantic analysis of callers matches a full parse.
	 */
	public var skipBodies:Bool = false;

	/** With `skipBodies`: skip every braced function/accessor body (for pure declaration extraction). */
	public var skipAllBodies:Bool = false;

	/** Whether this parse skipped at least one function or property-accessor body (`skipBodies`). */
	public var skippedAnyBody(default, null):Bool = false;

	/** Whether the enclosing type declaration requires method bodies to be parsed under semantic `skipBodies`. */
	var enclosingTypeRequiresBodies:Bool = false;

	/**
	 * Whether the module's package lets function-typed parameters escape unless it says otherwise (`CompileOptions.escapingClosures`,
	 * ADR 0015): its arguments and function types are read as if each were marked `@:escaping` (`AstArgument.escapesByDefault`).
	 * The module analyzer sets it before the parse; an interpolation's parser takes it from the one around it.
	 */
	public var escapingByDefault:Bool = false;

	/** Case patterns being parsed: inside one, `name = pattern` is a capture rather than an assignment. */
	var patternDepth:Int = 0;

	/**
	 * Whether a `{ field = value }` initializer block may follow a type name without `new` (`LayoutStyle { width = 10 }`).
	 * Disabled while parsing the subject of `switch` so `switch Target { ... }` never parses `Target {` as an initializer.
	 */
	var allowBraceInit:Bool = true;

	/** The declaration whose lambdas are being numbered (see `LambdaName`). */
	var lambdaMember:String = "";

	/**
	 * Lambdas seen so far in each body open at the cursor, by anchor (see `openLambda`), outermost first: the declaration, then
	 * each enclosing lambda.
	 */
	var lambdaCounts:Array<Map<String, Int>> = [[]];

	/** Numbers the file's temporaries; shared with the parsers of interpolated expressions. */
	var temporaries = new compiler.syntax.Ast.TemporaryNumbers(compiler.syntax.Ast.TemporaryNumbers.SYNTAX);

	/** Undoes lambda counts on a rewind; shared with the parsers of interpolated expressions, which share the counts. */
	var lambdaUndo = new LambdaUndo();

	/** Where the cursor is in the body it is in: the declarations, assignments and call arguments around it, outermost first. */
	var lambdaPath = new LambdaPath();

	/** `lambdaPath` of each body that encloses the lambda being parsed. */
	var lambdaPaths:Array<LambdaPath> = [];

	var recoveryDiagnostics:Array<compiler.core.Diagnostic> = [];

	inline function get_bodyBuilder():AstBodyBuilder
		return builders.bodies();

	inline function get_standaloneBuilder():AstBodyBuilder
		return builders.standalone();

	public function new(tokens:ParserTokens, ?embedded:compiler.core.EmbeddedText, ?inactive:Array<Int>,
			?scratch:ParserScratch, ?activeBuilder:AstBodyBuilder) {
		var buffers = scratch ?? new ParserScratch();
		if (scratch != null)
			buffers.reset();
		builders = buffers;
		this.tokens = tokens;
		this.embedded = embedded;
		this.inactive = inactive ?? [];
		this.activeBuilder = activeBuilder ?? buffers.standalone();
		tokenCount = this.tokens.length;
	}

	/** Checks a parsed body's locals: rejects writes to finals and adds the body's unused locals to `warnings`. */
	function checkLocals(arguments:Array<AstArgument>, statements:Array<AstStatement>):Void {
		var file = tokens.length == 0 ? null : tokens.file;
		if (file == null || recovering || file.isStandardLibrarySource)
			compiler.types.analysis.LocalBindingChecker.check(arguments, statements, finalLocals, file);
		else
			compiler.types.analysis.LocalBindingChecker.check(arguments, statements, finalLocals, file,
				{ranges: inactive, end: spanOf(previous()).end}, warnings);
	}

	function checkLocalsBody(arguments:Array<AstArgument>, body:AstBody):Void {
		var file = tokens.length == 0 ? null : tokens.file;
		if (file == null || recovering || file.isStandardLibrarySource)
			compiler.types.analysis.LocalBindingChecker.checkBody(arguments, body, finalLocals, file);
		else
			compiler.types.analysis.LocalBindingChecker.checkBody(arguments, body, finalLocals, file,
				{ranges: inactive, end: spanOf(previous()).end}, warnings);
	}

	static function explicitMain(functions:Array<AstFunction>, classes:Array<AstClass>):Null<AstFunction> {
		for (fn in functions)
			if (fn.name == "main")
				return fn;
		for (declaration in classes)
			for (method in declaration.methods)
				if (method.isStatic && method.name == "main")
					return method;
		return null;
	}

	public function parseProgram():AstProgram
		return parseModule(false);

	/** Parses declaration headers only, skipping all braced function and property-accessor bodies. */
	public function parseDeclarationsOnly():AstProgram {
		skipBodies = true;
		skipAllBodies = true;
		return parseProgram();
	}

	/** Parses a script: top-level statements become `main` unless it declares one. */
	public function parseScriptProgram():AstProgram
		return parseModule(true);

	function parseModule(script:Bool):AstProgram {
		var packageName:Null<String> = null,
			imports:Array<AstImport> = [],
			importNames:Map<String, Bool> = [],
			usings:Array<AstUsing> = [];
		if (match(TokenKind.Package)) {
			packageName = parseQualifiedName();
			consume(TokenKind.Semicolon);
		}
		while (check(TokenKind.Import) || isUsingKeyword()) {
			// `using pack.Tools;` imports what `import pack.Tools;` does and makes the static functions of its classes extensions.
			if (isUsingKeyword()) {
				var start = spanOf(advance()), pathStart = current(), path = parseImportPath();
				if (path.endsWith(".*"))
					fail(previous(), "A using names a module or type, not a package");
				var pathSpan = spanBetween(pathStart, previous());
				usings.push({path: path, span: new SourceSpan(start.file, start.start, endOf(previous()))});
				imports.push({path: path, alias: null, span: pathSpan});
				consume(TokenKind.Semicolon);
				continue;
			}
			advance();
			var pathStart = current(), path = parseImportPath(), pathSpan = spanBetween(pathStart, previous());
			var alias:Null<String> = null;
			if (check(TokenKind.Identifier) && textOf(current()) == "as") {
				advance();
				alias = textOf(consume(TokenKind.Identifier));
				if (importNames.exists(alias))
					fail(previous(), 'Duplicate import alias "$alias"');
				importNames.set(alias, true);
			}
			imports.push({path: path, alias: alias, span: pathSpan});
			consume(TokenKind.Semicolon);
		}
		var functions = [],
			fields:Array<AstField> = [],
			aliases:Array<AstTypeAlias> = [],
			enums:Array<AstEnum> = [],
			abstracts:Array<AstAbstract> = [],
			dimensions:Array<compiler.syntax.Ast.AstDimension> = [],
			interfaces:Array<AstInterface> = [],
			classes = [],
			statements:Array<AstStatement> = [];
		var variables = script ? new ScriptVariables() : null;
		var hasOtherStatements = false;
		// Keep statement lambdas distinct from initializers of a script variable named main.
		var outer = script ? enterLambdaMember("main()") : null;
		while (!check(TokenKind.Eof)) {
			var declarationStart = position;
			try {
				var metadata = parseMetadata();
				if (isMacroModifier()) {
					skipMacroFunction();
					continue;
				}
				var isInternal = isInternalModifier();
				if (isInternal)
					advance();
				var privateSetSpan:Null<SourceSpan> = null;
				if (isPrivateSetModifier())
					privateSetSpan = parsePrivateSetModifier();
				var visibility = !isPrivateSetModifier() && match(TokenKind.Private) ? previous()
					: match(TokenKind.Public) ? previous() : null;
				if (privateSetSpan == null && isPrivateSetModifier())
					privateSetSpan = parsePrivateSetModifier();
				if (isInternal && visibility != null)
					fail(visibility, "internal cannot be combined with public or private");
				var declared = isInternal ? AstVisibility.Internal : visibility == null ? AstVisibility.Unwritten
					: kindOf(visibility) == TokenKind.Private ? AstVisibility.Private : AstVisibility.Public;
				// `final` may come before `extern` or after it, as in Haxe.
				var finalToken = current(), isFinalClass = isFinalClassModifier();
				if (isFinalClass)
					advance();
				var externDeclaration = check(TokenKind.Identifier) && textOf(current()) == "extern";
				if (externDeclaration)
					advance();
				if (!isFinalClass && isFinalClassModifier()) {
					finalToken = advance();
					isFinalClass = true;
				}
				if (privateSetSpan != null && !check(TokenKind.Var) && !check(TokenKind.Final)
					&& !(check(TokenKind.Inline) && (peekKind(1) == TokenKind.Var || peekKind(1) == TokenKind.Final)))
					failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
				if (match(TokenKind.Typedef))
					aliases.push(parseTypeAlias(visibility == null ? spanOf(previous()) : spanOf(visibility),
						declared, metadata));
				else if (match(TokenKind.Enum)) {
					var start = spanOf(previous());
					if (check(TokenKind.Identifier) && textOf(current()) == "abstract") {
						advance();
						abstracts.push(parseAbstract(start, false, metadata, true, declared));
					} else if (check(TokenKind.Identifier) && peekKind(1) == TokenKind.Colon)
						abstracts.push(parseAbstract(start, false, metadata, true, declared, true));
					else
						enums.push(parseEnum(start, metadata, declared));
				} else if (check(TokenKind.Interface))
					interfaces.push(parseInterface(metadata, declared));
				else if (check(TokenKind.Identifier) && textOf(current()) == "abstract"
					&& peekKind(1) == TokenKind.Class) {
					if (externDeclaration)
						fail(current(), "An abstract class cannot be declared extern");
					if (isFinalClass)
						fail(finalToken, "An abstract class cannot be final: it is there to be extended");
					advance();
					classes.push(parseClass(declared, metadata, false, false, true));
				} else if (check(TokenKind.Class) || check(TokenKind.Struct)) {
					var isStruct = check(TokenKind.Struct);
					if (isStruct && externDeclaration)
						fail(current(), "A struct cannot be declared extern");
					if (isStruct && isFinalClass)
						fail(finalToken, "A struct is not declared final: no struct can be extended");
					classes.push(parseClass(declared, metadata, externDeclaration, isStruct, false, isFinalClass));
				} else if (variables != null && visibility == null && privateSetSpan == null && !externDeclaration
					&& !isInternal && (check(TokenKind.Var) || check(TokenKind.Final))) {
					parseScriptVariables(metadata, variables, fields, statements);
				} else if (check(TokenKind.Var) || check(TokenKind.Final)
					|| (check(TokenKind.Inline) && (peekKind(1) == TokenKind.Var || peekKind(1) == TokenKind.Final))) {
					// A module-level variable: public unless `private`, as module-level declarations are (a class's field is private).
					if (externDeclaration)
						fail(current(), "A module-level variable cannot be declared extern");
					var start = visibility != null ? spanOf(visibility) : privateSetSpan != null
						? privateSetSpan : spanOf(current()),
						isInline = match(TokenKind.Inline),
						isFinal = match(TokenKind.Final);
					fields.push(parseField(metadata,
						declared == AstVisibility.Unwritten ? AstVisibility.Public : declared, true,
						isInline, isFinal, start, null, functions, privateSetSpan));
				} else if (check(TokenKind.Identifier) && textOf(current()) == "dimension"
					&& peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Semicolon) {
					if (externDeclaration)
						fail(current(), "A dimension cannot be declared extern");
					if (isFinalClass)
						fail(finalToken, "A dimension cannot be declared final");
					var start = visibility != null ? spanOf(visibility) : spanOf(current());
					dimensions.push(parseDimension(start, declared, metadata));
				} else if (visibility != null)
					fail(current(), "Top-level visibility modifier is not supported for this declaration");
				else if (check(TokenKind.Identifier) && textOf(current()) == "abstract") {
					var start = spanOf(advance());
					abstracts.push(parseAbstract(start, externDeclaration, metadata, false, declared));
				} else if (script && !externDeclaration && !isInternal && !check(TokenKind.Function)
					&& !isTopLevelFunctionStart()) {
					hasOtherStatements = true;
					var first = statements.length;
					parseStatementsToArray(statements);
					applyStatementMetadataTree(statements, first, metadata);
				} else {
					var inlineFunction = false, asyncFunction = false, unsafeFunction = false;
					while (true) {
						if (!inlineFunction && match(TokenKind.Inline)) {
							inlineFunction = true;
						} else if (!asyncFunction && check(TokenKind.Identifier) && textOf(current()) == "async"
							&& peekKind(1) != TokenKind.LeftParen && peekKind(1) != TokenKind.Colon
							&& peekKind(1) != TokenKind.Assign) {
							asyncFunction = true;
							advance();
						} else if (!unsafeFunction && check(TokenKind.Identifier) && textOf(current()) == "unsafe"
							&& peekKind(1) != TokenKind.LeftParen && peekKind(1) != TokenKind.Colon
							&& peekKind(1) != TokenKind.Assign && peekKind(1) != TokenKind.LeftBrace) {
							unsafeFunction = true;
							advance();
						} else {
							break;
						}
					}
					functions.push(parseFunction(false, externDeclaration, metadata, inlineFunction, declared,
						asyncFunction, unsafeFunction));
				}
			} catch (error:CompileError) {
				if (!recovering)
					throw error;
				recordRecoveryDiagnostic(error.diagnostic);
				synchronizeTopLevel(declarationStart);
			}
		}
		if (outer != null)
			leaveLambdaMember(outer);
		var main = script ? explicitMain(functions, classes) : null;
		if (main != null && hasOtherStatements)
			throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
				"A script cannot declare main and also contain top-level statements", main.span));
		if (variables != null) {
			var error = main == null ? variables.localError : variables.fieldError;
			if (error != null)
				throw new CompileError(error);
		}
		if (main == null && statements.length > 0) {
			if (variables != null)
				fields = [for (index in 0...fields.length) if (!variables.fieldIndexes.exists(index)) fields[index]];
			checkLocals([], statements);
			functions.push({
				name: "main",
				nameSpan: null,
				visibility: AstVisibility.Unwritten,
				isStatic: false,
				arguments: [],
				result: InferredType,
				body: AstBody.encode(statements, bodyBuilder),
				span: statementSpan(statements[0]).merge(statementEnd(statements))
			});
		}
		return {
			packageName: packageName,
			imports: imports,
			aliases: aliases,
			enums: enums,
			abstracts: abstracts,
			dimensions: dimensions,
			interfaces: interfaces,
			classes: classes,
			functions: functions,
			fields: fields,
			usings: usings
		};
	}

	/** `using` before a dotted path: Haxe's keyword, an identifier to this lexer, so a variable may still be named `using`. */
	function isUsingKeyword():Bool
		return check(TokenKind.Identifier) && textOf(current()) == "using" && isNameToken(peekKind(1));

	/** Parse a module or package import, including Haxe's trailing `.*`. */
	function parseImportPath():String {
		var path = textOf(consumeName());
		while (match(TokenKind.Dot)) {
			if (match(TokenKind.Star)) {
				path += ".*";
				break;
			}
			path = names.member(path, textOf(consumeName()));
		}
		return path;
	}

	/** Parse as much current source as possible for editor features. */
	public function parseProgramRecovering():RecoveredParse {
		recovering = true;
		recoveryDiagnostics = [];
		var program = parseProgram();
		return {program: program, diagnostics: recoveryDiagnostics.copy()};
	}

	function synchronizeTopLevel(declarationStart:Int):Void {
		var braceDepth = 0;
		for (index in 0...position)
			switch kindAt(index) {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				default:
			}
		if (position <= declarationStart && !check(TokenKind.Eof))
			advance();
		while (!check(TokenKind.Eof)) {
			if (braceDepth == 0 && isTopLevelStart(current()))
				return;
			switch kindOf(advance()) {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				default:
			}
		}
	}

	function isTopLevelStart(token:TokenId):Bool
		return switch kindOf(token) {
			case TokenKind.Function, TokenKind.Class, TokenKind.Interface, TokenKind.Enum, TokenKind.Typedef,
				TokenKind.Public, TokenKind.Private, TokenKind.Var, TokenKind.Final,
				TokenKind.At: true;
			case TokenKind.Identifier: textOf(token) == "abstract" || textOf(token) == "extern"
				|| textOf(token) == "dimension";
			default: false;
		};

	function isEscapingParameterModifier():Bool {
		if (kindOf(current()) != TokenKind.Identifier || textOf(current()) != "escaping")
			return false;
		return switch peekKind(1) {
			case TokenKind.Question, TokenKind.LeftParen:
				true;
			case TokenKind.Dot:
				peekKind(2) == TokenKind.Dot && peekKind(3) == TokenKind.Dot;
			case TokenKind.Identifier:
				switch peekKind(2) {
					case TokenKind.Colon, TokenKind.Assign, TokenKind.Comma, TokenKind.RightParen: true;
					default: false;
				}
			default:
				false;
		};
	}

	/** Metadata written before an argument's name, as `@:escaping` or contextual `escaping`, or null when there is none. */
	function parseArgumentMetadata():Null<Array<compiler.syntax.Ast.AstMetadata>> {
		var metadata:Null<Array<compiler.syntax.Ast.AstMetadata>> = null;
		while (true) {
			if (check(TokenKind.At)) {
				var parsed = parseMetadata();
				if (metadata == null)
					metadata = parsed;
				else
					for (entry in parsed)
						metadata.push(entry);
				continue;
			}
			if (isEscapingParameterModifier()) {
				var span = spanOf(advance());
				if (metadata == null)
					metadata = [];
				metadata.push({name: AstPredicates.ESCAPING_METADATA, arguments: [], span: span});
				continue;
			}
			break;
		}
		return metadata;
	}

	function parseMetadata():Array<compiler.syntax.Ast.AstMetadata> {
		if (!check(TokenKind.At))
			return NO_METADATA;
		var result = [];
		while (match(TokenKind.At)) {
			var start = spanOf(previous());
			consume(TokenKind.Colon);
			var name = parseQualifiedName(), arguments = [];
			// Arguments follow the name directly, as in Haxe: with a space, `@:privateAccess (a + b)` is metadata on a parenthesized
			// expression, not metadata with an argument.
			if (check(TokenKind.LeftParen) && startOf(current()) == endOf(previous())) {
				advance();
				if (!check(TokenKind.RightParen))
					do {
						if (check(TokenKind.Identifier) && peekKind(1) == TokenKind.Colon) {
							var nameToken = current(), argumentName = textOf(nameToken);
							advance();
							advance();
							var value = parseExpression();
							arguments.push(AstExpression.NamedArgument(argumentName, value,
								spanFrom(nameToken, expressionSpan(value))));
						} else
							arguments.push(parseExpression());
					} while (match(TokenKind.Comma));
				var span = start.merge(spanOf(consume(TokenKind.RightParen)));
				if (name == AstPredicates.BORROWED_METADATA && arguments.length != 0)
					throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"@:borrowed does not accept arguments", span));
				result.push({name: name, arguments: arguments, span: span});
			} else
				result.push({name: name, arguments: arguments, span: spanTo(start, previous())});
		}
		return result;
	}

	/** An abstract, or with `isEnum` an enum abstract: the same members, plus its values and `implements`. */
	function parseAbstract(start:SourceSpan, isExtern:Bool = false, ?metadata:Array<compiler.syntax.Ast.AstMetadata>,
			isEnum:Bool = false, visibility:AstVisibility = AstVisibility.Unwritten, rawEnum:Bool = false):AstAbstract {
		var name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = rawEnum ? [] : parseTypeParameters(typeConstraints);
		// A raw-value enum, `enum Name:Int { Case = 1; }`, is an enum abstract whose values are written as cases.
		var underlying = if (rawEnum) {
			var colon = consume(TokenKind.Colon);
			var written = parseType();
			// A raw type is Int or String; a name there is a conformance written the Haxe way.
			switch written {
				case NamedType(_),
					AppliedType(_, _): fail(colon, 'Enum "$name": use "implements" to declare conformance');
				default:
			}
			written;
		} else {
			consume(TokenKind.LeftParen);
			var written = parseType();
			consume(TokenKind.RightParen);
			written;
		};
		var fromTypes = [],
			toTypes = [],
			conformances:Array<AstType> = [],
			dimension:Null<compiler.syntax.Ast.AstDimensionExpr> = null;
		while (!check(TokenKind.LeftBrace)) {
			if (check(TokenKind.Identifier) && textOf(current()) == "dimension") {
				if (rawEnum || isEnum)
					fail(current(), 'Dimension clauses are only allowed on plain abstract(Float) declarations');
				if (dimension != null)
					fail(current(), 'Abstract "$name": duplicate dimension clause');
				advance();
				dimension = parseDimensionExpr();
				continue;
			}
			if (rawEnum && !check(TokenKind.Implements))
				fail(current(), 'Enum "$name": expected "implements" or "{"');
			if (isEnum && match(TokenKind.Implements)) {
				conformances.push(parseType());
				if (match(TokenKind.Comma)) fail(previous(),
					'Enum abstract "$name": repeat "implements" for each interface');
				continue;
			}
			if (isEnum && match(TokenKind.Colon)) fail(previous(),
				'Enum abstract "$name": use "implements" to declare conformance');
			var conversion = consume(TokenKind.Identifier);
			if (textOf(conversion) != "from" && textOf(conversion) != "to")
				fail(conversion,
					isEnum ? 'Expected "from", "to" or "implements"' : 'Expected "from", "to" or "dimension"');
			var conversionType = parseType();
			if (textOf(conversion) == "from")
				fromTypes.push(conversionType);
			else
				toTypes.push(conversionType);
		}
		consume(TokenKind.LeftBrace);
		var previousRequiresBodies = enclosingTypeRequiresBodies;
		enclosingTypeRequiresBodies = true;
		defer enclosingTypeRequiresBodies = previousRequiresBodies;
		var methods:Array<AstFunction> = [],
			fields:Array<AstField> = [],
			units:Null<Array<AstUnit>> = null,
			seenUnits:Null<Map<String, Bool>> = null,
			values:Null<Array<compiler.syntax.Ast.AstEnumAbstractValue>> = isEnum ? [] : null;
		// Haxe assigns omitted values: Int counts up from the previous literal (starting at 0); String uses the value's name.
		var nextImplicitInt:Null<Int> = 0;
		while (!check(TokenKind.RightBrace)) {
			var methodMetadata = parseMetadata(),
				memberStart = spanOf(current());
			var isStatic = false,
				isInline = false,
				isFinal = false,
				isPublic:Null<Bool> = null,
				isExternMember = false,
				isDynamic = false,
				isAsync = false,
				isUnsafe = false,
				privateSetSpan:Null<SourceSpan> = null;
			var isInternalMember = false;
			while (check(TokenKind.Public) || check(TokenKind.Private) || check(TokenKind.Inline)
				|| check(TokenKind.Static) || check(TokenKind.Final) || isExternModifier() || isDynamicModifier()
				|| isInternalModifier() || isAsyncModifier() || isUnsafeModifier()) {
				if (isDynamicModifier()) {
					isDynamic = true;
					advance();
				} else if (isAsyncModifier()) {
					isAsync = true;
					advance();
				} else if (isUnsafeModifier()) {
					isUnsafe = true;
					advance();
				} else if (isInternalModifier()) {
					isInternalMember = true;
					advance();
				} else if (match(TokenKind.Static))
					isStatic = true;
				else if (match(TokenKind.Inline))
					isInline = true;
				else if (match(TokenKind.Final))
					isFinal = true;
				else if (isExternModifier()) {
					isExternMember = true;
					advance();
				} else if (isPrivateSetModifier()) {
					if (privateSetSpan != null)
						fail(current(), 'Duplicate "private(set)" modifier');
					privateSetSpan = parsePrivateSetModifier();
				} else
					isPublic = kindOf(advance()) == TokenKind.Public;
			}
			var memberVisibility = writtenVisibility(isInternalMember, isPublic, memberStart);
			if (values != null && rawEnum
				&& isRawEnumCase(memberStart, isStatic || isInline || isFinal || isPublic != null
				|| isInternalMember || isExternMember || isDynamic || isAsync || isUnsafe || privateSetSpan != null)) {
				var value = parseRawEnumCase(underlying, nextImplicitInt, methodMetadata);
				nextImplicitInt = switch value.value {
					case IntegerLiteral(literal, _) | HexBitsLiteral(literal, _): literal + 1;
					default: null;
				};
				values.push(value);
				continue;
			}
			if (values != null && !rawEnum && !isStatic && privateSetSpan == null && isEnumAbstractValue(isFinal)) {
				var value = parseEnumAbstractValue(name, underlying, nextImplicitInt, methodMetadata, memberVisibility);
				nextImplicitInt = switch value.value {
					case IntegerLiteral(literal, _) | HexBitsLiteral(literal, _): literal + 1;
					default: null;
				};
				values.push(value);
				continue;
			}
			if (!rawEnum && check(TokenKind.Identifier) && textOf(current()) == "unit") {
				if (values != null)
					failAt(memberStart, 'Unit declarations are only allowed inside plain abstract(Float) declarations');
				if (isStatic || isInline || isFinal || isExternMember || isDynamic || isAsync || isUnsafe
					|| privateSetSpan != null
					|| isInternalMember || isPublic == false)
					failAt(memberStart, 'Invalid modifier on unit declaration');
				advance();
				var suffixToken = check(TokenKind.In) ? advance() : consume(TokenKind.Identifier),
					suffixName = textOf(suffixToken),
					suffixSpan = spanOf(suffixToken),
					firstCode = suffixName.utf8Bytes().get(0);
				if (!((firstCode >= "A".code && firstCode <= "Z".code)
					|| (firstCode >= "a".code && firstCode <= "z".code)))
					failAt(suffixSpan, 'Unit suffix "$suffixName" must start with an ASCII letter');
				if (seenUnits == null)
					seenUnits = [];
				if (seenUnits.exists(suffixName))
					failAt(suffixSpan, 'Duplicate unit "$suffixName" on abstract "$name"');
				seenUnits.set(suffixName, true);
				consume(TokenKind.Assign);
				var factor = parseExpression(),
					semi = consume(TokenKind.Semicolon);
				if (units == null)
					units = [];
				units.push({
					name: suffixName,
					nameSpan: suffixSpan,
					metadata: methodMetadata,
					factor: factor,
					span: spanTo(memberStart, semi)
				});
				continue;
			}
			if (!check(TokenKind.Function)) {
				// A property: what it may be is checked with its type (`AbstractProperties`), as Haxe does.
				var field = parseField(methodMetadata, memberVisibility, isStatic, isInline, isFinal, memberStart, null,
					methods, privateSetSpan);
				rejectDynamicVariable(isDynamic, field.name, memberStart);
				rejectAsyncVariable(isAsync, field.name, memberStart);
				rejectUnsafeVariable(isUnsafe, field.name, memberStart);
				fields.push(field);
				continue;
			}
			if (privateSetSpan != null)
				failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
			var functionStart = spanOf(consume(TokenKind.Function)),
				methodName = check(TokenKind.New) ? textOf(advance()) : textOf(consume(TokenKind.Identifier));
			if (isAsync && methodName == "new")
				fail(previous(), "A constructor cannot be async");
			var method = parseFunctionBody(functionStart, methodName, true, isStatic,
				externBody(isExtern, isExternMember, isInline), methodMetadata, isInline, memberVisibility, false,
				isDynamic, false, isAsync, null, false, isUnsafe);
			if (isDynamic && !isStatic)
				throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
					"Invalid modifier: dynamic on method of abstract",
					memberStart.merge(method.span)));
			if (isDynamic && isInline)
				throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
					"Invalid modifier combination: dynamic + inline",
					memberStart.merge(method.span)));
			methods.push(method);
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		return {
			name: name,
			nameSpan: nameSpan,
			visibility: visibility,
			isExtern: isExtern,
			metadata: metadata == null ? NO_METADATA : metadata,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			conformances: conformances,
			underlying: underlying,
			fromTypes: fromTypes,
			toTypes: toTypes,
			fields: fields,
			methods: methods,
			values: values,
			isRawEnum: rawEnum ? true : null,
			units: units,
			dimension: dimension,
			span: start.merge(end)
		};
	}

	/** Parse a top-level base dimension declaration: `dimension Length;`. */
	function parseDimension(start:SourceSpan, visibility:AstVisibility,
			metadata:Array<compiler.syntax.Ast.AstMetadata>):compiler.syntax.Ast.AstDimension {
		advance(); // consume 'dimension'
		var nameToken = consume(TokenKind.Identifier),
			name = textOf(nameToken),
			nameSpan = spanOf(nameToken),
			semi = consume(TokenKind.Semicolon);
		return {
			name: name,
			nameSpan: nameSpan,
			visibility: visibility,
			metadata: metadata,
			span: spanTo(start, semi)
		};
	}

	/** Parse a dimension expression: `dim_term ( ("*" | "/") dim_term )*`. */
	function parseDimensionExpr():compiler.syntax.Ast.AstDimensionExpr {
		var left = parseDimensionTerm();
		while (check(TokenKind.Star) || check(TokenKind.Slash)) {
			var isMul = kindOf(advance()) == TokenKind.Star,
				right = parseDimensionTerm(),
				span = dimensionExprSpan(left).merge(dimensionExprSpan(right));
			left = isMul ? DimMul(left, right, span) : DimDiv(left, right, span);
		}
		return left;
	}

	function parseDimensionTerm():compiler.syntax.Ast.AstDimensionExpr {
		var base = parseDimensionAtom();
		if (match(TokenKind.Caret)) {
			var negative = false;
			if (match(TokenKind.Minus))
				negative = true;
			else
				match(TokenKind.Plus);
			var expToken = consume(TokenKind.Integer),
				parsed = NumberText.parseIntPrefix(textOf(expToken));
			if (parsed == null)
				throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
					'Invalid integer exponent "${textOf(expToken)}" in dimension expression', spanOf(expToken)));
			var exp:Int = negative ? -parsed : parsed;
			return DimPow(base, exp, dimensionExprSpan(base).merge(spanOf(expToken)));
		}
		return base;
	}

	function parseDimensionAtom():compiler.syntax.Ast.AstDimensionExpr {
		if (match(TokenKind.LeftParen)) {
			var inner = parseDimensionExpr();
			consume(TokenKind.RightParen);
			return inner;
		}
		if (check(TokenKind.Integer)) {
			var token = advance();
			if (textOf(token) != "1")
				fail(token, 'Expected dimension name, "(", or "1" in dimension expression');
			return DimOne(spanOf(token));
		}
		var start = spanOf(current()),
			name = parseQualifiedName();
		return DimRef(name, spanTo(start, previous()));
	}

	static function dimensionExprSpan(expr:compiler.syntax.Ast.AstDimensionExpr):SourceSpan
		return switch expr {
			case DimOne(span) | DimRef(_, span) | DimMul(_, _, span) | DimDiv(_, _, span) | DimPow(_, _, span): span;
		};

	/** Whether a raw-value enum's member ahead is a case, `Name;` or `Name = value;`, which takes no modifiers. */
	function isRawEnumCase(start:SourceSpan, modified:Bool):Bool {
		// A case may be named as a type is (`Float`), as an enum abstract's value may.
		var named = isNameToken(kindOf(current())) && !check(TokenKind.Function) && !check(TokenKind.Var);
		if (named && peekKind(1) == TokenKind.LeftParen)
			fail(current(), 'Enum case ${textOf(current())} has a raw value, so it takes no payload');
		if (!named || (peekKind(1) != TokenKind.Semicolon && peekKind(1) != TokenKind.Assign))
			return false;
		if (modified)
			fail(current(), 'Enum case ${textOf(current())} takes no modifiers');
		return true;
	}

	/** `Name;` or `Name = value;` in a raw-value enum; an omitted value is numbered or named as in an enum abstract. */
	function parseRawEnumCase(underlying:AstType, nextImplicitInt:Null<Int>,
			metadata:Array<compiler.syntax.Ast.AstMetadata>):compiler.syntax.Ast.AstEnumAbstractValue {
		var valueName = consumeName();
		var value = if (match(TokenKind.Assign)) parseExpression();
		else implicitEnumAbstractValue(underlying, valueName, nextImplicitInt);
		var end = spanOf(consume(TokenKind.Semicolon));
		return {
			name: textOf(valueName),
			visibility: AstVisibility.Unwritten,
			metadata: metadata,
			value: value,
			span: spanOf(valueName).merge(end)
		};
	}

	/**
	 * Whether the enum abstract member ahead, after its modifiers, is a value: a non-static `var` or `final` with no property
	 * accessors (`var name(get, never)` is a property), as Haxe reads it.
	 */
	function isEnumAbstractValue(afterFinal:Bool):Bool {
		if (afterFinal)
			return !check(TokenKind.Function) && peekKind(1) != TokenKind.LeftParen;
		if (!check(TokenKind.Var) || peekKind(2) == TokenKind.LeftParen)
			return false;
		if (peekKind(2) == TokenKind.Colon && peekKind(4) != TokenKind.Semicolon && peekKind(4) != TokenKind.Assign)
			return false;
		return true;
	}

	/** `var Name = expr;` or `var Name;`, whose value Haxe numbers or names (`implicitEnumAbstractValue`). */
	function parseEnumAbstractValue(abstractName:String, underlying:AstType,
			nextImplicitInt:Null<Int>,
			metadata:Array<compiler.syntax.Ast.AstMetadata>,
			visibility:AstVisibility):compiler.syntax.Ast.AstEnumAbstractValue {
		match(TokenKind.Var);
		var valueName = consumeName();
		// A value's type is its abstract, which it may also be written as.
		if (match(TokenKind.Colon)) {
			var written = previous();
			switch parseType() {
				case NamedType(typeName) if (typeName == abstractName):
				default: fail(written, 'Enum abstract value ${textOf(valueName)} has the type $abstractName');
			}
		}
		var value = if (match(TokenKind.Assign)) parseExpression();
		else implicitEnumAbstractValue(underlying, valueName, nextImplicitInt);
		var end = spanOf(consume(TokenKind.Semicolon));
		return {
			name: textOf(valueName),
			visibility: visibility,
			metadata: metadata,
			value: value,
			span: spanOf(valueName).merge(end)
		};
	}

	function implicitEnumAbstractValue(underlying:AstType, name:TokenId, nextInt:Null<Int>):AstExpression {
		return switch underlying {
			case IntType if (nextInt != null): IntegerLiteral(nextInt, spanOf(name));
			case IntType:
				fail(name, 'Enum abstract value ${textOf(name)} needs an explicit value after a non-literal value');
				null;
			case StringType: StringLiteral(textOf(name), spanOf(name));
			default:
				fail(name, 'Enum abstract value ${textOf(name)} needs an explicit value for this underlying type');
				null;
		};
	}

	function parseTypeAlias(start:SourceSpan, visibility:AstVisibility,
			metadata:Array<compiler.syntax.Ast.AstMetadata>):AstTypeAlias {
		var name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = parseTypeParameters(typeConstraints);
		consume(TokenKind.Assign);
		var type = parseType(), end = spanOf(previous());
		switch type {
			case AnonymousType(_):
				if (match(TokenKind.Semicolon))
					end = spanOf(previous());
			default:
				end = spanOf(consume(TokenKind.Semicolon));
		}
		return {
			name: name,
			nameSpan: nameSpan,
			metadata: metadata,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			type: type,
			visibility: visibility,
			span: start.merge(end)
		};
	}

	function parseEnum(start:SourceSpan, metadata:Array<compiler.syntax.Ast.AstMetadata>,
			visibility:AstVisibility = AstVisibility.Unwritten):AstEnum {
		var name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = parseTypeParameters(typeConstraints),
			cases = [],
			conformances = [],
			methods = [],
			fields:Array<compiler.syntax.Ast.AstField> = [],
			constants:Array<compiler.syntax.Ast.AstEnumConstant> = [];
		if (match(TokenKind.Colon))
			fail(previous(), typeParameters.length > 0
				? 'Enum "$name": a raw-value enum takes no type parameters'
				: 'Enum "$name": use "implements" to declare conformance');
		while (match(TokenKind.Implements)) {
			conformances.push(parseType());
			if (match(TokenKind.Comma)) fail(previous(), 'Enum "$name": repeat "implements" for each interface');
		}
		consume(TokenKind.LeftBrace);
		var previousRequiresBodies = enclosingTypeRequiresBodies;
		// An enum method is typed from its body at each call, for the enum instance the call names (`EnumConformanceMethods`).
		enclosingTypeRequiresBodies = true;
		defer enclosingTypeRequiresBodies = previousRequiresBodies;
		while (!check(TokenKind.RightBrace)) {
			var caseMetadata = parseMetadata(),
				memberStart = spanOf(current()),
				isStatic = false,
				isInline = false,
				isFinal = false,
				isAsync = false,
				isUnsafe = false,
				isInternalMember = false,
				isPublic:Null<Bool> = null,
				privateSetSpan:Null<SourceSpan> = null;
			while (true) {
				if (isInternalModifier()) {
					isInternalMember = true;
					advance();
				} else if (isAsyncModifier()) {
					isAsync = true;
					advance();
				} else if (isUnsafeModifier()) {
					isUnsafe = true;
					advance();
				} else if (isPrivateSetModifier()) {
					if (privateSetSpan != null)
						fail(current(), 'Duplicate "private(set)" modifier');
					privateSetSpan = parsePrivateSetModifier();
				} else switch kindOf(current()) {
					case TokenKind.Public, TokenKind.Private: isPublic = kindOf(advance()) == TokenKind.Public;
					case TokenKind.Static: isStatic = true;
						advance();
					case TokenKind.Inline: isInline = true;
						advance();
					case TokenKind.Final: isFinal = true;
						advance();
					default: break;
				}
			}
			var memberVisibility = writtenVisibility(isInternalMember, isPublic, memberStart);
			if (match(TokenKind.Function)) {
				if (privateSetSpan != null)
					failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
				var functionStart = spanOf(previous()), methodName = textOf(consume(TokenKind.Identifier));
				if (isFinal) fail(previous(), 'Method "$name.$methodName" cannot be final');
				methods.push(parseFunctionBody(functionStart, methodName, false, isStatic, false, caseMetadata,
					isInline, memberVisibility, false, false, false, isAsync, null, false, isUnsafe));
				continue;
			}
			if (isAsync)
				failAt(memberStart, "Invalid modifier 'async' for enum member");
			if (isUnsafe)
				failAt(memberStart, "Invalid modifier 'unsafe' for enum member");
			if (!isStatic && check(TokenKind.Var))
				fail(current(), 'Enum "$name": a per-case constant is final, and a variable is static');
			if (isFinal && !isStatic) {
				if (privateSetSpan != null)
					failAt(privateSetSpan, 'Modifier "private(set)" cannot be used on final declarations');
				// A per-case constant: `final componentCount:Int;`, which each case sets (docs/design/ENUM_MEMBERS.md).
				var constantName = textOf(consume(TokenKind.Identifier));
				if (!check(TokenKind.Colon))
					fail(current(), 'Per-case constant "$name.$constantName" requires a type');
				advance();
				var constantType = parseType(),
					defaultValue = match(TokenKind.Assign) ? parseExpression() : null;
				constants.push({
					name: constantName,
					visibility: memberVisibility,
					metadata: caseMetadata,
					type: constantType,
					defaultValue: defaultValue,
					span: spanTo(memberStart, consume(TokenKind.Semicolon))
				});
				continue;
			}
			if (isFinal || check(TokenKind.Var)) {
				fields.push(parseField(caseMetadata, memberVisibility, true, isInline, isFinal, memberStart, null,
					methods, privateSetSpan));
				continue;
			}
			if (privateSetSpan != null)
				failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
			if (isUnitDeclarationStart())
				throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Unit declarations are only allowed inside abstract(Float) declarations', spanOf(current())));
			if (isStatic || isInline || isPublic != null || isInternalMember) fail(current(),
				"Enum constructor cannot have method modifiers");
			var caseToken = consumeName(),
				params:Array<compiler.syntax.Ast.AstEnumParameter> = [];
			if (match(TokenKind.LeftParen)) {
				if (!check(TokenKind.RightParen))
					do {
						var optional = match(TokenKind.Question),
							parameterStart = spanOf(current()),
							name:Null<String> = null;
						if (check(TokenKind.Identifier) && peekKind(1) == TokenKind.Colon) {
							name = textOf(advance());
							advance();
						}
						var type = parseType();
						params.push({
							name: name,
							type: type,
							optional: optional,
							span: spanTo(parameterStart, previous())
						});
					} while (match(TokenKind.Comma));
				consume(TokenKind.RightParen);
			}
			// The case's per-case constant values, written as a struct literal after its payload: `Pair {components: 2};`.
			var caseConstants:Null<Array<compiler.syntax.Ast.AstEnumCaseConstant>> = null;
			if (match(TokenKind.LeftBrace)) {
				caseConstants = [];
				if (!check(TokenKind.RightBrace))
					do {
						if (check(TokenKind.RightBrace))
							break;
						var constantToken = consume(TokenKind.Identifier);
						consume(TokenKind.Colon);
						var value = parseExpression();
						caseConstants.push({
							name: textOf(constantToken),
							value: value,
							span: spanTo(spanOf(constantToken), previous())
						});
					} while (match(TokenKind.Comma));
				consume(TokenKind.RightBrace);
			}
			cases.push({
				name: textOf(caseToken),
				metadata: caseMetadata,
				params: params,
				constants: caseConstants,
				span: spanBetween(caseToken, previous())
			});
			consume(TokenKind.Semicolon);
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		return {
			name: name,
			nameSpan: nameSpan,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			conformances: conformances,
			methods: methods,
			fields: fields,
			constants: constants,
			metadata: metadata,
			cases: cases,
			visibility: visibility,
			span: start.merge(end)
		};
	}

	var lastQualifiedNameSpan:Null<SourceSpan> = null;

	function parseQualifiedName():String {
		if (recovering && isExpressionTerminator(kindOf(current()))) {
			var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
			recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected name", span));
			return "";
		}
		var name = textOf(consumeName());
		while (match(TokenKind.Dot)) {
			if (recovering && isExpressionTerminator(kindOf(current()))) {
				var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
				recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected name",
					span));
				break;
			}
			var part = consumeName();
			lastQualifiedNameSpan = spanOf(part);
			name = names.member(name, textOf(part));
		}
		return name;
	}

	/** Numbers the lambdas of the declaration `name` from zero; returns the numbering to resume with `leaveLambdaMember`. */
	function enterLambdaMember(name:String):LambdaNumbering {
		var outer:LambdaNumbering = {
			member: lambdaMember,
			counts: lambdaCounts,
			path: lambdaPath,
			paths: lambdaPaths
		};
		lambdaMember = name;
		lambdaCounts = [[]];
		lambdaPath = new LambdaPath();
		lambdaPaths = [];
		return outer;
	}

	function leaveLambdaMember(outer:LambdaNumbering):Void {
		lambdaMember = outer.member;
		lambdaCounts = outer.counts;
		lambdaPath = outer.path;
		lambdaPaths = outer.paths;
	}

	/**
	 * Takes the identity of a lambda whose body is parsed next, in source order; `closeLambda` ends the body. The identity is
	 * `<member>#<anchor>#<ordinal>`: the anchor is where the lambda is written in its body (`lambdaPath`: the variable, field or
	 * local function it is assigned to, the calls it is an argument of, `return`), and the ordinal counts the lambdas before it
	 * with the same anchor. So adding, removing or moving a lambda leaves the names of the lambdas around it alone unless they
	 * share its anchor, and the patch planner checks those groups for renumbering (`PositionalName`). A lambda with no anchor
	 * keeps the plain `<member>#<ordinal>`. A long anchor keeps its last step and a hash of the whole.
	 */
	function openLambda():String {
		var counts = lambdaCounts[lambdaCounts.length - 1],
			anchor = lambdaAnchor(),
			known = counts.get(anchor),
			ordinal = known == null ? 0 : known,
			identity = lambdaMember + "#" + (anchor == "" ? "" : anchor + "#") + ordinal;
		lambdaUndo.record(counts, anchor, known == null ? -1 : ordinal);
		counts.set(anchor, ordinal + 1);
		lambdaCounts.push([]);
		lambdaPaths.push(lambdaPath);
		lambdaPath = new LambdaPath();
		return identity;
	}

	function closeLambda():Void {
		lambdaCounts.pop();
		var outer = lambdaPaths.pop();
		lambdaPath = outer == null ? new LambdaPath() : outer;
	}

	/**
	 * A temporary of kind `kind` the parser makes (a try expression's value, a `??` or `?.` operand, a compound assignment's
	 * target), numbered in source order within the body it is written in, as lambdas are (`openLambda`): an edit elsewhere in
	 * the file leaves the name, and so the function's IR, as it was. The depth of the lambdas around the body keeps a lambda's
	 * names apart from those of the body it is written in. Counted among the body's lambda anchors under `$kind`, which no
	 * anchor is.
	 */
	function temporaryName(kind:String):String {
		var counts = lambdaCounts[lambdaCounts.length - 1],
			key = '$' + kind,
			known = counts.get(key),
			ordinal = known == null ? 0 : known;
		lambdaUndo.record(counts, key, known == null ? -1 : ordinal);
		counts.set(key, ordinal + 1);
		return key + ':' + (lambdaCounts.length - 1) + ':' + ordinal;
	}

	static inline final LAMBDA_ANCHOR_LIMIT:Int = 48;

	function lambdaAnchor():String {
		var anchor = lambdaPath.join();
		if (anchor.byteLength() <= LAMBDA_ANCHOR_LIMIT)
			return anchor;
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...anchor.byteLength())
			hash = (hash ^ anchor.utf8Bytes().get(index)) * 16777619;
		return lambdaPath.step(lambdaPath.length - 1) + "~" + Format.hex(hash & 0x7FFFFFFF, 8).toUpperCase();
	}

	/** Parses an expression written at `step` of the path that anchors lambdas (see `openLambda`). */
	function parseAnchoredExpr(step:String):AstExprId {
		lambdaPath.push(step);
		var expression = parseExpr();
		lambdaPath.pop();
		return expression;
	}

	/** Parses call arguments up to the closing parenthesis, each anchored at its position in a call of `callee`. */
	/** `...`, three dots, as before a rest parameter or a spread argument. */
	function matchEllipsis():Bool {
		if (!(check(TokenKind.Dot) && peekKind(1) == TokenKind.Dot && peekKind(2) == TokenKind.Dot))
			return false;
		advance();
		advance();
		advance();
		return true;
	}

	/** Only a function's last argument may be a rest parameter, as in Haxe. */
	function rejectEarlyRest(arguments:Array<AstArgument>):Void
		for (index in 0...arguments.length - 1)
			switch arguments[index].type {
				case AppliedType(StdlibNames.REST, _):
					throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
						"Rest should only be used for the last function argument",
						arguments[index].span));
				default:
			}

	/** A rest parameter's type, `...values:T`, is `haxe.Rest<T>`, as in Haxe. */
	static function restType(rest:Bool, type:AstType):AstType
		return rest ? AppliedType(StdlibNames.REST, [type]) : type;

	function parseCallArguments(callee:String):Int {
		if (check(TokenKind.RightParen)) {
			lastSliceStart = 0;
			return 0;
		}
		var b = activeBuilder;
		var prevAllowBraceInit = allowBraceInit;
		allowBraceInit = true;
		var mark = exprStack.length;
		try {
			do {
				if (check(TokenKind.Identifier) && peekKind(1) == TokenKind.Colon) {
					var nameToken = current(), name = textOf(nameToken);
					advance();
					var colon = current();
					advance();
					if (check(TokenKind.Comma) || check(TokenKind.RightParen)) {
						var nameSpan = spanOf(nameToken);
						exprStack.push(b.emitNamedArgument(name, b.emitVariable(name, nameSpan),
							spanFrom(colon, nameSpan)));
						continue;
					}
					lambdaPath.pushArgument(callee, exprStack.length - mark);
					var value = parseExpr();
					lambdaPath.pop();
					exprStack.push(b.emitNamedArgument(name, value, spanFrom(nameToken, b.exprSpanAt(value))));
				} else {
					var spreadStart = current(), spread = matchEllipsis();
					lambdaPath.pushArgument(callee, exprStack.length - mark);
					var argument = parseExpr();
					lambdaPath.pop();
					exprStack.push(spread ? b.emitSpread(argument, spanFrom(spreadStart, b.exprSpanAt(argument)))
						: argument);
				}
			} while (match(TokenKind.Comma));
		} catch (error:CompileError) {
			allowBraceInit = prevAllowBraceInit;
			throw error;
		}
		allowBraceInit = prevAllowBraceInit;
		var count = exprStack.length - mark;
		lastSliceStart = b.pushPoolExprs(exprStack, mark);
		return count;
	}

	/** The step an assignment to `target` adds to the lambda path. */
	function assignedStep(target:AstExprId):String {
		var b = activeBuilder;
		return switch b.exprKindAt(target) {
			case KVariable:
				var name = b.stringAt(b.exprArg0At(target));
				QualifiedName.last(name) + "=";
			case KMember:
				b.stringAt(b.exprArg1At(target)) + "=";
			default: "[]=";
		};
	}

	/** A rewind point: parsing that is thrown away must not consume lambda numbers. */
	function lambdaMark():LambdaMark
		return {
			counts: lambdaCounts,
			countsLength: lambdaCounts.length,
			undo: lambdaUndo.length,
			path: lambdaPath,
			pathLength: lambdaPath.length,
			paths: lambdaPaths,
			pathsLength: lambdaPaths.length
		};

	/** Restores the numbering at `mark`; the same mark can be rewound to again after reparsing. */
	function rewindLambdas(mark:LambdaMark):Void {
		lambdaUndo.undoTo(mark.undo);
		lambdaCounts = mark.counts;
		lambdaCounts.truncate(mark.countsLength);
		lambdaPaths = mark.paths;
		lambdaPaths.truncate(mark.pathsLength);
		lambdaPath = mark.path;
		lambdaPath.truncate(mark.pathLength);
	}

	function parseFunction(allowMissingReturn:Bool, isExtern:Bool = false,
			?metadata:Array<compiler.syntax.Ast.AstMetadata>,
			isInline:Bool = false, visibility:AstVisibility = AstVisibility.Unwritten,
			isAsync:Bool = false, isUnsafe:Bool = false):AstFunction {
		var start = spanOf(consume(TokenKind.Function)),
			name = check(TokenKind.New) ? textOf(advance()) : textOf(consume(TokenKind.Identifier));
		return parseFunctionBody(start, name, allowMissingReturn, false, isExtern, metadata, isInline, visibility,
			false, false, false, isAsync, null, false, isUnsafe);
	}

	function parseFunctionBody(start:SourceSpan, name:String, allowMissingReturn:Bool, isStatic:Bool = false,
			isExtern:Bool = false,
			?metadata:Array<compiler.syntax.Ast.AstMetadata>, isInline:Bool = false,
			visibility:AstVisibility = AstVisibility.Unwritten, isOverride:Bool = false,
			isDynamic:Bool = false, isAbstract:Bool = false, isAsync:Bool = false,
			?parameterPropertyFields:Array<AstField>, isFinal:Bool = false, isUnsafe:Bool = false):AstFunction {
		var outer = enterLambdaMember(name);
		// Error recovery resumes outside this declaration, so the numbering is restored on errors too.
		var parsed:AstFunction;
		try {
			parsed = parseFunctionDeclaration(start, name, allowMissingReturn, isStatic, isExtern, metadata, isInline,
				visibility, isOverride, isDynamic, isAbstract, isAsync, parameterPropertyFields, isFinal, isUnsafe);
		} catch (error:CompileError) {
			leaveLambdaMember(outer);
			throw error;
		}
		leaveLambdaMember(outer);
		return parsed;
	}

	/** A function's body directly into `bodyBuilder`: a block, or one statement (`function f() return 1;`). */
	function parseBodyColumnar(?implicitReturnVar:String,
			?prependAssignments:Array<{name:String, span:SourceSpan}>):{
				body:AstBody,
				end:SourceSpan
			} {
		var prevBuilder = activeBuilder;
		var b = bodyBuilder;
		b.reset();
		activeBuilder = b;
		var mark = stmtStack.length;
		var end:SourceSpan;
		try {
			if (match(TokenKind.LeftBrace)) {
				var bodyStart = position;
				if (!recovering) {
					while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof))
						parseStatements();
				} else {
					while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
						var statementStart = position,
							statementLambdas = lambdaMark(),
							stmtMark = stmtStack.length,
							bMark = b.pushMark();
						try {
							parseStatements();
							b.dropMark(bMark);
							// A statement recovery repaired without taking a token (a stray `,` after a block), its error reported, is
							// skipped.
							if (position == statementStart) {
								stmtStack.push(b.emitErrorStmt(spanOf(current())));
								synchronizeStatement(bodyStart, statementStart);
							}
						} catch (error:CompileError) {
							rewindLambdas(statementLambdas);
							stmtStack.truncate(stmtMark);
							b.rewindMark(bMark);
							recordRecoveryDiagnostic(error.diagnostic);
							stmtStack.push(b.emitErrorStmt(error.diagnostic.span));
							synchronizeStatement(bodyStart, statementStart);
						}
					}
				}
				end = spanOf(consume(TokenKind.RightBrace));
			} else if (recoveringAtEnd()) {
				missingFunctionBody();
				end = spanOf(current());
			} else {
				parseStatements();
				end = b.stmtSpanAt(stmtStack[stmtStack.length - 1]);
			}
		} catch (error:Exception) {
			stmtStack.truncate(mark);
			activeBuilder = prevBuilder;
			throw error;
		}
		if (prependAssignments != null && prependAssignments.length > 0) {
			var insertAt = (stmtStack.length > mark && isSuperCallStmt(b, stmtStack[mark])) ? mark + 1 : mark;
			var tail:Array<AstStmtId> = [];
			for (i in insertAt...stmtStack.length)
				tail.push(stmtStack[i]);
			stmtStack.truncate(insertAt);
			for (prop in prependAssignments)
				stmtStack.push(b.emitAssignment("this." + prop.name,
					b.emitVariable(prop.name, prop.span, AstReference.BARE), prop.span));
			for (stmt in tail)
				stmtStack.push(stmt);
		}
		if (implicitReturnVar != null
			&& (stmtStack.length == mark || !builderStmtAlwaysExits(b, stmtStack[stmtStack.length - 1]))) {
			stmtStack.push(b.emitReturn(b.emitVariable(implicitReturnVar, end, AstReference.BARE), end));
		}
		var count = stmtStack.length - mark;
		var rootStart = b.pushPoolStmts(stmtStack, mark);
		var body = b.finish(rootStart, count);
		activeBuilder = prevBuilder;
		return {body: body, end: end};
	}

	static function isSuperCallStmt(b:AstBodyBuilder, id:AstStmtId):Bool {
		return switch b.stmtKindAt(id) {
			case SExpression:
				var expr = b.stmtArg0At(id);
				b.exprKindAt(expr) == KCall && b.stringAt(b.exprArg0At(expr)) == "super";
			case SAnnotatedStatement:
				isSuperCallStmt(b, b.stmtArg1At(id));
			default:
				false;
		};
	}

	static function builderStmtAlwaysExits(b:AstBodyBuilder, id:AstStmtId):Bool {
		return switch b.stmtKindAt(id) {
			case SReturn, SReturnVoid, SThrow: true;
			case SAnnotatedStatement: builderStmtAlwaysExits(b, b.stmtArg1At(id));
			case SIf:
				if (b.stmtArg2At(id) >= 0)
					return false;
				var meta = b.stmtArg1At(id),
					thenStart = b.poolAt(meta),
					thenCount = b.poolAt(meta + 1),
					elseStart = b.poolAt(meta + 2),
					elseCount = b.poolAt(meta + 3);
				thenCount > 0 && elseCount > 0
					&& builderStmtAlwaysExits(b, b.poolAt(thenStart + thenCount - 1))
					&& builderStmtAlwaysExits(b, b.poolAt(elseStart + elseCount - 1));
			default: false;
		};
	}

	function parseStatementsToArray(target:Array<AstStatement>):Void {
		var prevBuilder = activeBuilder;
		var b = standaloneBuilder;
		b.reset();
		activeBuilder = b;
		var mark = stmtStack.length;
		try {
			parseStatements();
		} catch (error:Exception) {
			stmtStack.truncate(mark);
			activeBuilder = prevBuilder;
			throw error;
		}
		var count = stmtStack.length - mark;
		var rootStart = b.pushPoolStmts(stmtStack, mark);
		var body = b.finish(rootStart, count);
		activeBuilder = prevBuilder;
		for (s in body.decode())
			target.push(s);
		body.release();
	}

	function parseFunctionDeclaration(start:SourceSpan, name:String, allowMissingReturn:Bool, isStatic:Bool,
			isExtern:Bool,
			metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>, isInline:Bool, visibility:AstVisibility,
			isOverride:Bool, isDynamic:Bool, isAbstract:Bool = false, isAsync:Bool = false,
			?parameterPropertyFields:Array<AstField>, isFinal:Bool = false, isUnsafe:Bool = false):AstFunction {
		// Every caller has just read the name.
		var nameToken = previous(), nameSpan = textOf(nameToken) == name ? spanOf(nameToken) : null;
		var typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = parseTypeParameters(typeConstraints);
		consume(TokenKind.LeftParen);
		var arguments:Array<AstArgument> = [];
		var prependAssignments:Null<Array<{name:String, span:SourceSpan}>> = null;
		if (!check(TokenKind.RightParen) && !recoveringAtEnd()) {
			do {
				var argMetadata = parseArgumentMetadata();
				var propModStart:Null<SourceSpan> = null;
				var isPropPublic:Null<Bool> = null,
					isPropInternal = false,
					propPrivateSetSpan:Null<SourceSpan> = null,
					isPropFinal = false,
					isPropVar = false;
				while (true) {
					if (isInternalModifier()) {
						if (propModStart == null)
							propModStart = spanOf(current());
						isPropInternal = true;
						advance();
						continue;
					}
					if (isPrivateSetModifier()) {
						if (propModStart == null)
							propModStart = spanOf(current());
						if (propPrivateSetSpan != null)
							fail(current(), 'Duplicate "private(set)" modifier');
						propPrivateSetSpan = parsePrivateSetModifier();
						continue;
					}
					switch kindOf(current()) {
						case TokenKind.Public, TokenKind.Private:
							if (propModStart == null)
								propModStart = spanOf(current());
							if (isPropPublic != null)
								fail(current(), 'Duplicate visibility modifier on parameter');
							isPropPublic = kindOf(current()) == TokenKind.Public;
							advance();
						case TokenKind.Final:
							if (propModStart == null)
								propModStart = spanOf(current());
							isPropFinal = true;
							advance();
						case TokenKind.Var:
							if (propModStart == null)
								propModStart = spanOf(current());
							isPropVar = true;
							advance();
						default:
							break;
					}
				}
				if (propModStart != null && (check(TokenKind.At) || isEscapingParameterModifier())) {
					var extraMeta = parseArgumentMetadata();
					if (extraMeta != null) {
						if (argMetadata == null)
							argMetadata = extraMeta;
						else
							for (entry in extraMeta)
								argMetadata.push(entry);
					}
				}
				var rest = matchEllipsis(),
					optional = match(TokenKind.Question),
					argumentToken = consume(TokenKind.Identifier);
				var argumentType = restType(rest, match(TokenKind.Colon) ? parseType() : InferredType),
					hasDefault = match(TokenKind.Assign),
					defaultStart = current(),
					defaultValue = hasDefault ? parseExpression() : null;
				var argName = textOf(argumentToken),
					argSpan = spanBetween(argumentToken, previous()),
					argNameSpan = spanOf(argumentToken);
				if (propModStart != null) {
					if (parameterPropertyFields == null)
						failAt(propModStart,
							'Constructor parameter properties are only allowed on class or struct "new" constructors');
					if (!isPropFinal && !isPropVar)
						failAt(propModStart, 'Constructor parameter property "$argName" requires "final" or "var"');
					if (isPropFinal && isPropVar)
						failAt(propModStart,
							'Cannot combine "final" and "var" on constructor parameter property "$argName"');
					if (propPrivateSetSpan != null && isPropFinal)
						failAt(propPrivateSetSpan, 'Modifier "private(set)" cannot be used on final declarations');
					if (rest)
						failAt(propModStart, 'Constructor parameter property "$argName" cannot be a rest parameter');
					if (argumentType == InferredType)
						failAt(argNameSpan, 'Constructor parameter property "$argName" requires an explicit type');
					var fieldVisibility = writtenVisibility(isPropInternal, isPropPublic, propModStart);
					var fieldProperty:Null<FieldProperty> = propPrivateSetSpan != null ? {
						read: DefaultAccess,
						write: NullAccess
					} : null;
					var fieldType = optional && !argumentType.match(NullableType(_)) ? NullableType(argumentType)
						: argumentType;
					var fullSpan = propModStart.merge(argSpan);
					if (parameterPropertyFields != null)
						parameterPropertyFields.push(variableField(argName, argMetadata == null ? [] : argMetadata,
							fieldType, null, fieldProperty, fieldVisibility, false, false, isPropFinal, fullSpan,
							fullSpan, argNameSpan));
					if (prependAssignments == null)
						prependAssignments = [];
					prependAssignments.push({name: argName, span: argNameSpan});
				}
				arguments.push({
					name: argName,
					type: argumentType,
					span: argSpan,
					nameSpan: argNameSpan,
					optional: optional,
					defaultValue: defaultValue,
					defaultValueSpan: hasDefault ? spanBetween(defaultStart, previous()) : null,
					metadata: argMetadata,
					escapesByDefault: escapingByDefault ? true : null
				});
			} while (match(TokenKind.Comma));
			rejectEarlyRest(arguments);
		}
		consume(TokenKind.RightParen);
		var result = match(TokenKind.Colon) ? parseType() : (allowMissingReturn
			&& name == "new") ? VoidType : InferredType;
		var body:AstBody, end:SourceSpan;
		var skippedBody = false;
		if (isAbstract) {
			// Nothing gives an abstract method's types but its declaration.
			if (result == InferredType)
				fail(previous(), 'Abstract method "$name" needs its return type written');
			for (argument in arguments)
				if (argument.type == InferredType)
					fail(current(), 'Abstract method "$name" needs the type of argument "${argument.name}" written');
			end = spanOf(consume(TokenKind.Semicolon));
			// A body no instance reaches, since every concrete subclass writes its own: each stage sees an ordinary method.
			// A string, which needs no standard-library class.
			bodyBuilder.reset();
			var msgId = bodyBuilder.emitStringLiteral('Abstract method "$name" was called', start);
			var throwId = bodyBuilder.emitThrow(msgId, start);
			var rootStart = bodyBuilder.pushPool1(throwId);
			body = bodyBuilder.finish(rootStart, 1);
		} else if (isExtern) {
			end = spanOf(consume(TokenKind.Semicolon));
			body = AstBody.empty();
		} else if (canSkipFunctionBody(name, isInline, typeParameters, arguments, result, metadata)) {
			end = skipBracedBody();
			body = AstBody.placeholder();
			skippedBody = true;
			skippedAnyBody = true;
		} else {
			var parsed = parseBodyColumnar(null, prependAssignments);
			body = parsed.body;
			end = parsed.end;
		}
		if (!skippedBody)
			checkLocalsBody(arguments, body);
		return {
			name: name,
			nameSpan: nameSpan,
			isStatic: isStatic,
			visibility: visibility,
			isOverride: isOverride,
			isFinal: isFinal ? true : null,
			isDynamic: isDynamic,
			isAbstract: isAbstract ? true : null,
			// A function with `@:hlNative` is the native, as Haxe compiles it on HashLink: an extern one, whose body (if it has one)
			// is typed but never runs (`ProgramTyper.checkNativeBoundBodies`). Haxeon binds it on Wasm too, as it binds an extern's
			// `@:hlNative` there (the Wasm runtime provides `haxeon_runtime`'s natives).
			isExtern: isExtern || hasMetadataNamed(metadata, "hlNative"),
			isInline: isInline,
			isAsync: isAsync ? true : null,
			// `@:unsafe` is the stage0 bootstrap bridge for self-hosted `src/` and `stdlib/` files.
			isUnsafe: (isUnsafe || hasMetadataNamed(metadata, "unsafe")) ? true : null,
			metadata: metadata == null ? NO_METADATA : metadata,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			arguments: arguments.length == 0 ? NO_ARGUMENTS : arguments,
			result: result,
			body: body,
			span: start.merge(end)
		};
	}

	function canSkipFunctionBody(name:String, isInline:Bool, typeParameters:Array<String>,
			arguments:Array<AstArgument>, result:AstType,
			metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool {
		if (!skipBodies || recovering || !check(TokenKind.LeftBrace))
			return false;
		if (skipAllBodies)
			return true;
		if (enclosingTypeRequiresBodies || isInline || name == "new" || name == "main" || typeParameters.length > 0)
			return false;
		if (result == InferredType)
			return false;
		for (argument in arguments)
			if (argument.type == InferredType)
				return false;
		if (hasMetadataNamed(metadata, "noGc") || hasMetadataNamed(metadata, "hlNative"))
			return false;
		return true;
	}

	function canSkipAccessorBody(isInline:Bool):Bool {
		if (!skipBodies || recovering || !check(TokenKind.LeftBrace))
			return false;
		return skipAllBodies || (!enclosingTypeRequiresBodies && !isInline);
	}

	/** Skips a balanced `{ ... }` body without allocating AST nodes; returns the closing `}` span. */
	function skipBracedBody():SourceSpan {
		var open = consume(TokenKind.LeftBrace), depth = 1;
		while (depth > 0 && !check(TokenKind.Eof)) {
			var token = advance();
			switch kindOf(token) {
				case TokenKind.LeftBrace:
					depth++;
				case TokenKind.RightBrace:
					depth--;
					if (depth == 0)
						return spanOf(token);
				default:
			}
		}
		fail(open, "Unclosed block");
		return spanOf(previous());
	}

	static function hasMetadataNamed(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>, name:String):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	function synchronizeStatement(bodyStart:Int, statementStart:Int):Void {
		var braceDepth = 0;
		for (index in bodyStart...position)
			switch kindAt(index) {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				default:
			}
		if (position <= statementStart && !check(TokenKind.Eof))
			advance();
		while (!check(TokenKind.Eof)) {
			if (braceDepth == 0 && (check(TokenKind.RightBrace) || isStatementKeyword(kindOf(current()))))
				return;
			var consumed = kindOf(advance());
			switch consumed {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				case TokenKind.Semicolon:
					if (braceDepth == 0)
						return;
				default:
			}
		}
	}

	function parseTypeParameters(?constraints:Array<AstTypeConstraint>):Array<String> {
		if (!match(TokenKind.Less))
			return NO_NAMES;
		var result = [];
		do {
			var parameter = consume(TokenKind.Identifier);
			if (result.indexOf(textOf(parameter)) >= 0)
				fail(parameter, 'Duplicate type parameter "${textOf(parameter)}"');
			result.push(textOf(parameter));
			// `T:Measured`, `T:Readable & Writable` (Haxe 4's spelling of several constraints) or `T:(Readable, Writable)`.
			if (match(TokenKind.Colon)) {
				var grouped = match(TokenKind.LeftParen);
				do {
					var constraint = parseType();
					if (constraints != null)
						constraints.push({
							parameter: textOf(parameter),
							type: constraint,
							span: spanBetween(parameter, previous())
						});
				} while (grouped ? match(TokenKind.Comma) : match(TokenKind.Ampersand));
				if (grouped)
					consume(TokenKind.RightParen);
			}
		} while (match(TokenKind.Comma));
		consume(TokenKind.Greater);
		return result;
	}

	function parseTypeArguments():Array<AstType> {
		var result = [];
		if (!match(TokenKind.Less))
			return result;
		do result.push(parseType()) while (match(TokenKind.Comma));
		consume(TokenKind.Greater);
		return result;
	}

	function parseClass(visibility:AstVisibility, metadata:Array<compiler.syntax.Ast.AstMetadata>,
			isExtern:Bool = false,
			isStruct:Bool = false, isAbstract:Bool = false, isFinal:Bool = false):AstClass {
		var start = spanOf(consume(isStruct ? TokenKind.Struct : TokenKind.Class)),
			name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = parseTypeParameters(typeConstraints),
			base:Null<AstType> = null,
			interfaces = [];
		if (isStruct && match(TokenKind.Extends))
			fail(previous(), 'Struct "$name" cannot extend a class; use "implements" to declare interface conformance');
		if (!isStruct && match(TokenKind.Extends)) base = parseType();
		if (isStruct && match(TokenKind.Colon))
			fail(previous(), 'Struct "$name": use "implements" to declare conformance');
		while (match(TokenKind.Implements)) {
			interfaces.push(parseType());
			if (match(TokenKind.Comma)) fail(previous(), 'Type "$name": repeat "implements" for each interface');
		}
		consume(TokenKind.LeftBrace);
		var previousRequiresBodies = enclosingTypeRequiresBodies;
		enclosingTypeRequiresBodies = isStruct || typeParameters.length > 0 || hasMetadataNamed(metadata, "noGc");
		defer enclosingTypeRequiresBodies = previousRequiresBodies;
		var fields = [], methods = [], bodyStart = position;
		while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
			var memberStart = position;
			try {
				var memberMetadata = parseMetadata();
				if (isMacroModifier()) {
					skipMacroFunction();
					continue;
				}
				// Haxe's position of a field starts at its first modifier, after its metadata.
				var modifierStart = spanOf(current());
				var isStatic = false,
					isInline = false,
					isFinal = false,
					isOverride = false,
					isExternMember = false,
					isDynamic = false,
					isAbstractMember = false,
					isAsync = false,
					isUnsafe = false;
				var isPublic:Null<Bool> = null, isInternalMember = false, privateSetSpan:Null<SourceSpan> = null;
				while (true) {
					if (isAbstractMemberModifier()) {
						isAbstractMember = true;
						advance();
						continue;
					}
					if (isDynamicModifier()) {
						isDynamic = true;
						advance();
						continue;
					}
					if (isAsyncModifier()) {
						isAsync = true;
						advance();
						continue;
					}
					if (isUnsafeModifier()) {
						isUnsafe = true;
						advance();
						continue;
					}
					if (isInternalModifier()) {
						isInternalMember = true;
						advance();
						continue;
					}
					if (kindOf(current()) == TokenKind.Identifier && textOf(current()) == "override") {
						isOverride = true;
						advance();
						continue;
					}
					if (isExternModifier()) {
						isExternMember = true;
						advance();
						continue;
					}
					if (isPrivateSetModifier()) {
						if (privateSetSpan != null)
							fail(current(), 'Duplicate "private(set)" modifier');
						privateSetSpan = parsePrivateSetModifier();
						continue;
					}
					switch kindOf(current()) {
						case TokenKind.Public, TokenKind.Private:
							isPublic = kindOf(current()) == TokenKind.Public;
							advance();
						case TokenKind.Static:
							advance();
							isStatic = true;
						case TokenKind.Inline:
							advance();
							isInline = true;
						case TokenKind.Final:
							advance();
							isFinal = true;
						default:
							break;
					}
				}
				var memberVisibility = writtenVisibility(isInternalMember, isPublic, modifierStart);
				if (isAbstractMember) {
					if (!check(TokenKind.Function))
						fail(current(), "Only a method can be abstract");
					if (!isAbstract)
						failAt(modifierStart,
							'Class "$name" has an abstract method, so it must be declared abstract class');
					if (isStatic || isInline || isFinal || isDynamic || isExternMember || isAsync)
						failAt(modifierStart,
							"An abstract method cannot be static, inline, final, dynamic, extern or async");
				}
				if (match(TokenKind.Function)) {
					if (privateSetSpan != null)
						failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
					var functionStart = spanOf(previous()),
						methodName = check(TokenKind.New) ? textOf(advance()) : textOf(consume(TokenKind.Identifier));
					if (isAbstractMember && methodName == "new")
						fail(previous(), "A constructor cannot be abstract");
					if (isAsync && methodName == "new")
						fail(previous(), "A constructor cannot be async");
					if (isStatic && isFinal)
						failAt(modifierStart, "Invalid modifier combination: final + static");
					methods.push(parseFunctionBody(functionStart, methodName, true, isStatic,
						externBody(isExtern, isExternMember, isInline), memberMetadata, isInline, memberVisibility,
						isOverride, isDynamic, isAbstractMember, isAsync,
						(methodName == "new" && !isStatic) ? fields : null, isFinal, isUnsafe));
				} else {
					if (!isFinal && !check(TokenKind.Var) && isUnitDeclarationStart())
						throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Unit declarations are only allowed inside abstract(Float) declarations',
							spanOf(current())));
					var field = parseField(memberMetadata, memberVisibility, isStatic, isInline, isFinal, null,
						modifierStart, methods, privateSetSpan);
					rejectDynamicVariable(isDynamic, field.name, modifierStart);
					rejectAsyncVariable(isAsync, field.name, modifierStart);
					rejectUnsafeVariable(isUnsafe, field.name, modifierStart);
					fields.push(field);
				}
			} catch (error:CompileError) {
				if (!recovering)
					throw error;
				recordRecoveryDiagnostic(error.diagnostic);
				synchronizeClassMember(bodyStart, memberStart);
			}
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		return {
			name: name,
			nameSpan: nameSpan,
			isStruct: isStruct,
			isExtern: isExtern,
			isAbstract: isAbstract ? true : null,
			isFinal: isFinal ? true : null,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			visibility: visibility,
			metadata: metadata,
			base: base,
			interfaces: interfaces.length == 0 ? NO_TYPES : interfaces,
			fields: fields,
			methods: methods,
			span: start.merge(end)
		};
	}

	/**
	 * A field after its modifiers, of a class or of the module: `var` (optional after `final`), the name, `(get, set)` or an
	 * inline `{ get ...; set(v) ... }` accessor block, the type and the initializer.
	 */
	function parseField(memberMetadata:Array<compiler.syntax.Ast.AstMetadata>, visibility:AstVisibility, isStatic:Bool,
			isInline:Bool, isFinal:Bool, ?start:SourceSpan, ?declarationStart:SourceSpan,
			?methods:Array<AstFunction>, ?privateSetSpan:SourceSpan, bodyless:Bool = false):AstField {
		var fieldStart = start == null ? spanOf(current()) : start;
		match(TokenKind.Var);
		var name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			property = parseFieldProperty(),
			type = match(TokenKind.Colon) ? parseType() : null,
			initializer = parseFieldInitializer(name);
		if (privateSetSpan != null) {
			if (isFinal)
				failAt(privateSetSpan, 'Modifier "private(set)" cannot be used on final declarations');
			if (property != null)
				failAt(privateSetSpan, 'Modifier "private(set)" cannot be combined with property accessors');
			if (check(TokenKind.LeftBrace))
				failAt(privateSetSpan, 'Modifier "private(set)" cannot be combined with a property accessor block');
			property = {read: DefaultAccess, write: NullAccess};
		}
		if (check(TokenKind.LeftBrace)) {
			if (isFinal)
				fail(current(), 'Property accessor block is only allowed on var declarations');
			if (property != null)
				fail(current(), 'Cannot combine property accessors "(...)" with an accessor block "{ ... }"');
			var propertyType = type;
			if (propertyType == null) {
				fail(current(), 'Property "$name" with an accessor block requires an explicit type');
				propertyType = InferredType;
			}
			var block = parsePropertyAccessors(name, propertyType, isStatic, isInline, methods, bodyless);
			return variableField(name, memberMetadata, type, initializer, {read: block.read, write: block.write},
				visibility, isStatic, false, false, fieldStart.merge(block.end),
				declarationStart == null ? null : declarationStart.merge(block.end), nameSpan);
		}
		if (type == null && initializer == null)
			fail(current(), 'Field "$name" requires a type or initializer');
		var end = variableEnd(initializer);
		return variableField(name, memberMetadata, type, initializer, property, visibility, isStatic, isInline, isFinal,
			fieldStart.merge(end), declarationStart == null ? null : declarationStart.merge(end), nameSpan);
	}

	function parsePropertyAccessors(name:String, type:AstType, isStatic:Bool, fieldInline:Bool,
			methods:Null<Array<AstFunction>>, bodyless:Bool):{
				read:AstFieldAccess,
				write:AstFieldAccess,
				end:SourceSpan
			} {
		var openBrace = consume(TokenKind.LeftBrace);
		if (check(TokenKind.RightBrace))
			fail(openBrace, 'Property "$name" accessor block cannot be empty');
		var hasGet = false, hasDefaultGet = false, hasSet = false;
		var defaultGetSpan:Null<SourceSpan> = null;
		while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
			var accessorStart = spanOf(current()),
				accessorInline = match(TokenKind.Inline);
			if (!check(TokenKind.Identifier) || (textOf(current()) != "get" && textOf(current()) != "set"))
				fail(current(), 'Expected "get" or "set" in property "$name" accessor block');
			var accessorToken = advance(),
				accessorKind = textOf(accessorToken),
				accessorNameSpan = spanOf(accessorToken);
			if (accessorKind == "get") {
				if (hasGet)
					fail(accessorToken, 'Duplicate "get" accessor in property "$name"');
				hasGet = true;
				if (bodyless) {
					if (accessorInline)
						failAt(accessorStart, 'Interface property accessor cannot be inline');
					consume(TokenKind.Semicolon);
				} else if (match(TokenKind.Semicolon)) {
					if (accessorInline)
						failAt(accessorStart, 'Default "get;" accessor cannot be inline');
					hasDefaultGet = true;
					defaultGetSpan = accessorStart;
				} else {
					var methodName = "get_" + name,
						body:AstBody,
						accessorEnd:SourceSpan;
					if (canSkipAccessorBody(fieldInline || accessorInline)) {
						accessorEnd = skipBracedBody();
						body = AstBody.placeholder();
						skippedAnyBody = true;
					} else {
						var outer = enterLambdaMember(methodName),
							parsed:{body:AstBody, end:SourceSpan};
						try {
							parsed = parseBodyColumnar();
						} catch (error:CompileError) {
							leaveLambdaMember(outer);
							throw error;
						}
						leaveLambdaMember(outer);
						checkLocalsBody([], parsed.body);
						body = parsed.body;
						accessorEnd = parsed.end;
					}
					if (methods != null)
						methods.push({
							name: methodName,
							nameSpan: accessorNameSpan,
							isStatic: isStatic,
							visibility: AstVisibility.Private,
							isOverride: false,
							isDynamic: false,
							isExtern: false,
							isInline: fieldInline || accessorInline,
							metadata: [],
							typeParameters: [],
							typeConstraints: [],
							arguments: [],
							result: type,
							body: body,
							span: accessorStart.merge(accessorEnd)
						});
				}
			} else {
				if (hasSet)
					fail(accessorToken, 'Duplicate "set" accessor in property "$name"');
				hasSet = true;
				if (bodyless) {
					if (accessorInline)
						failAt(accessorStart, 'Interface property accessor cannot be inline');
					consume(TokenKind.Semicolon);
				} else {
					var paramName = "value",
						paramSpan = accessorNameSpan,
						paramNameSpan:Null<SourceSpan> = null;
					if (match(TokenKind.LeftParen)) {
						var paramToken = consume(TokenKind.Identifier);
						paramName = textOf(paramToken);
						paramSpan = spanOf(paramToken);
						paramNameSpan = paramSpan;
						consume(TokenKind.RightParen);
					}
					if (check(TokenKind.Semicolon))
						fail(current(), 'Property "set" accessor requires a body');
					var setterArg:AstArgument = {
						name: paramName,
						type: type,
						span: paramSpan,
						nameSpan: paramNameSpan,
						optional: false,
						defaultValue: null,
						defaultValueSpan: null,
						metadata: null,
						escapesByDefault: escapingByDefault ? true : null
					};
					var methodName = "set_" + name,
						body:AstBody,
						accessorEnd:SourceSpan;
					if (canSkipAccessorBody(fieldInline || accessorInline)) {
						accessorEnd = skipBracedBody();
						body = AstBody.placeholder();
						skippedAnyBody = true;
					} else {
						var outer = enterLambdaMember(methodName),
							parsed:{body:AstBody, end:SourceSpan};
						try {
							parsed = parseBodyColumnar(paramName);
						} catch (error:CompileError) {
							leaveLambdaMember(outer);
							throw error;
						}
						leaveLambdaMember(outer);
						checkLocalsBody([setterArg], parsed.body);
						body = parsed.body;
						accessorEnd = parsed.end;
					}
					if (methods != null)
						methods.push({
							name: methodName,
							nameSpan: accessorNameSpan,
							isStatic: isStatic,
							visibility: AstVisibility.Private,
							isOverride: false,
							isDynamic: false,
							isExtern: false,
							isInline: fieldInline || accessorInline,
							metadata: [],
							typeParameters: [],
							typeConstraints: [],
							arguments: [setterArg],
							result: type,
							body: body,
							span: accessorStart.merge(accessorEnd)
						});
				}
			}
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		if (!bodyless && hasDefaultGet && !hasSet)
			failAt(defaultGetSpan != null ? defaultGetSpan : spanOf(openBrace),
				'Property "$name" with default "get;" requires a "set" accessor; use "final" or "private(set) var" instead');
		return {
			read: hasDefaultGet ? DefaultAccess : (hasGet ? GetAccess : NeverAccess),
			write: hasSet ? SetAccess : NeverAccess,
			end: end
		};
	}

	inline function isPrivateSetModifier():Bool
		return check(TokenKind.Private) && peekKind(1) == TokenKind.LeftParen;

	function parsePrivateSetModifier():SourceSpan {
		var start = spanOf(consume(TokenKind.Private));
		consume(TokenKind.LeftParen);
		var mode = consume(TokenKind.Identifier);
		if (textOf(mode) != "set")
			fail(mode, 'Expected "set" in private(set) modifier, got "${textOf(mode)}"');
		var end = spanOf(consume(TokenKind.RightParen));
		return start.merge(end);
	}

	static function variableField(name:String, metadata:Array<Ast.AstMetadata>, type:Null<AstType>,
			initializer:Null<AstExpression>, property:Null<FieldProperty>, visibility:AstVisibility, isStatic:Bool,
			isInline:Bool, isFinal:Bool, span:SourceSpan, declarationSpan:Null<SourceSpan>,
			?nameSpan:SourceSpan):AstField {
		return {
			name: name,
			nameSpan: nameSpan,
			visibility: visibility,
			metadata: metadata,
			type: type,
			initializer: initializer,
			readAccess: property == null ? null : property.read,
			writeAccess: property == null ? null : property.write,
			isStatic: isStatic,
			isInline: isInline,
			isFinal: isFinal,
			span: span,
			declarationSpan: declarationSpan
		};
	}

	function parseFieldProperty():Null<FieldProperty> {
		if (!match(TokenKind.LeftParen))
			return null;
		var read = parseFieldAccess();
		consume(TokenKind.Comma);
		var write = parseFieldAccess();
		consume(TokenKind.RightParen);
		return {read: read, write: write};
	}

	function parseFieldInitializer(member:String):Null<AstExpression> {
		if (!match(TokenKind.Assign))
			return null;
		var outer = enterLambdaMember(member), initializer:AstExpression;
		try {
			initializer = parseExpression();
		} catch (error:CompileError) {
			leaveLambdaMember(outer);
			throw error;
		}
		leaveLambdaMember(outer);
		return initializer;
	}

	function variableEndCol(initializer:AstExprId):SourceSpan
		return initializer == AstExprId.NONE ? spanOf(consume(TokenKind.Semicolon)) : expressionEndCol(initializer);

	function variableEnd(initializer:Null<AstExpression>):SourceSpan
		return initializer == null ? spanOf(consume(TokenKind.Semicolon)) : expressionEnd(initializer);

	function parseScriptVariables(metadata:Array<Ast.AstMetadata>, variables:ScriptVariables, fields:Array<AstField>,
			statements:Array<AstStatement>):Void {
		var isFinal = check(TokenKind.Final), start = spanOf(advance()), first = statements.length;
		if (isFinal && check(TokenKind.Var)) {
			variables.localError = variables.localError ?? scriptVariableError("Expected Identifier, got Var");
			advance();
		}
		var more:Bool;
		do {
			var nameToken = consume(TokenKind.Identifier), name = textOf(nameToken), nameSpan = spanOf(nameToken);
			if (check(TokenKind.LeftParen))
				variables.localError = variables.localError ?? scriptVariableError(isFinal
					? "Local final declarations require an initializer" : "Expected Semicolon, got LeftParen");
			var property = parseFieldProperty(), type = match(TokenKind.Colon) ? parseType() : null;
			// Use field lambda identities so the explicit-main AST matches an ordinary module's AST.
			var occurrence = variables.names.get(name) ?? 0;
			variables.names.set(name, occurrence + 1);
			var initializer = parseFieldInitializer(occurrence == 0 ? name : name + "=" + occurrence);
			if (initializer == null) {
				if (isFinal)
					variables.localError = variables.localError
						?? scriptVariableError("Local final declarations require an initializer");
				if (type == null)
					variables.fieldError = variables.fieldError
						?? scriptVariableError('Field "$name" requires a type or initializer');
			}
			more = check(TokenKind.Comma);
			var end:SourceSpan;
			if (more) {
				variables.fieldError = variables.fieldError ?? scriptVariableError("Expected Semicolon, got Comma");
				end = initializer == null ? spanOf(previous()) : expressionSpan(initializer);
				advance();
			} else
				end = variableEnd(initializer);
			var span = start.merge(end);
			variables.fieldIndexes.set(fields.length, true);
			fields.push(variableField(name, metadata, type, initializer, property, AstVisibility.Public, true, false,
				isFinal, span,
				null, nameSpan));
			if (initializer == null)
				statements.push(UninitializedDeclaration(name, type == null ? InferredType : type, span, nameSpan));
			else {
				statements.push(VarDeclaration(name, type, initializer, span, nameSpan, isFinal ? true : null));
				if (isFinal)
					finalLocals.set(nameSpan.start, true);
			}
		} while (more);
		applyStatementMetadataTree(statements, first, metadata);
	}

	function scriptVariableError(message:String):Diagnostic
		return new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, spanOf(current()));

	/** `extern` among a member's modifiers. */
	inline function isExternModifier():Bool
		return kindOf(current()) == TokenKind.Identifier && textOf(current()) == "extern";

	/**
	 * Whether a method has no body: every method of an extern type, and, as in Haxe, an `extern` member that is not inline (a
	 * native, `@:hlNative(...) static extern function f():Int;`). An `extern inline` member has a body, which is always inlined.
	 */
	/** `abstract` before a method's other modifiers or `function`, not a member named so. */
	function isAbstractMemberModifier():Bool {
		if (!(check(TokenKind.Identifier) && textOf(current()) == "abstract"))
			return false;
		return switch peekKind(1) {
			case TokenKind.Function | TokenKind.Var | TokenKind.Public | TokenKind.Private | TokenKind.Static
				| TokenKind.Inline | TokenKind.Final: true;
			case TokenKind.Identifier: ["override", "internal", "dynamic", "extern",
				"unsafe"].indexOf(textOf(ahead(1))) >= 0;
			case _: false;
		};
	}

	static function externBody(externType:Bool, externMember:Bool, isInline:Bool):Bool
		return externType || (externMember && !isInline);

	inline function isMacroModifier():Bool
		return check(TokenKind.Identifier) && textOf(current()) == "macro";

	/** Macro declarations are compile-time only; retain their source tokens but omit them from the runtime AST. */
	function skipMacroFunction():Void {
		advance();
		while (check(TokenKind.Public) || check(TokenKind.Private) || check(TokenKind.Static) || check(TokenKind.Inline)
			|| check(TokenKind.Final))
			advance();
		if (!match(TokenKind.Function))
			fail(current(), "Macro modifier requires a function declaration");
		var parentheses = 0, brackets = 0, bodyDepth = 0;
		while (!check(TokenKind.Eof)) {
			var token = advance();
			switch kindOf(token) {
				case TokenKind.LeftParen:
					parentheses++;
				case TokenKind.RightParen:
					if (parentheses > 0)
						parentheses--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					if (brackets > 0)
						brackets--;
				case TokenKind.LeftBrace if (parentheses == 0 && brackets == 0):
					bodyDepth = 1;
					while (bodyDepth > 0 && !check(TokenKind.Eof))
						switch kindOf(advance()) {
							case TokenKind.LeftBrace: bodyDepth++;
							case TokenKind.RightBrace: bodyDepth--;
							default:
						}
					if (bodyDepth != 0)
						fail(token, "Unclosed macro function body");
					return;
				case TokenKind.Semicolon if (parentheses == 0 && brackets == 0):
					return;
				case TokenKind.RightBrace if (parentheses == 0 && brackets == 0):
					fail(token, "Macro modifier requires a function declaration");
				default:
			}
		}
		fail(previous(), "Unclosed macro function declaration");
	}

	function synchronizeClassMember(bodyStart:Int, memberStart:Int):Void {
		var braceDepth = 0;
		for (index in bodyStart...position)
			switch kindAt(index) {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				default:
			}
		if (position <= memberStart && !check(TokenKind.Eof))
			advance();
		while (!check(TokenKind.Eof)) {
			if (braceDepth == 0 && (check(TokenKind.RightBrace) || isClassMemberStart(current())))
				return;
			switch kindOf(advance()) {
				case TokenKind.LeftBrace:
					braceDepth++;
				case TokenKind.RightBrace:
					if (braceDepth > 0)
						braceDepth--;
				default:
			}
		}
	}

	function isClassMemberStart(token:TokenId):Bool
		return switch kindOf(token) {
			case TokenKind.Function, TokenKind.Var, TokenKind.Public, TokenKind.Private, TokenKind.Static,
				TokenKind.Inline, TokenKind.Final, TokenKind.At,
				TokenKind.Identifier: true;
			default: false;
		};

	function parseFieldAccess():AstFieldAccess {
		var token = advance();
		return switch textOf(token) {
			case "null": NullAccess;
			case "default": DefaultAccess;
			case "never": NeverAccess;
			case "get": GetAccess;
			case "set": SetAccess;
			case "dynamic": DynamicAccess;
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
					'Unknown property access mode "${textOf(token)}"', spanOf(token)));
		};
	}

	/**
	 * Whether `internal` starts a declaration here: a modifier only before what declares something, so `internal` stays a name
	 * (a variable, a package) everywhere else.
	 */
	/** Whether the `final` here begins a class (`final class`, `final extern class`), not a module-level variable. */
	function isFinalClassModifier():Bool
		return check(TokenKind.Final) && switch peekKind(1) {
			case TokenKind.Class, TokenKind.Struct: true;
			case TokenKind.Identifier:
				var word = textOf(ahead(1));
				(word == "extern" || word == "abstract") && peekKind(2) == TokenKind.Class;
			default: false;
		};

	function isInternalModifier():Bool {
		if (kindOf(current()) != TokenKind.Identifier || textOf(current()) != "internal")
			return false;
		return switch peekKind(1) {
			case TokenKind.Class, TokenKind.Struct, TokenKind.Interface, TokenKind.Enum, TokenKind.Typedef,
				TokenKind.Function, TokenKind.Var, TokenKind.Final, TokenKind.Static, TokenKind.Inline:
				true;
			case TokenKind.Private:
				peekKind(2) == TokenKind.LeftParen;
			case TokenKind.Identifier:
				switch textOf(ahead(1)) {
					case "abstract", "extern", "override", "dynamic", "async", "unsafe": true;
					case _: false;
				}
			case _: false;
		};
	}

	/** A member's visibility from its modifiers: `public` or `private` (`isPublic`), or `internal`, never written together. */
	function writtenVisibility(isInternal:Bool, isPublic:Null<Bool>, span:SourceSpan):AstVisibility {
		if (isInternal && isPublic != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"internal cannot be combined with public or private", span));
		return isInternal ? AstVisibility.Internal : isPublic == null ? AstVisibility.Unwritten : isPublic
			? AstVisibility.Public : AstVisibility.Private;
	}

	function isDynamicModifier():Bool
		return kindOf(current()) == TokenKind.Identifier && textOf(current()) == "dynamic";

	/** Contextual `async` modifier before `function` or another method modifier. */
	function isAsyncModifier():Bool {
		if (kindOf(current()) != TokenKind.Identifier || textOf(current()) != "async")
			return false;
		return switch peekKind(1) {
			case TokenKind.Function | TokenKind.Public | TokenKind.Private | TokenKind.Static | TokenKind.Inline
				| TokenKind.Final: true;
			case TokenKind.Identifier:
				switch textOf(ahead(1)) {
					case "override", "internal", "dynamic", "extern", "unsafe": true;
					case _: false;
				}
			case _: false;
		};
	}

	/** Contextual `unsafe` modifier before `function` or another method modifier. */
	function isUnsafeModifier():Bool {
		if (kindOf(current()) != TokenKind.Identifier || textOf(current()) != "unsafe")
			return false;
		return switch peekKind(1) {
			case TokenKind.Function | TokenKind.Var | TokenKind.Public | TokenKind.Private | TokenKind.Static
				| TokenKind.Inline | TokenKind.Final: true;
			case TokenKind.Identifier:
				switch textOf(ahead(1)) {
					case "override", "internal", "dynamic", "extern", "async", "abstract": true;
					case _: false;
				}
			case _: false;
		};
	}

	/** Whether the current position starts a top-level function with any combination of `inline`, `async`, and `unsafe`. */
	function isTopLevelFunctionStart():Bool {
		var offset = 0;
		while (offset < 4) {
			var k = peekKind(offset);
			if (k == TokenKind.Function)
				return offset > 0;
			if (k == TokenKind.Inline) {
				offset++;
			} else if (k == TokenKind.Identifier) {
				var word = textOf(ahead(offset));
				if (word == "async" || word == "unsafe")
					offset++;
				else
					return false;
			} else {
				return false;
			}
		}
		return false;
	}

	static function rejectDynamicVariable(isDynamic:Bool, name:String, span:SourceSpan):Void {
		if (isDynamic)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"Invalid accessor 'dynamic' for variable " + name, span));
	}

	static function rejectAsyncVariable(isAsync:Bool, name:String, span:SourceSpan):Void {
		if (isAsync)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"Invalid modifier 'async' for variable " + name, span));
	}

	static function rejectUnsafeVariable(isUnsafe:Bool, name:String, span:SourceSpan):Void {
		if (isUnsafe)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				"Invalid modifier 'unsafe' for variable " + name, span));
	}

	function parseInterface(metadata:Array<compiler.syntax.Ast.AstMetadata>,
			visibility:AstVisibility = AstVisibility.Unwritten):AstInterface {
		var start = spanOf(consume(TokenKind.Interface)),
			name = textOf(consume(TokenKind.Identifier)),
			nameSpan = spanOf(previous()),
			typeConstraints:Array<AstTypeConstraint> = [],
			typeParameters = parseTypeParameters(typeConstraints),
			bases = [];
		if (match(TokenKind.Extends)) {
			bases.push(parseType());
			while (match(TokenKind.Comma))
				bases.push(parseType());
		}
		consume(TokenKind.LeftBrace);
		var previousRequiresBodies = enclosingTypeRequiresBodies;
		enclosingTypeRequiresBodies = true;
		defer enclosingTypeRequiresBodies = previousRequiresBodies;
		var methods:Array<AstFunction> = [], fields:Array<AstField> = [];
		while (!check(TokenKind.RightBrace)) {
			var methodMetadata = parseMetadata(),
				memberStart = spanOf(current()),
				isPublic:Null<Bool> = null,
				isStatic = false,
				isFinal = false,
				isDynamic = false,
				isAsync = false,
				isUnsafe = false,
				privateSetSpan:Null<SourceSpan> = null;
			while (check(TokenKind.Public) || check(TokenKind.Private) || check(TokenKind.Static)
				|| check(TokenKind.Inline) || check(TokenKind.Final) || isDynamicModifier() || isAsyncModifier()
				|| isUnsafeModifier()) {
				if (isDynamicModifier()) {
					isDynamic = true;
					advance();
				} else if (isAsyncModifier()) {
					isAsync = true;
					advance();
				} else if (isUnsafeModifier()) {
					isUnsafe = true;
					advance();
				} else if (isPrivateSetModifier()) {
					if (privateSetSpan != null)
						fail(current(), 'Duplicate "private(set)" modifier');
					privateSetSpan = parsePrivateSetModifier();
				} else if (check(TokenKind.Public) || check(TokenKind.Private)) {
					isPublic = kindOf(current()) == TokenKind.Public;
					advance();
				} else if (check(TokenKind.Static)) {
					isStatic = true;
					advance();
				} else if (check(TokenKind.Final)) {
					isFinal = true;
					advance();
				} else
					advance();
			}
			// A variable or property: what it may be is checked with the interface (`InterfaceProperties`), as Haxe does.
			if (check(TokenKind.Var) || isFinal) {
				var field = parseField(methodMetadata, writtenVisibility(false, isPublic, memberStart), isStatic, false,
					isFinal,
					null, memberStart, null, privateSetSpan, true);
				rejectDynamicVariable(isDynamic, field.name, memberStart);
				rejectAsyncVariable(isAsync, field.name, memberStart);
				rejectUnsafeVariable(isUnsafe, field.name, memberStart);
				fields.push(field);
				continue;
			}
			if (privateSetSpan != null)
				failAt(privateSetSpan, 'Modifier "private(set)" can only be used on var declarations');
			if (isUnitDeclarationStart())
				throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Unit declarations are only allowed inside abstract(Float) declarations', spanOf(current())));
			var methodStart = spanOf(consume(TokenKind.Function)),
				methodNameToken = consume(TokenKind.Identifier),
				methodName = textOf(methodNameToken),
				methodNameSpan = spanOf(methodNameToken);
			var typeConstraints:Array<AstTypeConstraint> = [],
				typeParameters = parseTypeParameters(typeConstraints);
			consume(TokenKind.LeftParen);
			var arguments:Array<AstArgument> = [];
			if (!check(TokenKind.RightParen))
				do {
					var metadata = parseArgumentMetadata(),
						rest = matchEllipsis(),
						optional = match(TokenKind.Question),
						nameToken = consume(TokenKind.Identifier),
						argumentName = textOf(nameToken);
					consume(TokenKind.Colon);
					var type = restType(rest, parseType()),
						span = spanOf(previous()),
						hasDefault = match(TokenKind.Assign),
						defaultStart = current(),
						defaultValue = hasDefault ? parseExpression() : null;
					arguments.push({
						name: argumentName,
						type: type,
						span: span,
						nameSpan: spanOf(nameToken),
						optional: optional,
						defaultValue: defaultValue,
						defaultValueSpan: hasDefault ? spanBetween(defaultStart, previous()) : null,
						metadata: metadata,
						escapesByDefault: escapingByDefault ? true : null
					});
				} while (match(TokenKind.Comma));
			rejectEarlyRest(arguments);
			consume(TokenKind.RightParen);
			var result = match(TokenKind.Colon) ? parseType() : failType("Interface methods require a return type"),
				body:AstBody = AstBody.empty(),
				isDefault = !check(TokenKind.Semicolon),
				end:SourceSpan;
			// A body makes the method a default (`InterfaceDefaults`), which an implementing class may override.
			if (isDefault) {
				if (skipBodies && skipAllBodies && !recovering && check(TokenKind.LeftBrace)) {
					end = skipBracedBody();
					body = AstBody.empty();
					skippedAnyBody = true;
				} else {
					var outer = enterLambdaMember(methodName);
					try {
						var parsed = parseBodyColumnar();
						body = parsed.body;
						end = parsed.end;
					} catch (error:CompileError) {
						leaveLambdaMember(outer);
						throw error;
					}
					leaveLambdaMember(outer);
					checkLocalsBody(arguments, body);
				}
				if (isDynamic)
					throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
						'Interface method "$methodName" is dynamic and cannot have a default body',
						methodStart.merge(end)));
			} else
				end = spanOf(consume(TokenKind.Semicolon));
			if (isStatic)
				throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					"You can only declare static fields in extern interfaces",
					memberStart.merge(end)));
			methods.push({
				name: methodName,
				nameSpan: methodNameSpan,
				isStatic: false,
				isDynamic: isDynamic ? true : null,
				visibility: writtenVisibility(false, isPublic, memberStart),
				isExtern: false,
				isInline: false,
				isAsync: isAsync ? true : null,
				isUnsafe: (isUnsafe || hasMetadataNamed(methodMetadata, "unsafe")) ? true : null,
				metadata: methodMetadata,
				typeParameters: typeParameters,
				typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
				arguments: arguments,
				result: result,
				body: body,
				isDefault: isDefault ? true : null,
				span: methodStart.merge(end)
			});
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		return {
			name: name,
			nameSpan: nameSpan,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints.length == 0 ? NO_CONSTRAINTS : typeConstraints,
			bases: bases,
			documentationMetadata: metadata,
			visibility: visibility,
			fields: fields,
			methods: methods,
			span: start.merge(end)
		};
	}

	/** What `entry` on a statement or expression changes about checking it, or null for metadata the typer ignores there. */
	static function scopeMetadata(entry:compiler.syntax.Ast.AstMetadata):Null<compiler.syntax.Ast.ScopeMetadata>
		return switch entry.name {
			case "privateAccess": PrivateAccess;
			case "nullSafety" if (entry.arguments.length == 1
				&& entry.arguments[0].match(Variable("Off", _))): NullSafetyOff;
			// Stage0 bootstrap bridge for self-hosted `src/` and `stdlib/` files.
			case "unsafe": Unsafe;
			default: null;
		};

	/** `scopeMetadata`, and what `entry` says of the locals a `var` or `final` statement declares. */
	static function declarationMetadata(entry:compiler.syntax.Ast.AstMetadata):Null<compiler.syntax.Ast.ScopeMetadata>
		return entry.name == AstPredicates.BORROWED_METADATA ? Borrowed : scopeMetadata(entry);

	function parseStatement():AstStmtId {
		var b = activeBuilder;
		if (check(TokenKind.At)) {
			var metadata = parseMetadata(), statement = parseStatement();
			for (entry in metadata) {
				var scoped = scopeMetadata(entry);
				if (scoped != null)
					statement = b.emitAnnotatedStmt(scoped, statement, entry.span.merge(b.stmtSpanAt(statement)));
			}
			return statement;
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "scoped" && peekKind(1) == TokenKind.Var) {
			var start = spanOf(advance());
			consume(TokenKind.Var);
			var nameToken = consume(TokenKind.Identifier), name = textOf(nameToken);
			var type = match(TokenKind.Colon) ? parseType() : null;
			consume(TokenKind.Assign);
			var initializer = parseAnchoredExpr(name + "=");
			return b.emitScopedDeclaration(name, type, initializer, start.merge(expressionEndCol(initializer)),
				spanOf(nameToken));
		}
		var localFnStart = spanOf(current()),
			inlined = false,
			isAsync = false;
		if (check(TokenKind.Inline) && (peekKind(1) == TokenKind.Function
			|| (peekKind(1) == TokenKind.Identifier && textOf(ahead(1)) == "async"
			&& peekKind(2) == TokenKind.Function))) {
			inlined = true;
			advance();
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "async" && (peekKind(1) == TokenKind.Function
			|| (!inlined && peekKind(1) == TokenKind.Inline && peekKind(2) == TokenKind.Function))) {
			isAsync = true;
			advance();
			if (!inlined && check(TokenKind.Inline) && peekKind(1) == TokenKind.Function) {
				inlined = true;
				advance();
			}
		}
		if (match(TokenKind.Function)) {
			var start = (inlined || isAsync) ? localFnStart : spanOf(previous()),
				nameToken = consume(TokenKind.Identifier),
				name = textOf(nameToken),
				constraints:Array<AstTypeConstraint> = [],
				parameters = parseTypeParameters(constraints);
			lambdaPath.push(name);
			var identity = openLambda();
			lambdaPaths[lambdaPaths.length - 1].pop();
			consume(TokenKind.LeftParen);
			var arguments:Array<AstBodyArgument> = [],
				argTypesForSig:Array<AstArgument> = [];
			if (!check(TokenKind.RightParen))
				do {
					var metadata = parseArgumentMetadata(),
						rest = matchEllipsis(),
						optional = match(TokenKind.Question),
						argument = consume(TokenKind.Identifier),
						type = restType(rest, match(TokenKind.Colon) ? parseType() : InferredType),
						defaultValue:AstExprId = match(TokenKind.Assign) ? parseExpr() : AstExprId.NONE,
						argSpan = spanBetween(argument, previous()),
						argNameSpan = spanOf(argument),
						esc:Null<Bool> = escapingByDefault ? true : null;
					arguments.push(new AstBodyArgument(b.internString(textOf(argument)), b.internType(type),
						b.pushExtraSpan(argSpan), b.pushExtraSpan(argNameSpan), optional, defaultValue, -1, null,
						metadata, AstBodyBuilder.encodeOptBool(esc)));
					argTypesForSig.push({
						name: textOf(argument),
						type: type,
						span: argSpan,
						nameSpan: argNameSpan,
						optional: optional,
						defaultValue: defaultValue == AstExprId.NONE ? null : EmptyExpression(argSpan),
						metadata: metadata,
						escapesByDefault: esc
					});
				} while (match(TokenKind.Comma));
			rejectEarlyRest(argTypesForSig);
			consume(TokenKind.RightParen);
			var result = match(TokenKind.Colon) ? parseType() : null,
				bodyCount = parseStatementOrBlock(),
				bodyStart = lastSliceStart,
				end = statementEndCol(bodyStart, bodyCount),
				span = start.merge(end),
				declared = result == null ? null : localFunctionType(argTypesForSig, result);
			closeLambda();
			var lamId = b.emitLambda(arguments, bodyStart, bodyCount, identity, span, inlined, true,
				parameters.length == 0 ? null : {parameters: parameters, constraints: constraints},
				isAsync ? true : null);
			return b.emitVarDeclaration(name, declared, lamId, span, spanOf(nameToken));
		}
		if (match(TokenKind.Defer)) {
			var start = spanOf(previous());
			var bodyCount = parseStatementOrBlock(), bodyStart = lastSliceStart;
			return b.emitDefer(bodyStart, bodyCount, start.merge(statementEndCol(bodyStart, bodyCount)));
		}
		if (match(TokenKind.Break)) {
			var start = spanOf(previous());
			return b.emitBreak(spanTo(start, consume(TokenKind.Semicolon)));
		}
		if (match(TokenKind.Continue)) {
			var start = spanOf(previous());
			return b.emitContinue(spanTo(start, consume(TokenKind.Semicolon)));
		}
		if (match(TokenKind.Var)) {
			var start = spanOf(previous());
			var nameToken = consume(TokenKind.Identifier), name = textOf(nameToken);
			var type = match(TokenKind.Colon) ? parseType() : null;
			consume(TokenKind.Assign);
			var initializer = parseAnchoredExpr(name + "=");
			var end = expressionEndCol(initializer);
			return b.emitVarDeclaration(name, type, initializer, start.merge(end), spanOf(nameToken));
		}
		if (match(TokenKind.Return)) {
			var start = spanOf(previous());
			if (check(TokenKind.Semicolon))
				return b.emitReturnVoid(spanTo(start, consume(TokenKind.Semicolon)));
			var expression = parseAnchoredExpr("return");
			var end = expressionEndCol(expression);
			return b.emitReturn(expression, start.merge(end));
		}
		if (match(TokenKind.Throw)) {
			var start = spanOf(previous()),
				expression = parseExpr(),
				end = expressionEndCol(expression);
			return b.emitThrow(expression, start.merge(end));
		}
		if (check(TokenKind.Try) && startsTryCatch()) {
			var start = spanOf(advance()),
				tryCount = parseTryBody(),
				tryStart = lastSliceStart,
				catches:Array<AstBodyCatch> = [],
				end = spanOf(previous());
			do {
				var catchStart = spanOf(consume(TokenKind.Catch));
				consume(TokenKind.LeftParen);
				var catchToken = consume(TokenKind.Identifier), catchName = textOf(catchToken);
				// As in Haxe 4.2, `catch (e)` with no type catches Exception, which catches every thrown value.
				var catchType = match(TokenKind.Colon) ? parseType() : NamedType(StdlibNames.EXCEPTION);
				consume(TokenKind.RightParen);
				var catchCount = parseTryBody(), catchStartPool = lastSliceStart;
				end = statementEndCol(catchStartPool, catchCount);
				catches.push(new AstBodyCatch(b.internString(catchName), b.pushExtraSpan(spanOf(catchToken)),
					b.internType(catchType), catchStartPool, catchCount, b.pushExtraSpan(catchStart.merge(end))));
			} while (check(TokenKind.Catch));
			return b.emitTry(tryStart, tryCount, catches, start.merge(end));
		}
		if (match(TokenKind.Switch)) {
			var start = spanOf(previous());
			var prevAllowBraceInit = allowBraceInit;
			allowBraceInit = false;
			var expression = try parseExpr() catch (error:CompileError) {
				allowBraceInit = prevAllowBraceInit;
				throw error;
			};
			allowBraceInit = prevAllowBraceInit;
			consume(TokenKind.LeftBrace);
			var cases:Array<AstBodySwitchCase> = [];
			while (match(TokenKind.Case)) {
				var caseStart = spanOf(previous()),
					valCount = parseCasePatterns(),
					valStart = lastSliceStart;
				var guard = parseSwitchGuard();
				consume(TokenKind.Colon);
				var cMark = stmtStack.length;
				while (!check(TokenKind.RightBrace) && !check(TokenKind.Case) && !check(TokenKind.Default)
					&& !check(TokenKind.Eof)) {
					var statementStart = position;
					parseStatements();
					if (recovering && position == statementStart)
						fail(current(), 'Unexpected ${describeToken(current())}');
				}
				var cCount = stmtStack.length - cMark;
				var cStart = b.pushPoolStmts(stmtStack, cMark);
				var caseEnd = cCount == 0 ? b.exprSpanAt(b.poolAt(valStart + valCount - 1))
					: b.stmtSpanAt(b.poolAt(cStart + cCount - 1));
				cases.push(new AstBodySwitchCase(valStart, valCount, guard, cStart, cCount,
					b.pushExtraSpan(caseStart.merge(caseEnd))));
			}
			var defMark = stmtStack.length, hasDefault = match(TokenKind.Default);
			if (hasDefault) {
				consume(TokenKind.Colon);
				while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
					var statementStart = position;
					parseStatements();
					if (recovering && position == statementStart)
						fail(current(), 'Unexpected ${describeToken(current())}');
				}
			}
			var defCount = stmtStack.length - defMark;
			var defStart = b.pushPoolStmts(stmtStack, defMark);
			var end = spanOf(consume(TokenKind.RightBrace));
			if (match(TokenKind.Semicolon))
				end = spanOf(previous());
			return b.emitSwitch(expression, cases, defStart, defCount, hasDefault, start.merge(end));
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
			var saved = position,
				savedLambdas = lambdaMark(),
				savedMark = b.pushMark(),
				start = spanOf(advance()),
				sCount = parseStatementOrBlock(),
				sStart = lastSliceStart,
				span = spanTo(start, previous());
			if (!check(TokenKind.Dot) && !check(TokenKind.QuestionDot) && !check(TokenKind.LeftBracket)
				&& !check(TokenKind.LeftParen)) {
				b.dropMark(savedMark);
				match(TokenKind.Semicolon);
				var inner = b.emitIf(b.emitBoolLiteral(true, start), sStart, sCount, 0, 0, span);
				return b.emitAnnotatedStmt(Unsafe, inner, span);
			}
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedMark);
		}
		if (check(TokenKind.Identifier) || check(TokenKind.This)) {
			var saved = position,
				savedLambdas = lambdaMark(),
				savedMark = b.pushMark(),
				target = parseOr();
			var nextKind = kindOf(current());
			if (nextKind == TokenKind.Semicolon) {
				advance();
				b.dropMark(savedMark);
				var end = spanOf(previous());
				return b.emitExpressionStmt(target, b.exprSpanAt(target).merge(end));
			}
			if (nextKind == TokenKind.Increment || nextKind == TokenKind.Decrement) {
				advance();
				b.dropMark(savedMark);
				var delta = nextKind == TokenKind.Increment ? 1 : -1,
					end = spanOf(consume(TokenKind.Semicolon));
				return switch b.exprKindAt(target) {
					case KVariable:
						b.emitIncrement(b.stringAt(b.exprArg0At(target)), delta, b.exprSpanAt(target).merge(end));
					default: throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
						"Increment target must be a variable", b.exprSpanAt(target)));
				};
			}
			var assignmentKind = switch nextKind {
				case Assign:
					advance();
					0;
				case PlusAssign:
					advance();
					1;
				case MinusAssign:
					advance();
					2;
				case StarAssign:
					advance();
					3;
				case SlashAssign:
					advance();
					4;
				case PercentAssign:
					advance();
					5;
				case AndAssign:
					advance();
					6;
				case OrAssign:
					advance();
					7;
				case XorAssign:
					advance();
					8;
				case TokenKind.Less | TokenKind.Greater:
					var shiftKind = shiftAssignmentKind();
					if (shiftKind > 0) {
						advance();
						advance();
						if (shiftKind == 10 || shiftKind == 11)
							advance();
						if (shiftKind == 11)
							advance();
					}
					shiftKind;
				default: -1;
			};
			if (assignmentKind >= 0) {
				b.dropMark(savedMark);
				var value = parseAnchoredExpr(assignedStep(target)), end = expressionEndCol(value);
				var span = b.exprSpanAt(target).merge(end);
				var bindings:Null<Array<AstStmtId>> = null;
				if (assignmentKind != 0) {
					bindings = [];
					target = stableTarget(target, bindings);
				}
				var operationSpan = b.exprSpanAt(target).merge(b.exprSpanAt(value)),
					assigned:AstExprId = switch assignmentKind {
						case 0: value;
						case 1: b.emitBinary(KAdd, target, value, operationSpan);
						case 2: b.emitBinary(KSub, target, value, operationSpan);
						case 3: b.emitBinary(KMul, target, value, operationSpan);
						case 4: b.emitBinary(KDiv, target, value, operationSpan);
						case 5: b.emitBinary(KMod, target, value, operationSpan);
						case 6: b.emitBinary(KBitAnd, target, value, operationSpan);
						case 7: b.emitBinary(KBitOr, target, value, operationSpan);
						case 9: b.emitBinary(KShiftLeft, target, value, operationSpan);
						case 10: b.emitBinary(KShiftRight, target, value, operationSpan);
						case 11: b.emitBinary(KUnsignedShiftRight, target, value, operationSpan);
						default: b.emitBinary(KBitXor, target, value, operationSpan);
					},
						targetSpan = b.exprSpanAt(target),
						assignment:AstStmtId = switch b.exprKindAt(target) {
					case KVariable: b.emitAssignment(b.stringAt(b.exprArg0At(target)), assigned,
						targetSpan.merge(end), assignmentKind != 0);
					case KIndex: b.emitIndexAssignment(b.exprArg0At(target), b.exprArg1At(target), assigned,
						targetSpan.merge(end));
					case KMember: b.emitFieldAssignment(b.exprArg0At(target), b.stringAt(b.exprArg1At(target)),
						assigned, targetSpan.merge(end));
					default:
						throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR,
							"Assignment target must be a variable, field, or array element", targetSpan));
				};
				if (bindings == null || bindings.length == 0)
					return assignment;
				bindings.push(assignment);
				var bCount = bindings.length;
				var bStart = b.pushPoolStmts(bindings, 0);
				return b.emitExpressionStmt(b.emitBlockExpression(bStart, bCount, b.emitIntLiteral(0, span), span),
					span);
			}
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedMark);
		}
		if (check(TokenKind.LeftBrace)
			&& !((peekKind(1) == TokenKind.Identifier || peekKind(1) == TokenKind.StringLiteral)
			&& peekKind(2) == TokenKind.Colon)) {
			var start = spanOf(current()),
				sCount = parseStatementOrBlock(),
				sStart = lastSliceStart,
				span = spanTo(start, previous());
			match(TokenKind.Semicolon);
			return b.emitIf(b.emitBoolLiteral(true, start), sStart, sCount, 0, 0, span);
		}
		if (match(TokenKind.If)) {
			var start = spanOf(previous());
			consume(TokenKind.LeftParen);
			var patternCond = hasTopLevelPatternIs() ? parsePatternIsCondition() : null;
			var condition = patternCond == null ? parseExpr() : AstExprId.NONE;
			consume(TokenKind.RightParen);
			var thenCount = parseStatementOrBlock(), thenStart = lastSliceStart;
			var hasElse = match(TokenKind.Else),
				elseCount = hasElse ? parseStatementOrBlock() : 0,
				elseStart = hasElse ? lastSliceStart : 0;
			var end = hasElse ? statementEndCol(elseStart, elseCount) : statementEndCol(thenStart, thenCount);
			if (patternCond != null) {
				var caseEnd = thenCount == 0 ? patternCond.end : statementEndCol(thenStart, thenCount);
				var switchCase = new AstBodySwitchCase(patternCond.patStart, patternCond.patCount, AstExprId.NONE,
					thenStart, thenCount, b.pushExtraSpan(start.merge(caseEnd)));
				return b.emitSwitch(patternCond.subject, [switchCase], elseStart, elseCount, true, start.merge(end));
			}
			return b.emitIf(condition, thenStart, thenCount, elseStart, elseCount, start.merge(end));
		}
		if (check(TokenKind.While) || check(TokenKind.For))
			return parseLoop(parseStatementOrBlock);
		if (match(TokenKind.Do)) {
			var start = spanOf(previous()), bodyCount = parseDoWhileBody(), bodyStart = lastSliceStart;
			consume(TokenKind.While);
			consume(TokenKind.LeftParen);
			var condition = parseExpr();
			consume(TokenKind.RightParen);
			var end = spanOf(consume(TokenKind.Semicolon));
			return b.emitDoWhile(bodyStart, bodyCount, condition, start.merge(end));
		}
		var expression = parseExpr(), end = expressionEndCol(expression);
		return b.emitExpressionStmt(expression, b.exprSpanAt(expression).merge(end));
	}

	/** A `while` or `for` loop at the current token, its body parsed by `body`. */
	function parseLoop(body:() -> Int):AstStmtId {
		var b = activeBuilder;
		var isWhile = check(TokenKind.While), start = spanOf(advance());
		if (isWhile) {
			consume(TokenKind.LeftParen);
			var patternCond = hasTopLevelPatternIs() ? parsePatternIsCondition() : null;
			var condition = patternCond == null ? parseExpr() : AstExprId.NONE;
			consume(TokenKind.RightParen);
			var sCount = body(), sStart = lastSliceStart;
			var end = statementEndCol(sStart, sCount);
			if (patternCond != null) {
				var caseEnd = sCount == 0 ? patternCond.end : end;
				var switchCase = new AstBodySwitchCase(patternCond.patStart, patternCond.patCount, AstExprId.NONE,
					sStart, sCount, b.pushExtraSpan(start.merge(caseEnd)));
				var breakStart = b.pushPool1(b.emitBreak(start));
				var switchStmt = b.emitSwitch(patternCond.subject, [switchCase], breakStart, 1, true, start.merge(end));
				var whileBodyStart = b.pushPool1(switchStmt);
				return b.emitWhile(b.emitBoolLiteral(true, start), whileBodyStart, 1, start.merge(end));
			}
			return b.emitWhile(condition, sStart, sCount, start.merge(end));
		}
		{
			consume(TokenKind.LeftParen);
			match(TokenKind.Var);
			var keyToken = consume(TokenKind.Identifier),
				name = textOf(keyToken),
				valueName = null,
				valueSpan:Null<SourceSpan> = null;
			if (match(TokenKind.Assign)) {
				consume(TokenKind.Greater);
				var valueToken = consume(TokenKind.Identifier);
				valueName = textOf(valueToken);
				valueSpan = spanOf(valueToken);
			}
			var inSpan = spanOf(consume(TokenKind.In)), rangeStart = parseOr();
			if (match(TokenKind.DotDotEquals)) {
				var opSpan = spanOf(previous());
				if (valueName != null)
					fail(previous(), "Inclusive range '..=' cannot be used with key => value iteration");
				var rangeEnd = parseOr();
				consume(TokenKind.RightParen);
				var sCount = body(), sStart = lastSliceStart;
				return emitInclusiveForLoop(name, spanOf(keyToken), inSpan, opSpan, rangeStart, rangeEnd,
					sStart, sCount, start.merge(statementEndCol(sStart, sCount)));
			}
			var iterable = parseExprFromOr(rangeStart);
			consume(TokenKind.RightParen);
			var sCount = body(), sStart = lastSliceStart;
			return b.emitForIn(name, valueName, iterable, sStart, sCount,
				start.merge(statementEndCol(sStart, sCount)), spanOf(keyToken), valueSpan);
		}
	}

	/**
	 * Lowers `for (name in rangeStart..=rangeEnd) body` to a zero-allocation, `Int.MAX`-safe loop that also handles
	 * `break` and `continue` cleanly:
	 * ```haxe
	 * {
	 *     var __cur:Int = rangeStart;
	 *     var __end:Int = rangeEnd;
	 *     var __done:Bool = __cur > __end;
	 *     while (!__done) {
	 *         var name:Int = __cur;
	 *         if (__cur == __end) __done = true else __cur++;
	 *         body...
	 *     }
	 * }
	 * ```
	 * `__cur` is declared at `in` (`inSpan`) and `__end` at `..=` (`opSpan`), as a bound may start with a declaration of its own.
	 */
	function emitInclusiveForLoop(name:String, nameSpan:SourceSpan, inSpan:SourceSpan, opSpan:SourceSpan,
			rangeStart:AstExprId, rangeEnd:AstExprId, bodyStart:Int, bodyCount:Int, span:SourceSpan):AstStmtId {
		var b = activeBuilder;
		var startSpan = b.exprSpanAt(rangeStart),
			endSpan = b.exprSpanAt(rangeEnd),
			curName = temporaryName("range-cur"),
			endName = temporaryName("range-end"),
			doneName = temporaryName("range-done");
		var curDecl = b.emitVarDeclaration(curName, AstType.IntType, rangeStart, startSpan, inSpan),
			endDecl = b.emitVarDeclaration(endName, AstType.IntType, rangeEnd, endSpan, opSpan),
			doneInit = b.emitBinary(KGreater, b.emitVariable(curName, startSpan), b.emitVariable(endName, endSpan),
				startSpan.merge(endSpan)),
			doneDecl = b.emitVarDeclaration(doneName, AstType.BoolType, doneInit, span, span);
		var setDone = b.emitAssignment(doneName, b.emitBoolLiteral(true, endSpan), endSpan),
			incCur = b.emitIncrement(curName, 1, startSpan),
			stepIf = b.emitIf(b.emitBinary(KEqual, b.emitVariable(curName, startSpan),
				b.emitVariable(endName, endSpan), startSpan.merge(endSpan)), b.pushPool1(setDone), 1,
				b.pushPool1(incCur), 1, span);
		var prefixCount = name == "_" ? 1 : 2,
			whileBodyCount = prefixCount + bodyCount,
			whileBodyStart = b.reservePool(whileBodyCount),
			offset = 0;
		if (name != "_")
			b.setPool(whileBodyStart + offset++,
				b.emitVarDeclaration(name, AstType.IntType, b.emitVariable(curName, nameSpan), nameSpan, nameSpan));
		b.setPool(whileBodyStart + offset++, stepIf);
		for (i in 0...bodyCount)
			b.setPool(whileBodyStart + offset + i, b.poolAt(bodyStart + i));
		var loop = b.emitWhile(b.emitUnary(KNot, b.emitVariable(doneName, span), span), whileBodyStart,
			whileBodyCount, span);
		var outerStart = b.reservePool(4);
		b.setPool(outerStart, curDecl);
		b.setPool(outerStart + 1, endDecl);
		b.setPool(outerStart + 2, doneDecl);
		b.setPool(outerStart + 3, loop);
		return b.emitIf(b.emitBoolLiteral(true, span), outerStart, 4, 0, 0, span);
	}

	function parseVoidLoop():AstStmtId {
		var b = activeBuilder;
		if (!match(TokenKind.Do))
			return parseLoop(parseVoidBody);
		var start = spanOf(previous()), bodyCount = parseVoidBody(), bodyStart = lastSliceStart;
		consume(TokenKind.While);
		consume(TokenKind.LeftParen);
		var condition = parseExpr();
		return b.emitDoWhile(bodyStart, bodyCount, condition, start.merge(spanOf(consume(TokenKind.RightParen))));
	}

	function parseVoidBody():Int {
		var b = activeBuilder;
		if (check(TokenKind.LeftBrace))
			return parseStatementOrBlock();
		if (check(TokenKind.For) || check(TokenKind.While) || check(TokenKind.Do)) {
			lastSliceStart = b.pushPool1(parseVoidLoop());
			return 1;
		}
		if (check(TokenKind.If) && !ifHasElseAhead()) {
			lastSliceStart = b.pushPool1(parseVoidIf());
			return 1;
		}
		var value = parseExpr();
		lastSliceStart = b.pushPool1(b.emitExpressionStmt(value, b.exprSpanAt(value)));
		return 1;
	}

	function parseTryBody():Int {
		if (check(TokenKind.LeftBrace))
			return parseStatementOrBlock();
		var b = activeBuilder;
		tryBodyDepth++;
		var mark = stmtStack.length;
		try {
			parseStatements();
			tryBodyDepth--;
			var count = stmtStack.length - mark;
			lastSliceStart = b.pushPoolStmts(stmtStack, mark);
			return count;
		} catch (error:CompileError) {
			stmtStack.truncate(mark);
			tryBodyDepth--;
			throw error;
		}
	}

	function parseDoWhileBody():Int {
		if (check(TokenKind.LeftBrace))
			return parseStatementOrBlock();
		var b = activeBuilder;
		var expression = parseExpr();
		match(TokenKind.Semicolon);
		lastSliceStart = b.pushPool1(b.emitExpressionStmt(expression, b.exprSpanAt(expression)));
		return 1;
	}

	/** The function type a local function or a lambda with a declared result exposes: its parameters' types and flags. */
	static function localFunctionType(arguments:Array<AstArgument>, result:AstType):AstType
		return FunctionType([for (argument in arguments) localParameterType(argument)], result,
			ArgumentFlags.ofArguments(arguments));

	/** The parameter type a local function exposes: nullable by Haxe's rule (`AstPredicates.isNullableArgument`), as for declared functions. */
	public static function localParameterType(argument:AstArgument):AstType {
		if (!AstPredicates.isNullableArgument(argument))
			return argument.type;
		return switch argument.type {
			case InferredType, NullableType(_): argument.type;
			default: NullableType(argument.type);
		};
	}

	function parseAnonymousFunctionBody():Int {
		var b = activeBuilder;
		if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
			var start = spanOf(advance()),
				count = parseStatementOrBlock(),
				bodyStart = lastSliceStart,
				span = spanTo(start, previous()),
				inner = b.emitIf(b.emitBoolLiteral(true, start), bodyStart, count, 0, 0, span);
			lastSliceStart = b.pushPool1(b.emitAnnotatedStmt(Unsafe, inner, span));
			return 1;
		}
		if (check(TokenKind.LeftBrace))
			return parseStatementOrBlock();
		if (check(TokenKind.For) || check(TokenKind.While) || check(TokenKind.Do)) {
			lastSliceStart = b.pushPool1(parseVoidLoop());
			return 1;
		}
		if (check(TokenKind.If) && !ifHasElseAhead()) {
			lastSliceStart = b.pushPool1(parseVoidIf());
			return 1;
		}
		var start = spanOf(current());
		match(TokenKind.Return);
		var value = parseExpr();
		return expressionBody(value, start.merge(b.exprSpanAt(value)));
	}

	function expressionBody(value:AstExprId, span:SourceSpan):Int {
		var b = activeBuilder;
		if (b.exprKindAt(value) == KAssignmentValue) {
			var storeId:AstStmtId = b.exprArg0At(value);
			if (b.stmtKindAt(storeId) == SAssignment && b.stringAt(b.stmtArg0At(storeId)) == "_") {
				lastSliceStart = b.pushPool1(b.emitAssignment("_", b.stmtArg1At(storeId), b.stmtSpanAt(storeId)));
				return 1;
			}
		}
		lastSliceStart = b.pushPool1(b.emitReturn(value, span));
		return 1;
	}

	function parseArrowFunctionBody():Int {
		var b = activeBuilder;
		if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
			var saved = position,
				savedLambdas = lambdaMark(),
				savedMark = b.pushMark(),
				savedStmtLen = stmtStack.length,
				savedExprLen = exprStack.length;
			var parsedExpr:AstExprId = AstExprId.NONE;
			try {
				parsedExpr = parseExpr();
			} catch (_:CompileError) {}
			if (parsedExpr != AstExprId.NONE) {
				b.dropMark(savedMark);
				return expressionBody(parsedExpr, b.exprSpanAt(parsedExpr));
			}
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedMark);
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			var start = spanOf(advance()),
				count = parseStatementOrBlock(),
				bodyStart = lastSliceStart,
				span = spanTo(start, previous());
			returnArrowValue(bodyStart, count);
			var inner = b.emitIf(b.emitBoolLiteral(true, start), bodyStart, count, 0, 0, span);
			lastSliceStart = b.pushPool1(b.emitAnnotatedStmt(Unsafe, inner, span));
			return 1;
		}
		if (check(TokenKind.LeftBrace) && !startsObjectLiteralFields()) {
			var count = parseStatementOrBlock(), start = lastSliceStart;
			returnArrowValue(start, count);
			lastSliceStart = start;
			return count;
		}
		if (check(TokenKind.For) || check(TokenKind.While) || check(TokenKind.Do)) {
			lastSliceStart = b.pushPool1(parseVoidLoop());
			return 1;
		}
		if (check(TokenKind.If) && !ifHasElseAhead()) {
			lastSliceStart = b.pushPool1(parseVoidIf());
			return 1;
		}
		var value = parseExpr();
		return expressionBody(value, b.exprSpanAt(value));
	}

	function startsObjectLiteralFields():Bool
		return (peekKind(1) == TokenKind.Identifier || peekKind(1) == TokenKind.StringLiteral)
			&& peekKind(2) == TokenKind.Colon;

	function startsObjectInitializerFields():Bool
		return startsObjectInitializerFieldsAt(0);

	function startsObjectInitializerFieldsAt(offset:Int):Bool {
		var first = peekKind(offset + 1);
		if (first == TokenKind.RightBrace)
			return true;
		if (first != TokenKind.Identifier)
			return false;
		return switch peekKind(offset + 2) {
			case TokenKind.Assign, TokenKind.Comma, TokenKind.RightBrace: true;
			default: false;
		};
	}

	static function isTypeIdentifier(name:String):Bool {
		var dot = name.findLast(".");
		var start = dot == null ? name.startIndex() : name.indexAfter(dot);
		if (start.equals(name.endIndex()))
			return false;
		var first = name.codePointAt(start);
		return first >= "A".code && first <= "Z".code;
	}

	function parseObjectInitializerFields(constructed:AstExprId, start:SourceSpan):AstExprId {
		var b = activeBuilder;
		consume(TokenKind.LeftBrace);
		var prevAllowBraceInit = allowBraceInit;
		allowBraceInit = true;
		var fieldNames:Array<Int> = [], fieldVals:Array<AstExprId> = [], fieldSpans:Array<Int> = [];
		try {
			if (!check(TokenKind.RightBrace)) {
				while (true) {
					var name = consume(TokenKind.Identifier), fieldName = textOf(name);
					var value:AstExprId;
					if (match(TokenKind.Assign)) {
						value = parseAnchoredExpr("{" + fieldName + "}");
					} else if (check(TokenKind.Comma) || check(TokenKind.RightBrace)) {
						value = b.emitVariable(fieldName, spanOf(name), AstReference.BARE);
					} else {
						consume(TokenKind.Assign);
						value = parseAnchoredExpr("{" + fieldName + "}");
					}
					fieldNames.push(b.internString(fieldName));
					fieldVals.push(value);
					fieldSpans.push(b.pushExtraSpan(spanOf(name).merge(b.exprSpanAt(value))));
					if (!match(TokenKind.Comma) || check(TokenKind.RightBrace))
						break;
				}
			}
		} catch (error:CompileError) {
			allowBraceInit = prevAllowBraceInit;
			throw error;
		}
		allowBraceInit = prevAllowBraceInit;
		var braceEnd = spanOf(consume(TokenKind.RightBrace));
		var fCount = fieldNames.length;
		var fStart = b.reservePool(fCount * 3);
		for (i in 0...fCount) {
			b.setPool(fStart + i * 3, fieldNames[i]);
			b.setPool(fStart + i * 3 + 1, fieldVals[i]);
			b.setPool(fStart + i * 3 + 2, fieldSpans[i]);
		}
		return b.emitObjectInitializer(constructed, fStart, fCount, start.merge(braceEnd));
	}

	function startsEnumPatternAt(offset:Int):Bool {
		if (!isNameToken(peekKind(offset)))
			return false;
		var i = offset + 1;
		while (peekKind(i) == TokenKind.Dot && isNameToken(peekKind(i + 1)))
			i += 2;
		return peekKind(i) == TokenKind.LeftParen;
	}

	function hasTopLevelPatternIs():Bool {
		var offset = 0, depth = 0;
		while (position + offset < tokens.length) {
			switch kindAt(position + offset) {
				case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace:
					depth++;
				case TokenKind.RightParen:
					if (depth == 0)
						return false;
					depth--;
				case TokenKind.RightBracket, TokenKind.RightBrace:
					if (depth > 0)
						depth--;
				case TokenKind.Identifier:
					if (depth == 0 && textOf(ahead(offset)) == "is" && startsEnumPatternAt(offset + 1))
						return true;
				default:
			}
			offset++;
		}
		return false;
	}

	function parsePatternIsCondition():{subject:AstExprId, patStart:Int, patCount:Int, end:SourceSpan} {
		var b = activeBuilder;
		var subject = parseBitOr();
		if (!check(TokenKind.Identifier) || textOf(current()) != "is")
			fail(current(), 'Pattern-matching "is" must be the top-level condition of "if" or "while"');
		advance();
		var mark = exprStack.length;
		patternDepth++;
		try {
			expandPatternAlternativesCol(b, parseExpr(), exprStack);
			patternDepth--;
		} catch (error:CompileError) {
			patternDepth--;
			exprStack.truncate(mark);
			throw error;
		}
		var patCount = exprStack.length - mark;
		var patStart = b.pushPoolExprs(exprStack, mark);
		return {subject: subject, patStart: patStart, patCount: patCount, end: spanOf(previous())};
	}

	function parseVoidIf():AstStmtId {
		var b = activeBuilder;
		var start = spanOf(advance());
		consume(TokenKind.LeftParen);
		var patternCond = hasTopLevelPatternIs() ? parsePatternIsCondition() : null;
		var condition = patternCond == null ? parseExpr() : AstExprId.NONE;
		consume(TokenKind.RightParen);
		var thenCount = parseVoidBody(), thenStart = lastSliceStart;
		var end = statementEndCol(thenStart, thenCount);
		if (patternCond != null) {
			var caseEnd = thenCount == 0 ? patternCond.end : end;
			var switchCase = new AstBodySwitchCase(patternCond.patStart, patternCond.patCount, AstExprId.NONE,
				thenStart, thenCount, b.pushExtraSpan(start.merge(caseEnd)));
			return b.emitSwitch(patternCond.subject, [switchCase], 0, 0, true, start.merge(end));
		}
		return b.emitIf(condition, thenStart, thenCount, 0, 0, start.merge(end));
	}

	/**
	 * Whether the `if` at the current token has an `else`: past its condition, an `else` at the depth the `if` is at, not taken by
	 * an `if` nested in its branch, before the expression ends (a closing bracket or a comma of the enclosing one, or a semicolon
	 * not followed by `else`).
	 */
	function ifHasElseAhead():Bool {
		var cursor = position + 1, depth = 0;
		if (cursor >= tokens.length || kindAt(cursor) != TokenKind.LeftParen)
			return false;
		while (cursor < tokens.length) {
			switch kindAt(cursor) {
				case LeftParen:
					depth++;
				case RightParen:
					depth--;
				default:
			}
			cursor++;
			if (depth == 0)
				break;
		}
		var nested = 0;
		while (cursor < tokens.length) {
			switch kindAt(cursor) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (depth == 0)
						return false;
					depth--;
				case Comma:
					if (depth == 0)
						return false;
				case If:
					if (depth == 0)
						nested++;
				case Else:
					if (depth == 0) {
						if (nested == 0)
							return true;
						nested--;
					}
				case Semicolon:
					if (depth == 0)
						return nested == 0 && cursor + 1 < tokens.length && kindAt(cursor + 1) == TokenKind.Else;
				default:
			}
			cursor++;
		}
		return false;
	}

	/** A final try statement yields its branch value; throwing branches already terminate. */
	function returnArrowValue(start:Int, count:Int):Void {
		if (count == 0)
			return;
		var b = activeBuilder;
		var lastId:AstStmtId = b.poolAt(start + count - 1);
		returnArrowValueStmt(b, lastId);
	}

	static function returnArrowValueStmt(b:AstBodyBuilder, stmtId:AstStmtId):Void {
		switch b.stmtKindAt(stmtId) {
			case SAnnotatedStatement:
				returnArrowValueStmt(b, b.stmtArg1At(stmtId));
			case SExpression:
				b.setStmtKind(stmtId, SReturn);
			case STry:
				var tryStart = b.stmtArg0At(stmtId), tryCount = b.stmtArg1At(stmtId);
				if (tryCount > 0)
					returnArrowValueStmt(b, b.poolAt(tryStart + tryCount - 1));
				var meta = b.stmtArg2At(stmtId);
				if (meta >= 0) {
					var cStart = b.poolAt(meta), cCount = b.poolAt(meta + 1);
					for (i in 0...cCount) {
						var c = b.catchAt(cStart + i);
						if (c.stmtsCount > 0)
							returnArrowValueStmt(b, b.poolAt(c.stmtsStart + c.stmtsCount - 1));
					}
				}
			default:
		}
	}

	function applyStatementMetadataTree(target:Array<AstStatement>, first:Int, metadata:Array<Ast.AstMetadata>):Void {
		for (entry in metadata) {
			var scoped = declarationMetadata(entry);
			if (scoped != null)
				for (index in first...target.length)
					target[index] = AnnotatedStatement(scoped, target[index],
						entry.span.merge(statementSpan(target[index])));
		}
	}

	function applyStatementMetadata(first:Int, metadata:Array<Ast.AstMetadata>):Void {
		var b = activeBuilder;
		for (entry in metadata) {
			var scoped = declarationMetadata(entry);
			if (scoped != null)
				for (index in first...stmtStack.length) {
					var inner = stmtStack[index];
					stmtStack[index] = b.emitAnnotatedStmt(scoped, inner, entry.span.merge(b.stmtSpanAt(inner)));
				}
		}
	}

	/** The statements of one source statement (a `var` of several names makes one per name), pushed onto `stmtStack`. */
	function parseStatements():Void {
		var b = activeBuilder;
		if (check(TokenKind.At)) {
			var metadata = parseMetadata(), first = stmtStack.length;
			parseStatements();
			applyStatementMetadata(first, metadata);
			return;
		}
		if (!check(TokenKind.Var) && !check(TokenKind.Final)) {
			stmtStack.push(parseStatement());
			return;
		}
		var immutable = check(TokenKind.Final);
		var start = spanOf(advance()), first = stmtStack.length;
		do {
			var nameToken = consume(TokenKind.Identifier),
				type = match(TokenKind.Colon) ? parseType() : null;
			if (match(TokenKind.Assign)) {
				var initializer = parseAnchoredExpr(textOf(nameToken) + "=");
				var span = start.merge(b.exprSpanAt(initializer));
				stmtStack.push(b.emitVarDeclaration(textOf(nameToken), type, initializer, span, spanOf(nameToken),
					immutable));
				if (immutable)
					finalLocals.set(spanOf(nameToken).start, true);
			} else {
				if (immutable) fail(current(), "Local final declarations require an initializer");
				stmtStack.push(b.emitUninitializedDecl(textOf(nameToken), type == null ? InferredType : type,
					spanTo(start, previous()), spanOf(nameToken)));
			}
		} while (match(TokenKind.Comma));
		var lastId = stmtStack[stmtStack.length - 1];
		var lastInitializer:AstExprId = b.stmtKindAt(lastId) == SVarDeclaration ? b.stmtArg1At(lastId) : AstExprId.NONE;
		var end = variableEndCol(lastInitializer);
		if (stmtStack.length > first)
			b.setStmtSpan(lastId, start.merge(end));
	}

	function parseExpression():AstExpression {
		var prevBuilder = activeBuilder;
		var b = prevBuilder == standaloneBuilder ? new AstBodyBuilder() : standaloneBuilder;
		b.reset();
		activeBuilder = b;
		var savedStmtLen = stmtStack.length;
		var savedExprLen = exprStack.length;
		try {
			var id = parseExpr();
			var tmpBody = b.finish(0, 0);
			var result = tmpBody.decodeExpression(id);
			tmpBody.release();
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			activeBuilder = prevBuilder;
			return result;
		} catch (error:Exception) {
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			activeBuilder = prevBuilder;
			throw error;
		}
	}

	function parseExpr():AstExprId
		return parseExprFrom(parseNullCoalesce());

	function parseExprFromOr(expression:AstExprId):AstExprId
		return parseExprFrom(parseNullCoalesceFrom(expression));

	function parseExprFrom(expression:AstExprId):AstExprId {
		var b = activeBuilder;
		if (match(TokenKind.Question)) {
			ternaryWhenTrueStarts.push(position - 1);
			var whenTrue:AstExprId;
			try {
				whenTrue = parseConditionalOperand();
			} catch (error:Exception) {
				ternaryWhenTrueStarts.pop();
				throw error;
			}
			ternaryWhenTrueStarts.pop();
			consume(TokenKind.Colon);
			var whenFalse = parseConditionalOperand();
			expression = b.emitConditional(expression, whenTrue, whenFalse,
				b.exprSpanAt(expression).merge(b.exprSpanAt(whenFalse)));
		}
		// `expression => pattern` in a case: an extractor, matching what `expression` gives for the value (`_`) against `pattern`.
		if (patternDepth > 0 && check(TokenKind.Assign) && peekKind(1) == TokenKind.Greater) {
			advance();
			advance();
			var pattern = parseExpr();
			return b.emitExtractor(expression, pattern, b.exprSpanAt(expression).merge(b.exprSpanAt(pattern)));
		}
		if (check(TokenKind.Assign) && peekKind(1) != TokenKind.Greater) {
			advance();
			var value = parseExpr(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(value));
			expression = if (patternDepth > 0 && b.exprKindAt(expression) == KVariable) {
				b.emitCapture(b.stringAt(b.exprArg0At(expression)), value, span);
			} else {
				b.emitAssignmentValue(storeTo(expression, value, span,
					"Assignment expression target must be a variable, field, or array element"), span);
			};
		}
		var assignment = kindOf(current());
		if (assignment == TokenKind.PlusAssign || assignment == TokenKind.MinusAssign
			|| assignment == TokenKind.StarAssign
			|| assignment == TokenKind.SlashAssign || assignment == TokenKind.PercentAssign
			|| assignment == TokenKind.AndAssign
			|| assignment == TokenKind.OrAssign || assignment == TokenKind.XorAssign) {
			advance();
			var value = parseExpr(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(value)),
				bindings:Array<AstStmtId> = [],
				target = stableTarget(expression, bindings);
			var assigned = switch assignment {
				case PlusAssign: b.emitBinary(KAdd, target, value, span);
				case MinusAssign: b.emitBinary(KSub, target, value, span);
				case StarAssign: b.emitBinary(KMul, target, value, span);
				case SlashAssign: b.emitBinary(KDiv, target, value, span);
				case PercentAssign: b.emitBinary(KMod, target, value, span);
				case AndAssign: b.emitBinary(KBitAnd, target, value, span);
				case OrAssign: b.emitBinary(KBitOr, target, value, span);
				case XorAssign: b.emitBinary(KBitXor, target, value, span);
				default: value;
			};
			expression = assignmentValueCol(b, bindings, storeTo(target, assigned, span,
				"Assignment expression target must be a variable, field, or array element", true), span);
		}
		return expression;
	}

	/** The store of `value` to `target`, a variable, field or array element, as an assignment statement. */
	function storeTo(target:AstExprId, value:AstExprId, span:SourceSpan, message:String,
			compound:Bool = false):AstStmtId {
		var b = activeBuilder;
		return switch b.exprKindAt(target) {
			case KVariable:
				b.emitAssignment(b.stringAt(b.exprArg0At(target)), value, span, compound);
			case KIndex:
				b.emitIndexAssignment(b.exprArg0At(target), b.exprArg1At(target), value, span);
			case KMember:
				b.emitFieldAssignment(b.exprArg0At(target), b.stringAt(b.exprArg1At(target)), value, span);
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, b.exprSpanAt(target)));
		};
	}

	/** `target` of a compound assignment or increment, its receiver and index bound first (`AssignmentTarget`). */
	function stableTarget(target:AstExprId, bindings:Array<AstStmtId>):AstExprId {
		var b = activeBuilder;
		return AssignmentTarget.binds(b, target) ? AssignmentTarget.stabilizeColumnar(b, target, temporaries,
			temporaryName("compound"), bindings) : target;
	}

	/** `store` as a value, after the bindings that make its target stable (`AssignmentTarget`). */
	static function assignmentValueCol(b:AstBodyBuilder, bindings:Array<AstStmtId>, store:AstStmtId,
			span:SourceSpan):AstExprId {
		var val = b.emitAssignmentValue(store, span);
		if (bindings.length == 0)
			return val;
		var start = b.reservePool(bindings.length);
		for (i in 0...bindings.length)
			b.setPool(start + i, bindings[i]);
		return b.emitBlockExpression(start, bindings.length, val, span);
	}

	function parseNullCoalesce():AstExprId
		return parseNullCoalesceFrom(parseOr());

	function parseNullCoalesceFrom(expression:AstExprId):AstExprId {
		var b = activeBuilder;
		if (check(TokenKind.Dot) && peekKind(1) == TokenKind.Dot && peekKind(2) == TokenKind.Dot) {
			advance();
			advance();
			advance();
			var end = parseOr();
			expression = b.emitRange(expression, end, b.exprSpanAt(expression).merge(b.exprSpanAt(end)));
		} else if (match(TokenKind.DotDotEquals)) {
			var end = parseOr(),
				endSpan = b.exprSpanAt(end);
			expression = b.emitRange(expression, b.emitBinary(KAdd, end, b.emitIntLiteral(1, endSpan), endSpan),
				b.exprSpanAt(expression).merge(endSpan));
		}
		if (match(TokenKind.NullCoalesce)) {
			// Declared at its operator: the operand's own first declaration (another `??`'s temporary, a lambda's parameter) may be
			// where the operand starts.
			var opSpan = spanOf(previous()),
				fallback = parseNullCoalesce(),
				exprSpan = b.exprSpanAt(expression),
				span = exprSpan.merge(b.exprSpanAt(fallback)),
				localName = temporaryName("null-coalesce"),
				local = b.emitVariable(localName, exprSpan),
				decl = b.emitVarDeclaration(localName, null, expression, exprSpan, opSpan),
				stmtStart = b.pushPool1(decl),
				cond = b.emitBinary(KEqual, local, b.emitNullLiteral(exprSpan), exprSpan),
				res = b.emitConditional(cond, fallback, local, span);
			return b.emitBlockExpression(stmtStart, 1, res, span);
		}
		return expression;
	}

	function parseOr():AstExprId {
		var b = activeBuilder;
		var expression = parseAnd();
		while (match(TokenKind.OrOr)) {
			var right = parseAnd(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = b.emitBinary(KOr, expression, right, span);
		}
		return expression;
	}

	function parseAnd():AstExprId {
		var b = activeBuilder;
		var expression = parseComparison();
		while (match(TokenKind.AndAnd)) {
			var right = parseComparison(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = b.emitBinary(KAnd, expression, right, span);
		}
		return expression;
	}

	function parseBitOr():AstExprId {
		var b = activeBuilder;
		var expression = parseBitXor();
		while (match(TokenKind.Pipe)) {
			var right = parseBitXor();
			expression = b.emitBinary(KBitOr, expression, right, b.exprSpanAt(expression).merge(b.exprSpanAt(right)));
		}
		return expression;
	}

	function parseBitXor():AstExprId {
		var b = activeBuilder;
		var expression = parseBitAnd();
		while (match(TokenKind.Caret)) {
			var right = parseBitAnd();
			expression = b.emitBinary(KBitXor, expression, right, b.exprSpanAt(expression).merge(b.exprSpanAt(right)));
		}
		return expression;
	}

	function parseBitAnd():AstExprId {
		var b = activeBuilder;
		var expression = parseShift();
		while (match(TokenKind.Ampersand)) {
			var right = parseShift();
			expression = b.emitBinary(KBitAnd, expression, right, b.exprSpanAt(expression).merge(b.exprSpanAt(right)));
		}
		return expression;
	}

	function parseComparison():AstExprId {
		var b = activeBuilder;
		var expression = parseBitOr();
		// `is` is a word only here, after a value and before a type, so it stays usable as a name.
		if (check(TokenKind.Identifier) && textOf(current()) == "is" && isNameToken(peekKind(1))) {
			advance();
			var type = parseTestedType();
			var isId = b.emitIsType(expression, type, b.exprSpanAt(expression).merge(spanOf(previous())));
			if (lastQualifiedNameSpan != null)
				b.setExprNameSpan(isId, lastQualifiedNameSpan);
			return isId;
		}
		if (startsSafeCast(0)) {
			advance();
			advance();
			var type = parseTestedType();
			return b.emitSafeCast(expression, type, b.exprSpanAt(expression).merge(spanOf(previous())));
		}
		// The `<` of `<<=` (and the `>` of `>>=`, `>>>=`) starts a compound assignment, not a comparison.
		if ((check(TokenKind.Less) || check(TokenKind.LessEqual) || check(TokenKind.Greater)
			|| check(TokenKind.EqualEqual) || check(TokenKind.NotEqual))
			&& shiftAssignmentKind() < 0) {
			var operation = kindOf(advance());
			if (operation == TokenKind.Greater && check(TokenKind.Assign)
				&& endOf(previous()) == startOf(current())) {
				advance();
				operation = TokenKind.GreaterEqual;
			}
			var right = parseBitOr();
			var span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = switch operation {
				case TokenKind.Less: b.emitBinary(KLess, expression, right, span);
				case TokenKind.LessEqual: b.emitBinary(KLessEqual, expression, right, span);
				case TokenKind.Greater: b.emitBinary(KGreater, expression, right, span);
				case TokenKind.GreaterEqual: b.emitBinary(KGreaterEqual, expression, right, span);
				case TokenKind.NotEqual: b.emitBinary(KNotEqual, expression, right, span);
				default: b.emitBinary(KEqual, expression, right, span);
			}
		}
		return expression;
	}

	/**
	 * Whether the token `offset` ahead, after a value, is the `as` of `value as? Type`: like `is` it is a word only there, with
	 * its `?` written against it, so `as` stays usable as a name (`flag ? as : other`, `as ? a : b`).
	 */
	function startsSafeCast(offset:Int):Bool
		return peekKind(offset) == TokenKind.Identifier && textOf(ahead(offset)) == "as"
			&& peekKind(offset + 1) == TokenKind.Question && endOf(ahead(offset)) == startOf(ahead(offset + 1))
			&& isNameToken(peekKind(offset + 2));

	/** The type of `value is Type` and `value as? Type`: a name, whose type arguments no value keeps at run time. */
	function parseTestedType():AstType {
		var name = parseQualifiedName();
		if (check(TokenKind.Less) && endOf(previous()) == startOf(current()) && isNameToken(peekKind(1)))
			fail(current(),
				'A type test cannot see the type arguments of "$name", which are erased at run time: write "$name" alone');
		return NamedType(widthAlias(name) ?? name);
	}

	function parseShift():AstExprId {
		var b = activeBuilder;
		var expression = parseAdditive();
		while ((isAdjacentPair(TokenKind.Less) || isAdjacentPair(TokenKind.Greater)) && shiftAssignmentKind() < 0) {
			var leftShift = check(TokenKind.Less),
				unsigned = !leftShift && isAdjacentTriple(TokenKind.Greater);
			advance();
			advance();
			if (unsigned)
				advance();
			var right = parseAdditive(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = leftShift ? b.emitBinary(KShiftLeft, expression, right,
				span) : unsigned ? b.emitBinary(KUnsignedShiftRight, expression, right,
				span) : b.emitBinary(KShiftRight, expression, right, span);
		}
		return expression;
	}

	/** 9 for `<<=`, 10 for `>>=`, 11 for `>>>=`, or -1; nothing is consumed. */
	function shiftAssignmentKind():Int {
		if (check(TokenKind.Less) && peekKind(1) == TokenKind.LessEqual
			&& endOf(current()) == startOf(ahead(1)))
			return 9;
		if (isAdjacentPair(TokenKind.Greater)
			&& peekKind(2) == TokenKind.Assign
			&& endOf(ahead(1)) == startOf(ahead(2)))
			return 10;
		if (isAdjacentTriple(TokenKind.Greater)
			&& peekKind(3) == TokenKind.Assign
			&& endOf(ahead(2)) == startOf(ahead(3)))
			return 11;
		return -1;
	}

	function isAdjacentPair(kind:TokenKind):Bool
		return check(kind) && peekKind(1) == kind && endOf(current()) == startOf(ahead(1));

	function isAdjacentTriple(kind:TokenKind):Bool
		return isAdjacentPair(kind) && peekKind(2) == kind
			&& endOf(ahead(1)) == startOf(ahead(2));

	function parseAdditive():AstExprId {
		var b = activeBuilder;
		var expression = parseMultiplicative();
		while (check(TokenKind.Plus) || check(TokenKind.Minus)) {
			var operation = kindOf(advance());
			var right = parseMultiplicative();
			var span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = b.emitBinary(operation == TokenKind.Plus ? KAdd : KSub, expression, right, span);
		}
		return expression;
	}

	function parseMultiplicative():AstExprId {
		var b = activeBuilder;
		var expression = parseModulo();
		while (check(TokenKind.Star) || check(TokenKind.Slash)) {
			var operation = kindOf(advance()),
				right = parseModulo(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = b.emitBinary(operation == TokenKind.Star ? KMul : KDiv, expression, right, span);
		}
		return expression;
	}

	/** `%` binds tighter than `*` and `/` in Haxe: `a * b % c` is `a * (b % c)`. */
	function parseModulo():AstExprId {
		var b = activeBuilder;
		var expression = parsePrimary();
		while (match(TokenKind.Percent)) {
			var right = parsePrimary(),
				span = b.exprSpanAt(expression).merge(b.exprSpanAt(right));
			expression = b.emitBinary(KMod, expression, right, span);
		}
		return expression;
	}

	/** Whether the parentheses at the current token are a typed cast's `(value, Type)`: a comma directly inside them. */
	function parenthesesHoldTypedCast():Bool {
		var depth = 0, offset = 0;
		while (true) {
			switch peekKind(offset++) {
				case LeftParen | LeftBracket | LeftBrace:
					depth++;
				case RightParen | RightBracket | RightBrace:
					if (--depth == 0)
						return false;
				case Comma if (depth == 1):
					return true;
				case Eof:
					return false;
				default:
			}
		}
	}

	/** Whether the parentheses at `offset` contain a single expression (not empty `()` and no top-level comma). */
	function parenthesesHoldSingleExpression(offset:Int):Bool {
		if (peekKind(offset) != TokenKind.LeftParen || peekKind(offset + 1) == TokenKind.RightParen)
			return false;
		var depth = 0, cursor = offset;
		while (true) {
			switch peekKind(cursor++) {
				case LeftParen | LeftBracket | LeftBrace:
					depth++;
				case RightParen | RightBracket | RightBrace:
					if (--depth == 0)
						return true;
				case Comma if (depth == 1):
					return false;
				case Eof:
					return false;
				default:
			}
		}
	}

	/**
	 * Whether `await` at the current token begins a prefix `await expr` expression rather than referring to a variable or
	 * function named `await` (e.g. `await(events, buffered)` or `var x = await + 1`).
	 */
	function isAwaitExpression():Bool {
		if (!(check(TokenKind.Identifier) && textOf(current()) == "await"))
			return false;
		return switch peekKind(1) {
			case TokenKind.LeftParen:
				spanOf(current()).end < startOf(ahead(1)) && parenthesesHoldSingleExpression(1);
			case TokenKind.Identifier:
				textOf(ahead(1)) != "is" && !startsSafeCast(1);
			case TokenKind.This | TokenKind.New | TokenKind.Try | TokenKind.Switch | TokenKind.If
				| TokenKind.BoolTrue | TokenKind.BoolFalse | TokenKind.Integer | TokenKind.Float
				| TokenKind.QuantityLiteral
				| TokenKind.StringLiteral | TokenKind.RegexLiteral | TokenKind.At | TokenKind.Not
				| TokenKind.BitNot | TokenKind.Minus | TokenKind.LeftBrace | TokenKind.Function:
				true;
			default:
				false;
		};
	}

	function parsePrimary():AstExprId {
		var b = activeBuilder;
		if (match(TokenKind.Backslash))
			return parseKeyPathLiteralCol(spanOf(previous()));
		if (recovering && (isExpressionTerminator(kindOf(current())) || declaresNext())) {
			var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
			recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected expression",
				span));
			return b.emitErrorExpr(span);
		}
		if (check(TokenKind.At)) {
			var metadata = parseMetadata(), expression = parsePrimary();
			for (entry in metadata) {
				var scoped = scopeMetadata(entry);
				if (scoped != null)
					expression = b.emitAnnotatedExpr(scoped, expression, entry.span.merge(b.exprSpanAt(expression)));
			}
			return expression;
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
			var start = spanOf(advance());
			var inner:AstExprId;
			if (peekKind(1) == TokenKind.RightBrace) {
				var open = advance(), close = advance();
				inner = b.emitEmptyExpr(spanTo(spanOf(open), close));
			} else {
				inner = parseExpressionBranch();
			}
			var span = start.merge(b.exprSpanAt(inner));
			return parsePostfix(b.emitAnnotatedExpr(Unsafe, inner, span));
		}
		if (match(TokenKind.Switch))
			return parseSwitchExpression(spanOf(previous()));
		if (check(TokenKind.Try)) {
			var catches = startsTryCatch(), start = spanOf(advance());
			if (catches)
				return parseTryExpression(start);
			// A prefix operator, as `!` is: `try a() + 1` adds to the value, `try read(path).mapErr(f)` converts the error first.
			var value = parsePrimary();
			return b.emitPropagate(value, start.merge(b.exprSpanAt(value)));
		}
		if (isAwaitExpression()) {
			var start = spanOf(advance());
			// Same prefix precedence as `try` (`Propagate`) and `!`: `await client.get(url)` awaits the call, `await a + await b` adds the results.
			var value = parsePrimary();
			return b.emitAwait(value, start.merge(b.exprSpanAt(value)));
		}
		if (match(TokenKind.Throw)) {
			var start = spanOf(previous()), value = parseExpr();
			return b.emitThrowExpr(value, start.merge(b.exprSpanAt(value)));
		}
		if (match(TokenKind.Break))
			return b.emitBreakExpr(spanOf(previous()));
		if (match(TokenKind.Continue))
			return b.emitContinueExpr(spanOf(previous()));
		if (check(TokenKind.Identifier) && textOf(current()) == "cast") {
			var start = spanOf(advance());
			if (check(TokenKind.LeftParen) && parenthesesHoldTypedCast()) {
				advance();
				var value = parseExpr();
				consume(TokenKind.Comma);
				var target = parseType(), end = spanOf(consume(TokenKind.RightParen));
				return parsePostfix(b.emitCast(value, target, start.merge(end)));
			}
			// An unsafe cast takes the whole expression to its right, as in Haxe: `cast (x) % 2` casts `(x) % 2`.
			var value = parseExpr();
			return b.emitCast(value, null, start.merge(b.exprSpanAt(value)));
		}
		if (check(TokenKind.Function)
			|| (check(TokenKind.Identifier) && textOf(current()) == "async" && peekKind(1) == TokenKind.Function)) {
			var isAsync = !check(TokenKind.Function);
			var start = spanOf(advance());
			if (isAsync)
				consume(TokenKind.Function);
			var identity = openLambda();
			consume(TokenKind.LeftParen);
			var arguments:Array<AstBodyArgument> = [],
				argTypesForSig:Array<AstArgument> = [];
			if (!check(TokenKind.RightParen))
				do {
					var metadata = parseArgumentMetadata(),
						rest = matchEllipsis(),
						optional = match(TokenKind.Question),
						argument = consume(TokenKind.Identifier),
						type = restType(rest, match(TokenKind.Colon) ? parseType() : InferredType),
						defaultValue:AstExprId = match(TokenKind.Assign) ? parseExpr() : AstExprId.NONE,
						argSpan = spanBetween(argument, previous()),
						argNameSpan = spanOf(argument),
						esc:Null<Bool> = escapingByDefault ? true : null;
					arguments.push(new AstBodyArgument(b.internString(textOf(argument)), b.internType(type),
						b.pushExtraSpan(argSpan), b.pushExtraSpan(argNameSpan), optional, defaultValue, -1, null,
						metadata, AstBodyBuilder.encodeOptBool(esc)));
					argTypesForSig.push({
						name: textOf(argument),
						type: type,
						span: argSpan,
						nameSpan: argNameSpan,
						optional: optional,
						defaultValue: defaultValue == AstExprId.NONE ? null : EmptyExpression(argSpan),
						metadata: metadata,
						escapesByDefault: esc
					});
				} while (match(TokenKind.Comma));
			rejectEarlyRest(argTypesForSig);
			consume(TokenKind.RightParen);
			var result = match(TokenKind.Colon) ? parseType() : null,
				bodyCount = parseAnonymousFunctionBody(),
				bodyStart = lastSliceStart,
				end = statementEndCol(bodyStart, bodyCount),
				span = start.merge(end);
			closeLambda();
			var lamId = b.emitLambda(arguments, bodyStart, bodyCount, identity, span, null, null, null,
				isAsync ? true : null);
			if (result == null)
				return lamId;
			// Lambda carries no result type; bind it through a typed local like a named local function.
			var name = "$typedLambda@" + identity;
			var decl = b.emitVarDeclaration(name, localFunctionType(argTypesForSig, result), lamId, span, span);
			return b.emitBlockExpression(b.pushPool1(decl), 1, b.emitVariable(name, span), span);
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "async" && peekKind(1) == TokenKind.LeftParen
			&& parenthesizedLambdaAheadAt(position + 1)) {
			var start = spanOf(advance());
			advance();
			var arguments:Array<AstBodyArgument> = [];
			if (!check(TokenKind.RightParen)) {
				do {
					var optional = match(TokenKind.Question),
						argumentStart = spanOf(current()),
						nameToken = consume(TokenKind.Identifier),
						argumentName = textOf(nameToken);
					var argumentType = match(TokenKind.Colon) ? parseType() : InferredType,
						defaultValue:AstExprId = match(TokenKind.Assign) ? parseExpr() : AstExprId.NONE,
						esc:Null<Bool> = escapingByDefault ? true : null;
					arguments.push(new AstBodyArgument(b.internString(argumentName), b.internType(argumentType),
						b.pushExtraSpan(spanTo(argumentStart, previous())), b.pushExtraSpan(spanOf(nameToken)),
						optional, defaultValue, -1, null, null, AstBodyBuilder.encodeOptBool(esc)));
				} while (match(TokenKind.Comma));
			}
			consume(TokenKind.RightParen);
			consume(TokenKind.Arrow);
			var identity = openLambda(), bodyCount = parseArrowFunctionBody(), bodyStart = lastSliceStart;
			closeLambda();
			return b.emitLambda(arguments, bodyStart, bodyCount, identity,
				start.merge(statementEndCol(bodyStart, bodyCount)), null, null, null, true);
		}
		if ((check(TokenKind.Identifier) && peekKind(1) == TokenKind.Arrow)
			|| (check(TokenKind.Identifier) && textOf(current()) == "async"
			&& peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Arrow)) {
			var isAsync = peekKind(1) != TokenKind.Arrow;
			var start = spanOf(current());
			if (isAsync)
				advance();
			var argument = advance(),
				argSpan = spanOf(argument),
				identity = openLambda();
			advance();
			var argSpanId = b.pushExtraSpan(argSpan),
				esc:Null<Bool> = escapingByDefault ? true : null,
				arguments:Array<AstBodyArgument> = [
					new AstBodyArgument(b.internString(textOf(argument)), b.internType(InferredType), argSpanId,
						argSpanId, false, AstExprId.NONE, -1, null, null, AstBodyBuilder.encodeOptBool(esc))
				],
				bodyCount = parseArrowFunctionBody(),
				bodyStart = lastSliceStart;
			closeLambda();
			return b.emitLambda(arguments, bodyStart, bodyCount, identity,
				start.merge(statementEndCol(bodyStart, bodyCount)), null, null, null, isAsync ? true : null);
		}
		if (match(TokenKind.If)) {
			var start = spanOf(previous()),
				statementForm = position - 1 == statementIfStart;
			consume(TokenKind.LeftParen);
			var patternCond = hasTopLevelPatternIs() ? parsePatternIsCondition() : null;
			var condition = patternCond == null ? parseExpr() : AstExprId.NONE;
			consume(TokenKind.RightParen);
			var whenTrue = parseIfValueBranch(statementForm);
			match(TokenKind.Semicolon);
			consume(TokenKind.Else);
			// `else if` continues the same statement.
			if (statementForm && check(TokenKind.If))
				statementIfStart = position;
			var whenFalse = parseIfValueBranch(statementForm);
			if (patternCond != null) {
				var switchCase = new AstBodySwitchExprCase(patternCond.patStart, patternCond.patCount, AstExprId.NONE,
					whenTrue, b.pushExtraSpan(start.merge(b.exprSpanAt(whenTrue))));
				return b.emitSwitchExpr(patternCond.subject, [switchCase], whenFalse,
					start.merge(b.exprSpanAt(whenFalse)));
			}
			return b.emitConditional(condition, whenTrue, whenFalse, start.merge(b.exprSpanAt(whenFalse)));
		}
		if (match(TokenKind.Minus)) {
			var start = spanOf(previous());
			if (match(TokenKind.Integer)) {
				var token = previous();
				return parsePostfix(integerLiteralCol(token, true, spanTo(start, token)));
			}
			var value = parsePrimary();
			return b.emitUnary(KNegate, value, start.merge(b.exprSpanAt(value)));
		}
		if (match(TokenKind.Not)) {
			var start = spanOf(previous()), value = parsePrimary();
			return b.emitUnary(KNot, value, start.merge(b.exprSpanAt(value)));
		}
		if (match(TokenKind.BitNot)) {
			var start = spanOf(previous()), value = parsePrimary();
			return b.emitBinary(KBitXor, value, b.emitIntLiteral(-1, start), start.merge(b.exprSpanAt(value)));
		}
		if (match(TokenKind.Increment) || match(TokenKind.Decrement)) {
			// Prefix `++x`/`--x` update the target and evaluate to its new value (a setter's result, as Haxe's),
			// lowered like an assignment expression. Field and index targets are
			// stabilized first so their receiver and index are evaluated once.
			var start = spanOf(previous()),
				delta = kindOf(previous()) == TokenKind.Increment ? 1 : -1,
				target = parsePrimary(),
				span = start.merge(b.exprSpanAt(target)),
				bindings:Array<AstStmtId> = [];
			target = stableTarget(target, bindings);
			return assignmentValueCol(b, bindings,
				storeTo(target, b.emitBinary(KAdd, target, b.emitIntLiteral(delta, start), span), span,
				"Prefix increment target must be a variable, field, or array element", true),
				span);
		}
		if (match(TokenKind.Integer)) {
			var token = previous();
			return parsePostfix(integerLiteralCol(token, false, spanOf(token)));
		}
		if (match(TokenKind.Float))
			return parsePostfix(b.emitFloatLiteral(NumberText.parseFloat(normalizeNumericLiteral(textOf(previous()))),
				spanOf(previous())));
		if (match(TokenKind.QuantityLiteral)) {
			var token = previous(),
				parts = splitQuantityLiteral(textOf(token));
			return parsePostfix(b.emitQuantityLiteral(parts.spelling, parts.suffix, spanOf(token)));
		}
		if (match(TokenKind.StringLiteral))
			return parsePostfix(parseStringExpressionCol(previous()));
		if (match(TokenKind.RegexLiteral)) {
			var token = previous(),
				tokSpan = spanOf(token),
				// `~/pattern/options`: the last `/` ends the pattern.
				quoted = textOf(token).removePrefix("~/"),
				literal = quoted.splitOnceLast("/"),
				pattern = (literal == null ? quoted : literal.before).replace("\\/", "/"),
				options = literal == null ? "" : literal.after;
			var argsStart = b.pushPool2(b.emitStringLiteral(pattern, tokSpan), b.emitStringLiteral(options, tokSpan));
			// The standard library declares no `EReg` (`std.regex.Regex` is its regex), so typing reports one unless the program does.
			return parsePostfix(b.emitNew("EReg", argsStart, 2, tokSpan));
		}
		if (match(TokenKind.BoolTrue))
			return parsePostfix(b.emitBoolLiteral(true, spanOf(previous())));
		if (match(TokenKind.BoolFalse))
			return parsePostfix(b.emitBoolLiteral(false, spanOf(previous())));
		if (match(TokenKind.LeftBracket)) {
			var start = spanOf(previous());
			if (match(TokenKind.For)) {
				consume(TokenKind.LeftParen);
				var keyToken = consume(TokenKind.Identifier),
					keyName = textOf(keyToken),
					valueName:Null<String> = null,
					valueSpan:Null<SourceSpan> = null;
				if (match(TokenKind.Assign)) {
					consume(TokenKind.Greater);
					var valueToken = consume(TokenKind.Identifier);
					valueName = textOf(valueToken);
					valueSpan = spanOf(valueToken);
				}
				consume(TokenKind.In);
				var iterable = parseExpr();
				consume(TokenKind.RightParen);
				var condition:AstExprId = AstExprId.NONE;
				if (match(TokenKind.If)) {
					consume(TokenKind.LeftParen);
					condition = parseExpr();
					consume(TokenKind.RightParen);
				}
				var value = parseComprehensionValue();
				if (condition != AstExprId.NONE && check(TokenKind.Else)) {
					value = parseComprehensionElse(condition, value);
					condition = AstExprId.NONE;
				}
				if (match(TokenKind.Assign)) {
					consume(TokenKind.Greater);
					var mapValue = parseComprehensionValue(),
						end = spanOf(consume(TokenKind.RightBracket));
					return parsePostfix(b.emitMapComprehension(keyName, valueName, iterable, condition, value, mapValue,
						start.merge(end), spanOf(keyToken), valueSpan));
				}
				var end = spanOf(consume(TokenKind.RightBracket));
				return parsePostfix(b.emitArrayComprehension(keyName, valueName, iterable, condition, value, false,
					start.merge(end), spanOf(keyToken), valueSpan));
			}
			var valMark = exprStack.length;
			if (!check(TokenKind.RightBracket)) {
				var first = parseExpr();
				if (match(TokenKind.Assign)) {
					consume(TokenKind.Greater);
					var value = parseExpr();
					var entryKeys:Array<AstExprId> = [first],
						entryVals:Array<AstExprId> = [value],
						entrySpans:Array<Int> = [b.pushExtraSpan(b.exprSpanAt(first).merge(b.exprSpanAt(value)))];
					while (match(TokenKind.Comma)) {
						if (check(TokenKind.RightBracket))
							break;
						var key = parseExpr();
						consume(TokenKind.Assign);
						consume(TokenKind.Greater);
						var entryValue = parseExpr();
						entryKeys.push(key);
						entryVals.push(entryValue);
						entrySpans.push(b.pushExtraSpan(b.exprSpanAt(key).merge(b.exprSpanAt(entryValue))));
					}
					var end = spanOf(consume(TokenKind.RightBracket));
					var eCount = entryKeys.length;
					var eStart = b.reservePool(eCount * 3);
					for (i in 0...eCount) {
						b.setPool(eStart + i * 3, entryKeys[i]);
						b.setPool(eStart + i * 3 + 1, entryVals[i]);
						b.setPool(eStart + i * 3 + 2, entrySpans[i]);
					}
					return parsePostfix(b.emitMapLiteral(eStart, eCount, start.merge(end)));
				}
				exprStack.push(first);
				while (match(TokenKind.Comma))
					if (!check(TokenKind.RightBracket))
						exprStack.push(parseExpr());
			}
			var end = spanOf(consume(TokenKind.RightBracket));
			var vCount = exprStack.length - valMark;
			var vStart = b.pushPoolExprs(exprStack, valMark);
			return parsePostfix(b.emitArrayLiteral(vStart, vCount, start.merge(end)));
		}
		if (check(TokenKind.Identifier) && textOf(current()) == "null") {
			var nullToken = advance();
			return parsePostfix(b.emitNullLiteral(spanOf(nullToken)));
		}
		if (match(TokenKind.New)) {
			var start = spanOf(previous());
			if (check(TokenKind.Identifier) && textOf(current()) == "Array") {
				advance();
				if (match(TokenKind.LeftParen)) {
					var end = spanOf(consume(TokenKind.RightParen));
					return parsePostfix(b.emitArrayLiteral(0, 0, start.merge(end)));
				}
				consume(TokenKind.Less);
				var element = parseType();
				consume(TokenKind.Greater);
				consume(TokenKind.LeftParen);
				if (check(TokenKind.RightParen)) {
					var end = spanOf(advance());
					return parsePostfix(b.emitNewArray(element, b.emitIntLiteral(0, end), start.merge(end)));
				}
				var length = parseExpr();
				var end = spanOf(consume(TokenKind.RightParen));
				return parsePostfix(b.emitNewArray(element, length, start.merge(end)));
			}
			if (check(TokenKind.Identifier) && textOf(current()) == "Map") {
				advance();
				if (match(TokenKind.LeftParen)) {
					var end = spanOf(consume(TokenKind.RightParen));
					return parsePostfix(b.emitMapLiteral(0, 0, start.merge(end)));
				}
				consume(TokenKind.Less);
				var key = parseType();
				consume(TokenKind.Comma);
				var value = parseType();
				consume(TokenKind.Greater);
				consume(TokenKind.LeftParen);
				var end = spanOf(consume(TokenKind.RightParen));
				return parsePostfix(b.emitNewMap(key, value, start.merge(end)));
			}
			var typeName = parseQualifiedName();
			var typeArguments = parseTypeArguments();
			var argCount = 0, argStart = 0, newEnd:SourceSpan;
			var hasInitializer = false;
			if (match(TokenKind.LeftParen)) {
				argCount = parseCallArguments(typeName);
				argStart = lastSliceStart;
				newEnd = spanOf(consume(TokenKind.RightParen));
				hasInitializer = check(TokenKind.LeftBrace) && startsObjectInitializerFields();
			} else if (check(TokenKind.LeftBrace)) {
				newEnd = spanOf(previous());
				hasInitializer = true;
			} else {
				consume(TokenKind.LeftParen);
				argCount = parseCallArguments(typeName);
				argStart = lastSliceStart;
				newEnd = spanOf(consume(TokenKind.RightParen));
			}
			var constructed = typeArguments.length == 0 ? b.emitNew(typeName, argStart, argCount,
				start.merge(newEnd)) : b.emitNewGeneric(typeName, typeArguments, argStart, argCount,
				start.merge(newEnd));
			if (hasInitializer)
				constructed = parseObjectInitializerFields(constructed, start);
			return parsePostfix(constructed);
		}
		if (check(TokenKind.LeftParen)) {
			var saved = position,
				start = spanOf(current()),
				isLambda = parenthesizedLambdaAhead();
			if (!isLambda) {
				advance();
				var prevAllowBraceInit = allowBraceInit;
				allowBraceInit = true;
				var grouped = try parseExpr() catch (error:CompileError) {
					allowBraceInit = prevAllowBraceInit;
					throw error;
				};
				allowBraceInit = prevAllowBraceInit;
				if (match(TokenKind.Colon)) {
					var target = parseType(),
						end = spanOf(consume(TokenKind.RightParen));
					grouped = b.emitCheckType(grouped, target, start.merge(end));
				} else
					consume(TokenKind.RightParen);
				return parsePostfix(grouped);
			}
			var savedBody = b.pushMark();
			advance();
			var arguments:Array<AstBodyArgument> = [];
			if (!check(TokenKind.RightParen)) {
				do {
					var optional = match(TokenKind.Question),
						argumentStart = spanOf(current()),
						nameToken = consume(TokenKind.Identifier),
						argumentName = textOf(nameToken);
					var argumentType = match(TokenKind.Colon) ? parseType() : InferredType,
						defaultValue:AstExprId = match(TokenKind.Assign) ? parseExpr() : AstExprId.NONE,
						esc:Null<Bool> = escapingByDefault ? true : null;
					arguments.push(new AstBodyArgument(b.internString(argumentName), b.internType(argumentType),
						b.pushExtraSpan(spanTo(argumentStart, previous())), b.pushExtraSpan(spanOf(nameToken)),
						optional, defaultValue, -1, null, null, AstBodyBuilder.encodeOptBool(esc)));
				} while (match(TokenKind.Comma));
			}
			consume(TokenKind.RightParen);
			if (match(TokenKind.Arrow)) {
				b.dropMark(savedBody);
				var identity = openLambda(), bodyCount = parseArrowFunctionBody(), bodyStart = lastSliceStart;
				closeLambda();
				return b.emitLambda(arguments, bodyStart, bodyCount, identity,
					start.merge(statementEndCol(bodyStart, bodyCount)));
			}
			position = saved;
			b.rewindMark(savedBody);
			advance();
			var grouped = parseExpr();
			consume(TokenKind.Colon);
			var target = parseType(), end = spanOf(consume(TokenKind.RightParen));
			return parsePostfix(b.emitCheckType(grouped, target, start.merge(end)));
		}
		if (match(TokenKind.This)) {
			var start = spanOf(previous()), end = start, name = "this";
			while (check(TokenKind.Dot) && peekKind(1) != TokenKind.Dot) {
				advance();
				if (missingMemberName())
					break;
				var part = consumeName();
				var partSpan = spanOf(part);
				b.pushExtraSpan(partSpan);
				name = names.member(name, textOf(part));
				end = partSpan;
			}
			var referenceSpan = new SourceSpan(start.file, start.start, end.end);
			return parsePostfix(b.emitVariable(name, referenceSpan));
		}
		// `{` opens an object literal when empty or starting with `name:` or `"name":`, and a block expression valued by its last expression
		// otherwise.
		if (check(TokenKind.LeftBrace) && peekKind(1) != TokenKind.RightBrace && !startsObjectLiteralFields())
			return parseExpressionBranch();
		if (match(TokenKind.LeftBrace)) {
			var start = spanOf(previous()),
				fields = parseObjectFields(),
				end = spanOf(consume(TokenKind.RightBrace));
			return parsePostfix(b.emitObjectLiteral(poolFields(fields), Math.trunc(fields.length / 3),
				start.merge(end)));
		}
		if (check(TokenKind.Identifier)
			&& peekKind(1) == TokenKind.Less
			&& (textOf(current()) == "sizeof"
			|| textOf(current()) == "alignof"
			|| textOf(current()) == "offsetof"
			|| textOf(current()) == "typeInfo"))
			return parseNativeLayoutQuery();
		// `abstract` in an abstract's method is a value, as `this` is, so `abstract.label()` is a call on it.
		if (check(TokenKind.Identifier) && textOf(current()) == "abstract")
			return parsePostfix(b.emitVariable("abstract", new SourceSpan(spanOf(current()).file, startOf(advance()),
				endOf(previous())), AstReference.BARE));
		if (isNameToken(kindOf(current()))) {
			var nameToken = consumeName(), name = textOf(nameToken), end = nameToken;
			while (check(TokenKind.Dot) && peekKind(1) != TokenKind.Dot) {
				advance();
				if (missingMemberName())
					break;
				var part = consumeName();
				name = names.member(name, textOf(part));
				end = part;
			}
			var referenceSpan = new SourceSpan(fileOf(nameToken), startOf(nameToken), endOf(end)),
				reference = AstReference.of(!name.contains("."));
			var expression:AstExprId;
			if (name == "Embed.hxon" && embedded != null
				&& (check(TokenKind.LeftParen) || (check(TokenKind.Less) && typeArgumentsAhead())))
				return parsePostfix(parseEmbeddedHxon(referenceSpan));
			if (match(TokenKind.LeftParen)) {
				if (name == "Embed.text" && embedded != null)
					return parsePostfix(parseEmbeddedText(referenceSpan));
				var argCount = name.endsWith(".match")
					? parseMatchPattern(name) : parseCallArguments(name),
					argStart = lastSliceStart;
				var close = consume(TokenKind.RightParen);
				var callSpan = new SourceSpan(referenceSpan.file, referenceSpan.start, endOf(close));
				if (allowBraceInit && patternDepth == 0 && isTypeIdentifier(name) && check(TokenKind.LeftBrace)
					&& startsObjectInitializerFields()) {
					expression = parseObjectInitializerFields(b.emitNew(name, argStart, argCount, callSpan),
						referenceSpan);
				} else {
					expression = b.emitCall(name, argStart, argCount, callSpan, reference);
				}
			} else if (allowBraceInit && patternDepth == 0 && isTypeIdentifier(name) && check(TokenKind.LeftBrace)
				&& startsObjectInitializerFields()) {
				expression = parseObjectInitializerFields(b.emitNew(name, 0, 0, referenceSpan), referenceSpan);
			} else if (patternDepth == 0 && isTypeIdentifier(name) && check(TokenKind.Less)
				&& typeArgumentsAhead(allowBraceInit)) {
				var typeArguments = parseTypeArguments();
				if (match(TokenKind.LeftParen)) {
					if (name == "Map" && typeArguments.length == 2 && check(TokenKind.RightParen)) {
						var closeEnd = spanOf(advance());
						expression = b.emitNewMap(typeArguments[0], typeArguments[1], referenceSpan.merge(closeEnd));
					} else if (name == "Array" && typeArguments.length == 1) {
						if (check(TokenKind.RightParen)) {
							var closeEnd = spanOf(advance());
							expression = b.emitNewArray(typeArguments[0], b.emitIntLiteral(0, closeEnd),
								referenceSpan.merge(closeEnd));
						} else {
							var length = parseExpr();
							var closeEnd = spanOf(consume(TokenKind.RightParen));
							expression = b.emitNewArray(typeArguments[0], length, referenceSpan.merge(closeEnd));
						}
					} else {
						var argCount = parseCallArguments(name), argStart = lastSliceStart;
						var closeEnd = spanOf(consume(TokenKind.RightParen));
						var constructed = b.emitNewGeneric(name, typeArguments, argStart, argCount,
							referenceSpan.merge(closeEnd));
						if (allowBraceInit && check(TokenKind.LeftBrace) && startsObjectInitializerFields())
							constructed = parseObjectInitializerFields(constructed, referenceSpan);
						expression = constructed;
					}
				} else {
					var newEnd = spanOf(previous());
					var constructed = b.emitNewGeneric(name, typeArguments, 0, 0, referenceSpan.merge(newEnd));
					expression = parseObjectInitializerFields(constructed, referenceSpan);
				}
			} else {
				expression = b.emitVariable(name, referenceSpan, reference);
			}
			return parsePostfix(expression);
		}
		if (match(TokenKind.LeftParen)) {
			var prevAllowBraceInit = allowBraceInit;
			allowBraceInit = true;
			var expression = try parseExpr() catch (error:CompileError) {
				allowBraceInit = prevAllowBraceInit;
				throw error;
			};
			allowBraceInit = prevAllowBraceInit;
			consume(TokenKind.RightParen);
			return parsePostfix(expression);
		}
		fail(current(), "Expected expression");
		return AstExprId.NONE;
	}

	function parseNativeLayoutQuery():AstExprId {
		var b = activeBuilder;
		var name = consume(TokenKind.Identifier), kind = switch textOf(name) {
			case "sizeof": SizeOf;
			case "alignof": AlignOf;
			case "offsetof": OffsetOf;
			case "typeInfo": TypeInfo;
			default: throw new InternalError("Invalid native layout query");
		};
		consume(TokenKind.Less);
		var type = parseType();
		consume(TokenKind.Greater);
		consume(TokenKind.LeftParen);
		var field:Null<String> = null;
		if (kind == OffsetOf) {
			var token = consume(TokenKind.StringLiteral);
			field = decodeString(textOf(token), spanOf(token));
		}
		var end = spanOf(consume(TokenKind.RightParen));
		return parsePostfix(b.emitNativeLayoutQuery(kind, type, field, spanOf(name).merge(end)));
	}

	static function isStatementKeyword(kind:TokenKind):Bool
		return switch kind {
			case TokenKind.Final, TokenKind.Var, TokenKind.Return, TokenKind.Defer, TokenKind.Throw,
				TokenKind.Try, TokenKind.If, TokenKind.Else, TokenKind.While, TokenKind.Do, TokenKind.For,
				TokenKind.Break, TokenKind.Continue, TokenKind.Switch, TokenKind.Case, TokenKind.Default,
				TokenKind.Function, TokenKind.Class, TokenKind.Struct, TokenKind.Interface, TokenKind.Enum,
				TokenKind.Typedef, TokenKind.Public, TokenKind.Private, TokenKind.Static, TokenKind.Inline,
				TokenKind.Import, TokenKind.Package: true;
			default: false;
		}

	static function describeTokenKind(kind:TokenKind):String
		return switch kind {
			case TokenKind.Identifier: "identifier";
			case TokenKind.Integer: "integer";
			case TokenKind.Float: "number";
			case TokenKind.StringLiteral: "string";
			case TokenKind.RegexLiteral: "regular expression";
			case TokenKind.Eof: "end of file";
			case TokenKind.Semicolon: '";"';
			case TokenKind.Comma: '","';
			case TokenKind.Colon: '":"';
			case TokenKind.Dot: '"."';
			case TokenKind.QuestionDot: '"?."';
			case TokenKind.LeftParen: '"("';
			case TokenKind.RightParen: '")"';
			case TokenKind.LeftBrace: '"{"';
			case TokenKind.RightBrace: '"}"';
			case TokenKind.LeftBracket: '"["';
			case TokenKind.RightBracket: '"]"';
			case TokenKind.Assign: '"="';
			case TokenKind.Arrow: '"->"';
			case TokenKind.Less: '"<"';
			case TokenKind.Greater: '">"';
			default:
				var text = tokenText(kind);
				text.byteLength() > 0 ? '"' + text + '"' : '$kind';
		}

	function describeToken(token:TokenId):String {
		var kind = kindOf(token);
		if (kind == TokenKind.Eof)
			return "end of file";
		var raw = textOf(token);
		return !raw.isEmpty() ? '"' + raw + '"' : describeTokenKind(kind);
	}

	static function isExpressionTerminator(kind:TokenKind):Bool
		return switch kind {
			case TokenKind.Semicolon, TokenKind.Comma, TokenKind.RightParen, TokenKind.RightBracket,
				TokenKind.RightBrace, TokenKind.Eof: true;
			default: false;
		};

	inline function parenthesizedLambdaAhead():Bool
		return parenthesizedLambdaAheadAt(position);

	function parenthesizedLambdaAheadAt(cursor:Int):Bool {
		var depth = 0;
		while (cursor < tokens.length) {
			switch kindAt(cursor) {
				case LeftParen:
					depth++;
				case RightParen:
					depth--;
					if (depth == 0)
						return cursor + 1 < tokens.length && kindAt(cursor + 1) == TokenKind.Arrow;
				default:
			}
			cursor++;
		}
		return false;
	}

	function parseComprehensionValue():AstExprId {
		if (match(TokenKind.For))
			return parseNestedArrayComprehension(spanOf(previous()));
		if (check(TokenKind.LeftBrace) && !(peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Colon))
			return parseExpressionBranch(true);
		return parseExpr();
	}

	/**
	 * A comprehension body block that ends in an `if` without `else` yields a
	 * value only when the condition holds, as in Haxe. It lowers to a nested,
	 * flattened comprehension over a zero- or one-element array:
	 * `{ S; if (c) v; }` becomes `for (y in { S; c ? [v] : []; }) y`.
	 */
	static function filteredComprehensionValueCol(b:AstBodyBuilder, stmtsStart:Int, stmtsCount:Int,
			span:SourceSpan):AstExprId {
		var yielded = yieldedValuesCol(b, stmtsStart, stmtsCount, span);
		if (yielded == AstExprId.NONE)
			return AstExprId.NONE;
		var name = "__haxeon_yield";
		return b.emitArrayComprehension(name, null, yielded, AstExprId.NONE, b.emitVariable(name, span), true, span,
			span, null);
	}

	/** `value` as the one element a filtered comprehension's arm yields, or, for `break` or `continue`, the jump itself. */
	static function yieldedValueCol(b:AstBodyBuilder, value:AstExprId, span:SourceSpan):AstExprId
		return switch b.exprKindAt(value) {
			case KBreakExpression, KContinueExpression: value;
			default: b.emitArrayLiteral(b.pushPool1(value), 1, span);
		};

	/** The block's values as an array of zero or one elements, or NONE when a path yields nothing expressible. */
	static function yieldedValuesCol(b:AstBodyBuilder, stmtsStart:Int, stmtsCount:Int, span:SourceSpan):AstExprId {
		if (stmtsCount == 0)
			return AstExprId.NONE;
		var last:AstStmtId = b.poolAt(stmtsStart + stmtsCount - 1);
		var result:AstExprId = switch b.stmtKindAt(last) {
			case SExpression:
				yieldedValueCol(b, b.stmtArg0At(last), b.stmtSpanAt(last));
			// A jump yields nothing: it is the branch itself.
			case SBreak:
				b.emitBreakExpr(b.stmtSpanAt(last));
			case SContinue:
				b.emitContinueExpr(b.stmtSpanAt(last));
			case SIf:
				var ifSpan = b.stmtSpanAt(last);
				var pred:AstExprId = b.stmtArg0At(last);
				var arg2 = b.stmtArg2At(last);
				var tStart = arg2 >= 0 ? b.stmtArg1At(last) : b.poolAt(b.stmtArg1At(last));
				var tCount = arg2 >= 0 ? arg2 : b.poolAt(b.stmtArg1At(last) + 1);
				var eStart = arg2 >= 0 ? 0 : b.poolAt(b.stmtArg1At(last) + 2);
				var eCount = arg2 >= 0 ? 0 : b.poolAt(b.stmtArg1At(last) + 3);
				var yes = yieldedValuesCol(b, tStart, tCount, ifSpan);
				var no = eCount == 0 ? b.emitArrayLiteral(0, 0, ifSpan) : yieldedValuesCol(b, eStart, eCount, ifSpan);
				yes == AstExprId.NONE || no == AstExprId.NONE ? AstExprId.NONE : b.emitConditional(pred, yes, no,
					ifSpan);
			default:
				AstExprId.NONE;
		};
		if (result == AstExprId.NONE)
			return AstExprId.NONE;
		return stmtsCount == 1 ? result : b.emitBlockExpression(stmtsStart, stmtsCount - 1, result, span);
	}

	/**
	 * `for (x in xs) if (c) a else b`: the `if` after the header is not a filter but the start of the value once an
	 * `else` follows it. Every arm yields a value when the chain ends in a plain `else`, so it is nested
	 * conditionals; when the last `if` has no `else`, no value is yielded if no condition holds, which lowers like a
	 * comprehension body that ends in an `if` without `else` (see `filteredComprehensionValue`).
	 */
	function parseComprehensionElse(condition:AstExprId, value:AstExprId):AstExprId {
		var b = activeBuilder;
		var armConds:Array<AstExprId> = [condition],
			armVals:Array<AstExprId> = [value],
			tail:AstExprId = AstExprId.NONE;
		while (match(TokenKind.Else)) {
			if (match(TokenKind.If)) {
				consume(TokenKind.LeftParen);
				var armCondition = parseExpr();
				consume(TokenKind.RightParen);
				armConds.push(armCondition);
				armVals.push(parseComprehensionValue());
				continue;
			}
			tail = parseComprehensionValue();
			break;
		}
		var span = b.exprSpanAt(condition)
			.merge(b.exprSpanAt(tail == AstExprId.NONE ? armVals[armVals.length - 1] : tail));
		var index = armConds.length;
		if (tail != AstExprId.NONE) {
			var chained = tail;
			while (index > 0) {
				index--;
				chained = b.emitConditional(armConds[index], armVals[index], chained, span);
			}
			return chained;
		}
		var yielded = b.emitArrayLiteral(0, 0, span);
		while (index > 0) {
			index--;
			yielded = b.emitConditional(armConds[index], yieldedValueCol(b, armVals[index], span), yielded, span);
		}
		var name = "__haxeon_yield";
		return b.emitArrayComprehension(name, null, yielded, AstExprId.NONE, b.emitVariable(name, span), true, span,
			span, null);
	}

	function parseNestedArrayComprehension(start:SourceSpan):AstExprId {
		var b = activeBuilder;
		consume(TokenKind.LeftParen);
		var keyToken = consume(TokenKind.Identifier),
			keyName = textOf(keyToken),
			valueName:Null<String> = null,
			valueSpan:Null<SourceSpan> = null;
		if (match(TokenKind.Assign)) {
			consume(TokenKind.Greater);
			var valueToken = consume(TokenKind.Identifier);
			valueName = textOf(valueToken);
			valueSpan = spanOf(valueToken);
		}
		consume(TokenKind.In);
		var iterable = parseExpr();
		consume(TokenKind.RightParen);
		var condition:AstExprId = AstExprId.NONE;
		if (match(TokenKind.If)) {
			consume(TokenKind.LeftParen);
			condition = parseExpr();
			consume(TokenKind.RightParen);
		}
		var value = parseComprehensionValue();
		if (condition != AstExprId.NONE && check(TokenKind.Else)) {
			value = parseComprehensionElse(condition, value);
			condition = AstExprId.NONE;
		}
		return b.emitArrayComprehension(keyName, valueName, iterable, condition, value, true,
			start.merge(b.exprSpanAt(value)), spanOf(keyToken), valueSpan);
	}

	/** An operand of `c ? a : b`: a value, so `{}` is an empty object there, as in Haxe, not an empty block. */
	/**
	 * A branch of a keyword `if` in value position. When the `if` could also be a statement (`statementForm`: it opens
	 * an expression that `tryParseExpression` is trying), `{}` is the empty block of that statement: `if (c) {} else f()`
	 * at the end of a switch branch or a value block has no value, so this fails and the caller parses the statement form.
	 * Anywhere else only a value can stand here and `{}` is an empty object, as for `c ? {} : value`, so an arrow body
	 * such as `item -> if (c) {} else f()` parses.
	 */
	function parseIfValueBranch(statementForm:Bool):AstExprId {
		if (statementForm && check(TokenKind.LeftBrace) && peekKind(1) == TokenKind.RightBrace) {
			advance();
			fail(current(), "Expression block requires a result expression");
		}
		return parseConditionalOperand();
	}

	function parseConditionalOperand():AstExprId
		return (check(TokenKind.LeftBrace)
			&& peekKind(1) == TokenKind.RightBrace) ? parseExpr() : parseExpressionBranch();

	function parseExpressionBranch(comprehensionValue:Bool = false):AstExprId {
		if (!check(TokenKind.LeftBrace)
			|| ((peekKind(1) == TokenKind.Identifier || peekKind(1) == TokenKind.StringLiteral)
			&& peekKind(2) == TokenKind.Colon))
			return parseExpr();
		var b = activeBuilder;
		advance();
		var start = spanOf(previous()), mark = stmtStack.length;
		while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
			if (atStatementOnlyStart()) {
				var statementStart = position;
				parseStatements();
				if (recovering && position == statementStart)
					fail(current(), 'Unexpected ${describeToken(current())}');
				continue;
			}
			if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
				var saved = position,
					savedLambdas = lambdaMark(),
					savedBody = b.pushMark(),
					savedStmtLen = stmtStack.length,
					savedExprLen = exprStack.length;
				var uStart = spanOf(advance()),
					result:AstExprId = AstExprId.NONE,
					parsedAsExpr = false;
				if (peekKind(1) == TokenKind.RightBrace) {
					var open = advance(), close = advance();
					result = b.emitEmptyExpr(spanTo(spanOf(open), close));
					parsedAsExpr = true;
				} else {
					try {
						result = parseExpressionBranch();
						parsedAsExpr = true;
					} catch (_:CompileError) {}
				}
				if (parsedAsExpr) {
					result = b.emitAnnotatedExpr(Unsafe, result, uStart.merge(b.exprSpanAt(result)));
					match(TokenKind.Semicolon);
					if (check(TokenKind.RightBrace)) {
						b.dropMark(savedBody);
						var end = spanOf(consume(TokenKind.RightBrace));
						var sCount = stmtStack.length - mark;
						var sStart = b.pushPoolStmts(stmtStack, mark);
						return b.emitBlockExpression(sStart, sCount, result, start.merge(end));
					}
					b.dropMark(savedBody);
					stmtStack.push(b.emitExpressionStmt(result, b.exprSpanAt(result)));
					continue;
				}
				position = saved;
				rewindLambdas(savedLambdas);
				b.rewindMark(savedBody);
				stmtStack.truncate(savedStmtLen);
				exprStack.truncate(savedExprLen);
				stmtStack.push(parseStatement());
				continue;
			}
			if (check(TokenKind.LeftBrace)
				&& !(peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Colon)) {
				var result = parseExpressionBranch();
				match(TokenKind.Semicolon);
				if (check(TokenKind.RightBrace)) {
					var end = spanOf(consume(TokenKind.RightBrace));
					var sCount = stmtStack.length - mark;
					var sStart = b.pushPoolStmts(stmtStack, mark);
					return b.emitBlockExpression(sStart, sCount, result, start.merge(end));
				}
				stmtStack.push(b.emitExpressionStmt(result, b.exprSpanAt(result)));
				continue;
			}
			var saved = position,
				startKind = kindOf(current()),
				savedLambdas = lambdaMark(),
				savedBody = b.pushMark(),
				savedStmtLen = stmtStack.length,
				savedExprLen = exprStack.length,
				candidate = tryParseExpression();
			if (candidate != AstExprId.NONE && check(TokenKind.RightBrace)) {
				b.dropMark(savedBody);
				var end = spanOf(consume(TokenKind.RightBrace));
				var sCount = stmtStack.length - mark;
				var sStart = b.pushPoolStmts(stmtStack, mark);
				return b.emitBlockExpression(sStart, sCount, candidate, start.merge(end));
			}
			if (candidate != AstExprId.NONE && (startKind == TokenKind.Identifier || startKind == TokenKind.This)
				&& b.exprKindAt(candidate) != KAssignmentValue && b.exprKindAt(candidate) != KPostfixIncrement
				&& match(TokenKind.Semicolon)) {
				b.dropMark(savedBody);
				stmtStack.push(b.emitExpressionStmt(candidate, b.exprSpanAt(candidate).merge(spanOf(previous()))));
				continue;
			}
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedBody);
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			parseStatements();
			if (recovering && position == saved)
				fail(current(), 'Unexpected ${describeToken(current())}');
		}
		var sCount = stmtStack.length - mark;
		var sStart = b.pushPoolStmts(stmtStack, mark);
		var trailing = trailingBlockResultCol(b, sStart, sCount);
		if (trailing != null) {
			var end = spanOf(consume(TokenKind.RightBrace));
			return b.emitBlockExpression(trailing.start, trailing.count, trailing.result, start.merge(end));
		}
		if (comprehensionValue && check(TokenKind.RightBrace)) {
			var filtered = filteredComprehensionValueCol(b, sStart, sCount, spanTo(start, current()));
			if (filtered != AstExprId.NONE) {
				consume(TokenKind.RightBrace);
				return filtered;
			}
		}
		// A block that always leaves, like `{ log(); throw error; }`, never yields a value.
		if (sCount > 0 && statementTerminatesCol(b, b.poolAt(sStart + sCount - 1))
			&& check(TokenKind.RightBrace)) {
			var lastSpan = b.stmtSpanAt(b.poolAt(sStart + sCount - 1)),
				end = spanOf(consume(TokenKind.RightBrace));
			return b.emitBlockExpression(sStart, sCount, b.emitUnreachable(lastSpan), start.merge(end));
		}
		if (recoveringAtEnd()) {
			var span = spanOf(current());
			recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR,
				"Expression block requires a result expression",
				span));
			return b.emitErrorExpr(span);
		}
		fail(current(), "Expression block requires a result expression");
		return AstExprId.NONE;
	}

	static function trailingBlockResultCol(b:AstBodyBuilder, stmtsStart:Int, stmtsCount:Int):Null<{
		start:Int,
		count:Int,
		result:AstExprId
	}> {
		if (stmtsCount == 0)
			return null;
		var last:AstStmtId = b.poolAt(stmtsStart + stmtsCount - 1);
		return switch b.stmtKindAt(last) {
			case SExpression:
				{start: stmtsStart, count: stmtsCount - 1, result: b.stmtArg0At(last)};
			case SIf:
				var arg2 = b.stmtArg2At(last);
				if (arg2 >= 0)
					return null;
				var meta = b.stmtArg1At(last);
				var tStart = b.poolAt(meta), tCount = b.poolAt(meta + 1);
				var eStart = b.poolAt(meta + 2), eCount = b.poolAt(meta + 3);
				if (eCount == 0)
					return null;
				var trueResult = trailingBlockResultCol(b, tStart, tCount),
					falseResult = trailingBlockResultCol(b, eStart, eCount);
				if (trueResult == null || falseResult == null)
					return null;
				{
					start: stmtsStart,
					count: stmtsCount - 1,
					result: b.emitConditional(b.stmtArg0At(last), blockResultExpressionCol(b, trueResult),
						blockResultExpressionCol(b, falseResult), b.stmtSpanAt(last))
				};
			default: null;
		};
	}

	static function blockResultExpressionCol(b:AstBodyBuilder,
			block:{start:Int, count:Int, result:AstExprId}):AstExprId
		return block.count == 0 ? block.result : b.emitBlockExpression(block.start, block.count, block.result,
			b.stmtSpanAt(b.poolAt(block.start)).merge(b.exprSpanAt(block.result)));

	function parseSwitchExpression(start:SourceSpan):AstExprId {
		var b = activeBuilder;
		// A parenthesized subject is an ordinary grouped expression; see the statement form.
		var prevAllowBraceInit = allowBraceInit;
		allowBraceInit = false;
		var subject = try parseExpr() catch (error:CompileError) {
			allowBraceInit = prevAllowBraceInit;
			throw error;
		};
		allowBraceInit = prevAllowBraceInit;
		consume(TokenKind.LeftBrace);
		var cases:Array<AstBodySwitchExprCase> = [];
		while (match(TokenKind.Case)) {
			var caseStart = spanOf(previous()),
				valCount = parseCasePatterns(),
				valStart = lastSliceStart;
			var guard = parseSwitchGuard();
			consume(TokenKind.Colon);
			var result = parseSwitchExpressionBranch();
			cases.push(new AstBodySwitchExprCase(valStart, valCount, guard, result,
				b.pushExtraSpan(caseStart.merge(b.exprSpanAt(result)))));
		}
		var fallback:AstExprId = AstExprId.NONE;
		if (match(TokenKind.Default)) {
			consume(TokenKind.Colon);
			fallback = parseSwitchExpressionBranch();
		}
		var end = spanOf(consume(TokenKind.RightBrace));
		return parsePostfix(b.emitSwitchExpr(subject, cases, fallback, start.merge(end)));
	}

	/** The comma-separated patterns of one `case`, with `|` alternatives expanded into separate patterns. */
	function parseCasePatterns():Int {
		var b = activeBuilder;
		var mark = exprStack.length;
		patternDepth++;
		try {
			expandPatternAlternativesCol(b, parseExpr(), exprStack);
			while (match(TokenKind.Comma))
				expandPatternAlternativesCol(b, parseExpr(), exprStack);
			patternDepth--;
			var count = exprStack.length - mark;
			lastSliceStart = b.pushPoolExprs(exprStack, mark);
			return count;
		} catch (error:CompileError) {
			patternDepth--;
			exprStack.truncate(mark);
			throw error;
		}
	}

	/** The argument of `value.match(pattern)`, parsed as a case pattern so it may capture. */
	function parseMatchPattern(callee:String):Int {
		patternDepth++;
		try {
			var count = parseCallArguments(callee);
			patternDepth--;
			return count;
		} catch (error:CompileError) {
			patternDepth--;
			throw error;
		}
	}

	static function expandPatternAlternativesCol(b:AstBodyBuilder, pattern:AstExprId, out:Array<AstExprId>):Void {
		switch b.exprKindAt(pattern) {
			case KBitOr:
				expandPatternAlternativesCol(b, b.exprArg0At(pattern), out);
				expandPatternAlternativesCol(b, b.exprArg1At(pattern), out);
			case KArrayLiteral:
				var pStart = b.exprArg0At(pattern), pCount = b.exprArg1At(pattern), span = b.exprSpanAt(pattern);
				var combinations:Array<Array<AstExprId>> = [[]];
				var anyExpanded = false;
				for (i in 0...pCount) {
					var elem:AstExprId = b.poolAt(pStart + i);
					var expanded:Array<AstExprId> = [];
					expandPatternAlternativesCol(b, elem, expanded);
					if (expanded.length != 1 || expanded[0] != elem)
						anyExpanded = true;
					var next:Array<Array<AstExprId>> = [];
					for (combination in combinations)
						for (alternative in expanded) {
							var copy = combination.copy();
							copy.push(alternative);
							next.push(copy);
						}
					combinations = next;
				}
				if (!anyExpanded) {
					out.push(pattern);
					return;
				}
				for (combination in combinations) {
					var start = b.reservePool(combination.length);
					for (i in 0...combination.length)
						b.setPool(start + i, combination[i]);
					out.push(b.emitArrayLiteral(start, combination.length, span));
				}
			case KCall:
				var name = b.stringAt(b.exprArg0At(pattern)),
					argsStart = b.exprArg1At(pattern),
					aux = b.exprAuxAt(pattern),
					argsCount = aux >= 0 ? (aux >> 1) : b.poolAt(~aux),
					refCode = aux >= 0 ? (aux & 1) : b.poolAt(~aux + 1),
					span = b.exprSpanAt(pattern);
				var combinations:Array<Array<AstExprId>> = [[]];
				var anyExpanded = false;
				for (i in 0...argsCount) {
					var arg:AstExprId = b.poolAt(argsStart + i);
					var expanded:Array<AstExprId> = [];
					expandPatternAlternativesCol(b, arg, expanded);
					if (expanded.length != 1 || expanded[0] != arg)
						anyExpanded = true;
					var next:Array<Array<AstExprId>> = [];
					for (combination in combinations)
						for (alternative in expanded) {
							var copy = combination.copy();
							copy.push(alternative);
							next.push(copy);
						}
					combinations = next;
				}
				if (!anyExpanded) {
					out.push(pattern);
					return;
				}
				var ref = b.decodeReference(refCode);
				for (combination in combinations) {
					var start = b.reservePool(combination.length);
					for (i in 0...combination.length)
						b.setPool(start + i, combination[i]);
					out.push(b.emitCall(name, start, combination.length, span, ref));
				}
			case KCapture:
				var name = b.stringAt(b.exprArg0At(pattern)),
					inner:AstExprId = b.exprArg1At(pattern),
					span = b.exprSpanAt(pattern);
				var expanded:Array<AstExprId> = [];
				expandPatternAlternativesCol(b, inner, expanded);
				if (expanded.length == 1 && expanded[0] == inner) {
					out.push(pattern);
					return;
				}
				for (alternative in expanded)
					out.push(b.emitCapture(name, alternative, span));
			case KExtractor:
				var expr:AstExprId = b.exprArg0At(pattern),
					inner:AstExprId = b.exprArg1At(pattern),
					span = b.exprSpanAt(pattern);
				var expanded:Array<AstExprId> = [];
				expandPatternAlternativesCol(b, inner, expanded);
				if (expanded.length == 1 && expanded[0] == inner) {
					out.push(pattern);
					return;
				}
				for (alternative in expanded)
					out.push(b.emitExtractor(expr, alternative, span));
			default:
				out.push(pattern);
		}
	}

	static function appendExpressions(target:Array<AstExpression>, values:Array<AstExpression>):Void
		for (value in values)
			target.push(value);

	/** The patterns `pattern` stands for, one per combination of its alternatives (`A | B`, `Pair(A | B, _)`). */
	public static function expandPatternAlternatives(pattern:AstExpression):Array<AstExpression>
		return switch pattern {
			case BitOr(left, right, _):
				var values = expandPatternAlternatives(left);
				appendExpressions(values, expandPatternAlternatives(right));
				values;
			case ArrayLiteral(elements, span):
				var combinations:Array<Array<AstExpression>> = [[]];
				for (element in elements) {
					var expanded = expandPatternAlternatives(element),
						next:Array<Array<AstExpression>> = [];
					for (combination in combinations)
						for (alternative in expanded) {
							var copy = combination.copy();
							copy.push(alternative);
							next.push(copy);
						}
					combinations = next;
				}
				[for (combination in combinations) ArrayLiteral(combination, span)];
			case Call(name, arguments, span, reference):
				expandCallPattern(name, arguments, span, reference);
			case Capture(name, inner, span):
				[for (alternative in expandPatternAlternatives(inner)) Capture(name, alternative, span)];
			case Extractor(expression, inner, span):
				[for (alternative in expandPatternAlternatives(inner)) Extractor(expression, alternative, span)];
			case _: [pattern];
		};

	static function expandCallPattern(name:String, arguments:Array<AstExpression>, span:SourceSpan,
			reference:Null<AstReference>):Array<AstExpression> {
		var combinations:Array<Array<AstExpression>> = [[]];
		for (argument in arguments) {
			var expanded = expandPatternAlternatives(argument),
				next:Array<Array<AstExpression>> = [];
			for (combination in combinations)
				for (alternative in expanded) {
					var copy = combination.copy();
					copy.push(alternative);
					next.push(copy);
				}
			combinations = next;
		}
		return [for (arguments in combinations) Call(name, arguments, span, reference)];
	}

	/**
	 * `try value catch (e:T) caught` is the block `{ var result; try result = value catch (e:T) result = caught; result }`,
	 * so a `return`, `break` or `continue` in a catch leaves the enclosing function or loop, as in Haxe, and nothing is
	 * allocated for it. The block's expected type is its result local's (`BodyTyper.typeColumnarBlockExpressionId`).
	 */
	function parseTryExpression(start:SourceSpan):AstExprId {
		var b = activeBuilder;
		var result = temporaryName("try"),
			value = parseExpressionBranch(),
			catches:Array<AstBodyCatch> = [],
			end = b.exprSpanAt(value);
		do {
			var catchStart = spanOf(consume(TokenKind.Catch));
			consume(TokenKind.LeftParen);
			var nameToken = consume(TokenKind.Identifier), name = textOf(nameToken);
			// As in Haxe 4.2, `catch (e)` with no type catches Exception, which catches every thrown value.
			var type = match(TokenKind.Colon) ? parseType() : NamedType(StdlibNames.EXCEPTION);
			consume(TokenKind.RightParen);
			var caught = parseExpressionBranch();
			end = b.exprSpanAt(caught);
			var catchSpan = catchStart.merge(end);
			var assignStmt = b.emitAssignment(result, caught, catchSpan);
			catches.push(new AstBodyCatch(b.internString(name), b.pushExtraSpan(spanOf(nameToken)), b.internType(type),
				b.pushPool1(assignStmt), 1, b.pushExtraSpan(catchSpan)));
		} while (check(TokenKind.Catch));
		var span = start.merge(end);
		var declStmt = b.emitUninitializedDecl(result, InferredType, start, start);
		var tryAssign = b.emitAssignment(result, value, b.exprSpanAt(value));
		var tryStmt = b.emitTry(b.pushPool1(tryAssign), 1, catches, span);
		return parsePostfix(b.emitBlockExpression(b.pushPool2(declStmt, tryStmt), 2, b.emitVariable(result, span),
			span));
	}

	function parseSwitchGuard():AstExprId {
		if (!match(TokenKind.If))
			return AstExprId.NONE;
		if (!match(TokenKind.LeftParen))
			return parseExpr();
		var guard = parseExpr();
		consume(TokenKind.RightParen);
		return guard;
	}

	function parseSwitchExpressionBranch():AstExprId {
		if (check(TokenKind.LeftBrace) && !(peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Colon))
			return parseExpressionBranch();
		var b = activeBuilder;
		var mark = stmtStack.length, start = spanOf(current()), lastPosition = -1;
		while (true) {
			// Recovery repairs a missing expression without taking a token (`case 1: f();) default:`): what no turn of the loop takes
			// is an error the enclosing statement's recovery skips.
			if (recovering && position == lastPosition)
				fail(current(), 'Unexpected ${kindOf(current())}');
			lastPosition = position;
			if (atSwitchBranchEnd() && stmtStack.length == mark)
				return b.emitEmptyExpr(spanTo(start, current()));
			if (atSwitchBranchEnd() && stmtStack.length > mark) {
				// Statements that end the branch: it never completes if the last one leaves, else its value is Void.
				var last = stmtStack[stmtStack.length - 1],
					end = b.stmtSpanAt(last),
					sCount = stmtStack.length - mark,
					sStart = b.pushPoolStmts(stmtStack, mark);
				return b.emitBlockExpression(sStart, sCount,
					statementTerminatesCol(b, last) ? b.emitUnreachable(end) : b.emitEmptyExpr(end), start.merge(end));
			}
			if (atStatementOnlyStart()) {
				var statementStart = position;
				parseStatements();
				if (recovering && position == statementStart)
					fail(current(), 'Unexpected ${describeToken(current())}');
				continue;
			}
			if (check(TokenKind.Identifier) && textOf(current()) == "unsafe" && peekKind(1) == TokenKind.LeftBrace) {
				var saved = position,
					savedLambdas = lambdaMark(),
					savedBody = b.pushMark(),
					savedStmtLen = stmtStack.length,
					savedExprLen = exprStack.length;
				var uStart = spanOf(advance()),
					result:AstExprId = AstExprId.NONE,
					parsedAsExpr = false;
				if (peekKind(1) == TokenKind.RightBrace) {
					var open = advance(), close = advance();
					result = b.emitEmptyExpr(spanTo(spanOf(open), close));
					parsedAsExpr = true;
				} else {
					try {
						result = parseExpressionBranch();
						parsedAsExpr = true;
					} catch (_:CompileError) {}
				}
				if (parsedAsExpr) {
					result = b.emitAnnotatedExpr(Unsafe, result, uStart.merge(b.exprSpanAt(result)));
					match(TokenKind.Semicolon);
					if (atSwitchBranchEnd()) {
						b.dropMark(savedBody);
						if (stmtStack.length == mark)
							return result;
						var sCount = stmtStack.length - mark, sStart = b.pushPoolStmts(stmtStack, mark);
						return b.emitBlockExpression(sStart, sCount, result, start.merge(b.exprSpanAt(result)));
					}
					b.dropMark(savedBody);
					stmtStack.push(b.emitExpressionStmt(result, b.exprSpanAt(result)));
					continue;
				}
				position = saved;
				rewindLambdas(savedLambdas);
				b.rewindMark(savedBody);
				stmtStack.truncate(savedStmtLen);
				exprStack.truncate(savedExprLen);
				stmtStack.push(parseStatement());
				continue;
			}
			if (check(TokenKind.LeftBrace)
				&& !(peekKind(1) == TokenKind.Identifier && peekKind(2) == TokenKind.Colon)) {
				var result = parseExpressionBranch();
				match(TokenKind.Semicolon);
				if (atSwitchBranchEnd()) {
					if (stmtStack.length == mark)
						return result;
					var sCount = stmtStack.length - mark, sStart = b.pushPoolStmts(stmtStack, mark);
					return b.emitBlockExpression(sStart, sCount, result, start.merge(b.exprSpanAt(result)));
				}
				stmtStack.push(b.emitExpressionStmt(result, b.exprSpanAt(result)));
				continue;
			}
			var saved = position,
				startKind = kindOf(current()),
				savedLambdas = lambdaMark(),
				savedBody = b.pushMark(),
				savedStmtLen = stmtStack.length,
				savedExprLen = exprStack.length,
				result = tryParseExpression();
			if (result != AstExprId.NONE && match(TokenKind.Semicolon)) {
				if (atSwitchBranchEnd()) {
					b.dropMark(savedBody);
					if (stmtStack.length == mark)
						return result;
					var sCount = stmtStack.length - mark, sStart = b.pushPoolStmts(stmtStack, mark);
					return b.emitBlockExpression(sStart, sCount, result, start.merge(b.exprSpanAt(result)));
				}
				if ((startKind == TokenKind.Identifier || startKind == TokenKind.This)
					&& b.exprKindAt(result) != KAssignmentValue && b.exprKindAt(result) != KPostfixIncrement) {
					b.dropMark(savedBody);
					stmtStack.push(b.emitExpressionStmt(result, b.exprSpanAt(result).merge(spanOf(previous()))));
					continue;
				}
				position = saved;
				rewindLambdas(savedLambdas);
				b.rewindMark(savedBody);
				stmtStack.truncate(savedStmtLen);
				exprStack.truncate(savedExprLen);
				parseStatements();
				continue;
			}
			if (result != AstExprId.NONE && atSwitchBranchEnd()) {
				b.dropMark(savedBody);
				if (stmtStack.length == mark)
					return result;
				var sCount = stmtStack.length - mark, sStart = b.pushPoolStmts(stmtStack, mark);
				return b.emitBlockExpression(sStart, sCount, result, start.merge(b.exprSpanAt(result)));
			}
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedBody);
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			parseStatements();
			if (recovering && position == saved)
				fail(current(), 'Unexpected ${describeToken(current())}');
		}
	}

	function atSwitchBranchEnd():Bool
		return check(TokenKind.Case) || check(TokenKind.Default) || check(TokenKind.RightBrace) || recoveringAtEnd();

	static function statementTerminatesCol(b:AstBodyBuilder, statement:AstStmtId):Bool
		return switch b.stmtKindAt(statement) {
			case SReturn, SReturnVoid, SThrow, SBreak, SContinue: true;
			case SIf:
				var arg2 = b.stmtArg2At(statement);
				if (arg2 >= 0)
					return false;
				var meta = b.stmtArg1At(statement);
				var tStart = b.poolAt(meta), tCount = b.poolAt(meta + 1);
				var eStart = b.poolAt(meta + 2), eCount = b.poolAt(meta + 3);
				tCount > 0 && eCount > 0 && statementTerminatesCol(b, b.poolAt(tStart + tCount - 1))
					&& statementTerminatesCol(b, b.poolAt(eStart + eCount - 1));
			default: false;
		};

	/** Whether the cursor starts what only a statement can be: a `try` that propagates (`try value`) is an expression. */
	function atStatementOnlyStart():Bool
		return switch kindOf(current()) {
			case TokenKind.Var, TokenKind.Return, TokenKind.While, TokenKind.Do, TokenKind.For, TokenKind.Break,
				TokenKind.Continue: true;
			case TokenKind.Try: startsTryCatch();
			default: false;
		};

	/**
	 * Whether the `try` at the cursor begins a `try`/`catch`: a `catch` follows its body at the body's own nesting. Without
	 * one it propagates (`try value`), whose operand ends where a `;`, `,`, a closing bracket, or an `else` or `:` it did
	 * not open ends it. A body that only a statement can begin (`try var x = f() catch ...`) is a `try`/`catch`.
	 */
	function startsTryCatch():Bool {
		switch peekKind(1) {
			case TokenKind.Var, TokenKind.Final, TokenKind.Return, TokenKind.While, TokenKind.Do, TokenKind.For,
				TokenKind.Break, TokenKind.Continue, TokenKind.Defer, TokenKind.Try:
				return true;
			default:
		}
		var depth = 0, conditionals = 0, branches = 0, row = position + 1;
		while (row < tokenCount) {
			var kind = kindAt(row++);
			if (depth > 0) {
				switch kind {
					case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace: depth++;
					case TokenKind.RightParen, TokenKind.RightBracket, TokenKind.RightBrace: depth--;
					default:
				}
				continue;
			}
			switch kind {
				case TokenKind.Catch:
					return true;
				case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace:
					depth++;
				case TokenKind.Semicolon:
					// As in Haxe, a braceless body may end with a semicolon before its `catch`.
					return row < tokenCount && kindAt(row) == TokenKind.Catch;
				case TokenKind.RightParen, TokenKind.RightBracket, TokenKind.RightBrace, TokenKind.Comma, TokenKind.Eof:
					return false;
				case TokenKind.Question:
					if (row < tokenCount && !isUnconditionalPostfixQuestionNext(kindAt(row)))
						conditionals++;
				case TokenKind.Colon:
					if (conditionals-- == 0)
						return false;
				case TokenKind.If:
					branches++;
				case TokenKind.Else:
					if (branches-- == 0)
						return false;
				default:
			}
		}
		return false;
	}

	function tryParseExpression():AstExprId {
		var b = activeBuilder;
		var saved = position,
			savedLambdas = lambdaMark(),
			savedIfStart = statementIfStart,
			savedBody = b.pushMark(),
			savedStmtLen = stmtStack.length,
			savedExprLen = exprStack.length,
			savedTernaryLen = ternaryWhenTrueStarts.length;
		// The caller parses a statement when this fails, so an `if` that opens the expression may be a statement `if`.
		statementIfStart = check(TokenKind.If) ? position : -1;
		try {
			var expression = parseExpr();
			statementIfStart = savedIfStart;
			b.dropMark(savedBody);
			return expression;
		} catch (_:CompileError) {
			statementIfStart = savedIfStart;
			position = saved;
			rewindLambdas(savedLambdas);
			b.rewindMark(savedBody);
			stmtStack.truncate(savedStmtLen);
			exprStack.truncate(savedExprLen);
			ternaryWhenTrueStarts.truncate(savedTernaryLen);
			return AstExprId.NONE;
		}
	}

	function parseEmbeddedText(start:SourceSpan):AstExprId {
		var b = activeBuilder, argument = parseEmbeddedPath("Embed.text", start);
		return b.emitStringLiteral(embeddedReader().read(argument.path, argument.span), argument.span);
	}

	/**
	 * `Embed.hxon("path")` or `Embed.hxon<T>("path")`, from what follows the name: a call of `HxonEmbed.CALL` on the documents
	 * read, which the typer lowers to the constant they write once it knows the type (`HxonTyper`). The call holds their text, so
	 * what is typed from it changes with them.
	 */
	function parseEmbeddedHxon(start:SourceSpan):AstExprId {
		var b = activeBuilder,
			typeArguments = check(TokenKind.Less) ? parseTypeArguments() : null;
		consume(TokenKind.LeftParen);
		var argument = parseEmbeddedPath("Embed.hxon", start),
			span = argument.span,
			reader = embeddedReader(),
			document = HxonEmbed.load(argument.path, span,
				(name, at) -> reader.read(name, at, "Embed.hxon", span.file)),
			mark = exprStack.length;
		for (file in document.files) {
			exprStack.push(b.emitStringLiteral(file.name, span));
			exprStack.push(b.emitStringLiteral(file.text, span));
		}
		var count = exprStack.length - mark,
			call = b.emitCall(HxonEmbed.CALL, b.pushPoolExprs(exprStack, mark), count, span, AstReference.of(false));
		return typeArguments == null ? call : b.emitGenericCall(call, typeArguments, span);
	}

	/** The one literal path of an `Embed` call, from after its "(", and the span of the whole call. */
	function parseEmbeddedPath(caller:String, start:SourceSpan):{path:String, span:SourceSpan} {
		var b = activeBuilder, message = '$caller requires one literal path';
		if (!match(TokenKind.StringLiteral))
			throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, start));
		var argument = parseStringExpressionCol(previous());
		match(TokenKind.Comma);
		if (!match(TokenKind.RightParen))
			throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, start));
		var span = start.merge(spanOf(previous()));
		if (b.exprKindAt(argument) != KStringLiteral)
			throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, span));
		return {path: b.stringAt(b.exprArg0At(argument)), span: span};
	}

	function embeddedReader():compiler.core.EmbeddedText {
		var reader = embedded;
		if (reader == null)
			throw new compiler.core.InternalError("An Embed call requires an EmbeddedText reader");
		return reader;
	}

	function parsePostfix(expression:AstExprId):AstExprId {
		var b = activeBuilder;
		while (true) {
			if (check(TokenKind.Dot) && peekKind(1) == TokenKind.Dot && peekKind(2) == TokenKind.Dot)
				break;
			if (check(TokenKind.Less)) {
				var exprKind = b.exprKindAt(expression);
				var calleeName:Null<String> = exprKind == KVariable ? b.stringAt(b.exprArg0At(expression))
					: exprKind == KMember ? b.stringAt(b.exprArg1At(expression)) : null;
				if (calleeName != null && typeArgumentsAhead()) {
					var typeArguments = parseTypeArguments();
					consume(TokenKind.LeftParen);
					var argCount = parseCallArguments(calleeName), argStart = lastSliceStart;
					var end = spanOf(consume(TokenKind.RightParen));
					// The call its type arguments are written for, spanned as it is without them.
					var call = switch exprKind {
						case KMember:
							var obj:AstExprId = b.exprArg0At(expression);
							b.emitMethodCall(obj, b.stringAt(b.exprArg1At(expression)), argStart, argCount,
								b.exprSpanAt(obj).merge(end));
						case KVariable:
							var start = b.exprSpanAt(expression);
							b.emitCall(b.stringAt(b.exprArg0At(expression)), argStart, argCount,
								new SourceSpan(start.file, start.start, end.end),
								b.decodeReference(b.exprArg1At(expression)));
						default:
							throw new InternalError("A call's type arguments follow a name");
					};
					expression = b.emitGenericCall(call, typeArguments, b.exprSpanAt(call));
					continue;
				}
			}
			if (match(TokenKind.LeftParen)) {
				var isVar = b.exprKindAt(expression) == KVariable;
				var argCount = parseCallArguments(isVar ? b.stringAt(b.exprArg0At(expression)) : ""),
					argStart = lastSliceStart;
				var end = spanOf(consume(TokenKind.RightParen));
				expression = if (isVar) {
					var start = b.exprSpanAt(expression);
					b.emitCall(b.stringAt(b.exprArg0At(expression)), argStart, argCount,
						new SourceSpan(start.file, start.start, end.end), b.decodeReference(b.exprArg1At(expression)));
				} else {
					b.emitClosureCall(expression, argStart, argCount, b.exprSpanAt(expression).merge(end));
				};
				continue;
			}
			if (match(TokenKind.LeftBracket)) {
				var offset = parseExpr(),
					end = spanOf(consume(TokenKind.RightBracket));
				expression = b.emitIndex(expression, offset, b.exprSpanAt(expression).merge(end));
				continue;
			}
			if (match(TokenKind.Dot)) {
				if (missingMemberName())
					break;
				var nameToken = consumeName(), name = textOf(nameToken);
				if (match(TokenKind.LeftParen)) {
					var argCount = name == "match" ? parseMatchPattern(name) : parseCallArguments(name),
						argStart = lastSliceStart;
					var end = spanOf(consume(TokenKind.RightParen));
					expression = b.emitMethodCall(expression, name, argStart, argCount,
						b.exprSpanAt(expression).merge(end));
				} else
					expression = b.emitMember(expression, name, spanTo(b.exprSpanAt(expression), nameToken));
				continue;
			}
			if (match(TokenKind.QuestionDot)) {
				// `value?.` as it is typed, as `value.`.
				if (missingMemberName())
					break;
				var opSpan = spanOf(previous()),
					nameToken = consumeName(),
					name = textOf(nameToken),
					exprSpan = b.exprSpanAt(expression),
					localName = temporaryName("safe-nav"),
					local = b.emitVariable(localName, opSpan),
					decl = b.emitVarDeclaration(localName, null, expression, exprSpan, opSpan),
					stmtStart = b.pushPool1(decl);
				var access:AstExprId, fullSpan:SourceSpan;
				if (check(TokenKind.Less) && typeArgumentsAhead()) {
					var typeArguments = parseTypeArguments();
					consume(TokenKind.LeftParen);
					var argCount = parseCallArguments(name), argStart = lastSliceStart;
					var end = spanOf(consume(TokenKind.RightParen));
					fullSpan = exprSpan.merge(end);
					var call = b.emitMethodCall(local, name, argStart, argCount, fullSpan);
					access = b.emitGenericCall(call, typeArguments, fullSpan);
				} else if (match(TokenKind.LeftParen)) {
					var argCount = name == "match" ? parseMatchPattern(name) : parseCallArguments(name),
						argStart = lastSliceStart;
					var end = spanOf(consume(TokenKind.RightParen));
					fullSpan = exprSpan.merge(end);
					access = b.emitMethodCall(local, name, argStart, argCount, fullSpan);
				} else {
					fullSpan = spanTo(exprSpan, nameToken);
					access = b.emitMember(local, name, fullSpan);
				}
				var cond = b.emitBinary(KEqual, local, b.emitNullLiteral(exprSpan), exprSpan),
					res = b.emitConditional(cond, b.emitNullLiteral(fullSpan), access, fullSpan);
				expression = b.emitBlockExpression(stmtStart, 1, res, fullSpan);
				continue;
			}
			if (check(TokenKind.Question) && isPostfixQuestion()) {
				var qSpan = spanOf(advance());
				expression = b.emitPropagate(expression, b.exprSpanAt(expression).merge(qSpan));
				continue;
			}
			if (atRecordUpdate()) {
				advance();
				expression = parseRecordUpdate(expression);
				continue;
			}
			if (match(TokenKind.Increment) || match(TokenKind.Decrement)) {
				var end = spanOf(previous()),
					delta = kindOf(previous()) == TokenKind.Increment ? 1 : -1;
				expression = b.emitPostfixIncrement(expression, delta, b.exprSpanAt(expression).merge(end));
				break;
			}
			break;
		}
		return expression;
	}

	/**
	 * Whether `with {` follows an expression. `with` is a name everywhere else: no expression is followed by a name and then a
	 * brace, so this takes nothing from code that names a local, a field or a function `with`.
	 */
	inline function atRecordUpdate():Bool
		return check(TokenKind.Identifier) && peekKind(1) == TokenKind.LeftBrace && textOf(current()) == "with";

	/** The `{ field: value, ... }` of `target with { ... }`, written as an object literal is. */
	function parseRecordUpdate(target:AstExprId):AstExprId {
		var b = activeBuilder;
		consume(TokenKind.LeftBrace);
		var outerBraceInit = allowBraceInit;
		allowBraceInit = true;
		var fields:Array<Int>;
		try {
			fields = parseObjectFields();
		} catch (error:CompileError) {
			allowBraceInit = outerBraceInit;
			throw error;
		}
		allowBraceInit = outerBraceInit;
		var end = spanOf(consume(TokenKind.RightBrace));
		return b.emitRecordUpdate(target, poolFields(fields), Math.trunc(fields.length / 3),
			b.exprSpanAt(target).merge(end));
	}

	/** An object literal's `name: value` fields up to its `}`: per field, its name's string, its value and its span. */
	function parseObjectFields():Array<Int> {
		var b = activeBuilder, fields:Array<Int> = [];
		if (check(TokenKind.RightBrace))
			return fields;
		while (true) {
			// As in Haxe, a field may be named by a string, as JSON-shaped data names fields that are keywords: `{"package": p}`.
			var name = check(TokenKind.StringLiteral) ? advance() : consume(TokenKind.Identifier),
				fieldName = kindOf(name) == TokenKind.StringLiteral ? decodeString(textOf(name),
					spanOf(name)) : textOf(name);
			consume(TokenKind.Colon);
			var value = parseAnchoredExpr("{" + fieldName + "}");
			fields.push(b.internString(fieldName));
			fields.push(value);
			fields.push(b.pushExtraSpan(spanOf(name).merge(b.exprSpanAt(value))));
			if (!match(TokenKind.Comma) || check(TokenKind.RightBrace))
				break;
		}
		return fields;
	}

	/** `fields` (`parseObjectFields`) in the body's pool, as one run. */
	function poolFields(fields:Array<Int>):Int {
		var b = activeBuilder, start = b.reservePool(fields.length);
		for (index in 0...fields.length)
			b.setPool(start + index, fields[index]);
		return start;
	}

	/** Tokens that cannot start a ternary `then` expression, so a `?` immediately before one is always postfix `?`. */
	static function isUnconditionalPostfixQuestionNext(kind:TokenKind):Bool
		return switch kind {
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

	/**
	 * Whether the `?` at the current token is postfix error propagation (`expr?`) rather than the start of a ternary
	 * conditional (`cond ? thenExpr : elseExpr`).
	 */
	function isPostfixQuestion():Bool {
		var next = peekKind(1);
		if (isUnconditionalPostfixQuestionNext(next))
			return true;
		var ambiguous = next == TokenKind.Minus || next == TokenKind.LeftParen || next == TokenKind.LeftBracket
			|| (next == TokenKind.Identifier && (textOf(ahead(1)) == "is" || startsSafeCast(1)));
		if (!ambiguous)
			return false;
		var neededColons = countEnclosingTernaryAtSameDepth() + 1;
		var depth = 0, colons = 0, row = position + 1;
		while (row < tokenCount) {
			var kind = kindAt(row++);
			if (depth > 0) {
				switch kind {
					case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace: depth++;
					case TokenKind.RightParen, TokenKind.RightBracket, TokenKind.RightBrace: depth--;
					default:
				}
				continue;
			}
			switch kind {
				case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace:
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

	/** Counts how many enclosing ternary `then` branches are open at the current bracket depth. */
	function countEnclosingTernaryAtSameDepth():Int {
		var count = 0;
		for (startPos in ternaryWhenTrueStarts) {
			var depth = 0, row = startPos + 1, sameDepth = true;
			while (row < position) {
				switch kindAt(row++) {
					case TokenKind.LeftParen, TokenKind.LeftBracket, TokenKind.LeftBrace: depth++;
					case TokenKind.RightParen, TokenKind.RightBracket, TokenKind.RightBrace:
						depth--;
						if (depth < 0) {
							sameDepth = false;
							break;
						}
					default:
				}
			}
			if (sameDepth && depth == 0)
				count++;
		}
		return count;
	}

	/**
	 * Whether the `<` at the current token opens a call's type arguments (`decode<User>(bytes)`): up to its matching `>` it
	 * holds only what types are written with, and `(` follows (docs/design/CALL_TYPE_ARGUMENTS.md). Otherwise it compares.
	 * A parenthesis there is a function type's, so `->` follows its `)`, which keeps `f(x < (y), z > (w))` two comparisons.
	 */
	function typeArgumentsAhead(allowBrace:Bool = false):Bool {
		var depth = 0;
		for (offset in 0...tokenCount - position) {
			var kind = peekKind(offset);
			if (isNameToken(kind))
				continue;
			switch kind {
				case TokenKind.Less:
					depth++;
				case TokenKind.Greater:
					depth--;
					if (depth == 0) {
						var next = peekKind(offset + 1);
						if (next == TokenKind.LeftParen)
							return true;
						if (allowBrace && next == TokenKind.LeftBrace)
							return startsObjectInitializerFieldsAt(offset + 1);
						return false;
					}
				case TokenKind.RightParen:
					if (peekKind(offset + 1) != TokenKind.Arrow)
						return false;
				case TokenKind.Dot, TokenKind.Comma, TokenKind.Arrow, TokenKind.LeftParen, TokenKind.LeftBrace,
					TokenKind.RightBrace, TokenKind.Colon, TokenKind.Question:
				default:
					return false;
			}
		}
		return false;
	}

	function parseType():AstType
		return parseTypeUnit().type;

	function parseTypeUnit():ParsedType {
		if (match(TokenKind.LeftParen)) {
			var arguments = [], flags:Array<Int> = [], hasDecorators = false;
			if (!check(TokenKind.RightParen)) {
				do {
					// `(@:escaping f:() -> Void) -> Void`: an argument the function may keep (ADR 0015);
					// `(@:scoped span:Span<T>) -> Void`: a span it only borrows for the call (ADR 0029).
					var metadata = parseArgumentMetadata(),
						escaping = AstPredicates.marksEscaping(metadata),
						scoped = AstPredicates.marksScoped(metadata);
					// `(...Int)->Int`, `(...values:Int)->Int`: a rest parameter is a `haxe.Rest<T>`, as in Haxe, which does not
					// require it last in a type.
					var rest = matchEllipsis();
					var optional = match(TokenKind.Question);
					var named = false;
					if (check(TokenKind.Identifier) && peekKind(1) == TokenKind.Colon) {
						named = true;
						advance();
						advance();
					}
					var hasMetadata = metadata != null && metadata.length > 0;
					if (hasMetadata || rest || optional || named)
						hasDecorators = true;
					var argument = restType(rest, parseType());
					arguments.push(optional ? NullableType(argument) : argument);
					flags.push((optional ? ArgumentFlags.OPTIONAL : ArgumentFlags.NONE)
						| ((escaping
						|| escapingByDefault)
						? ArgumentFlags.ESCAPING : ArgumentFlags.NONE)
						| (scoped ? ArgumentFlags.SCOPED : ArgumentFlags.NONE));
				} while (match(TokenKind.Comma));
			}
			consume(TokenKind.RightParen);
			if (!match(TokenKind.Arrow)) {
				if (!hasDecorators && arguments.length == 1)
					return new ParsedType(arguments[0], true);
				consume(TokenKind.Arrow);
			}
			var result = parseTypeUnit(), canonicalFlags = ArgumentFlags.canonical(flags);
			return new ParsedType(result.parenthesized ? FunctionType(arguments, result.type,
				canonicalFlags) : chainedFunctionType(arguments, result.type, canonicalFlags), false);
		}
		var optional = match(TokenKind.Question);
		var atomic = parseAtomicType();
		if (optional) {
			consume(TokenKind.Arrow);
			var result = parseTypeUnit(),
				arg = NullableType(atomic),
				flags = [ArgumentFlags.OPTIONAL];
			return new ParsedType(result.parenthesized ? FunctionType([arg], result.type,
				flags) : chainedFunctionType([arg], result.type, flags), false);
		}
		if (match(TokenKind.Arrow)) {
			var result = parseTypeUnit(),
				args = switch atomic {
					case VoidType: [];
					default: [atomic];
				};
			return new ParsedType(result.parenthesized ? FunctionType(args, result.type, []) : chainedFunctionType(args,
				result.type, []), false);
		}
		return new ParsedType(atomic, false);
	}

	/** A structure's `function name(a:A, ?b:B):R` field after its name, as the type `(A, ?B) -> R`. */
	function parseMethodFieldType():AstType {
		consume(TokenKind.LeftParen);
		var arguments = [], flags:Array<Int> = [];
		if (!check(TokenKind.RightParen))
			do {
				var metadata = parseArgumentMetadata(),
					escaping = AstPredicates.marksEscaping(metadata),
					scoped = AstPredicates.marksScoped(metadata),
					optional = match(TokenKind.Question);
				consume(TokenKind.Identifier);
				consume(TokenKind.Colon);
				var argument = parseType();
				arguments.push(optional ? NullableType(argument) : argument);
				flags.push((optional ? ArgumentFlags.OPTIONAL : ArgumentFlags.NONE)
					| ((escaping
					|| escapingByDefault) ? ArgumentFlags.ESCAPING : ArgumentFlags.NONE)
					| (scoped ? ArgumentFlags.SCOPED : ArgumentFlags.NONE));
			} while (match(TokenKind.Comma));
		consume(TokenKind.RightParen);
		consume(TokenKind.Colon);
		return FunctionType(arguments, parseType(), ArgumentFlags.canonical(flags));
	}

	static function chainedFunctionType(arguments:Array<AstType>, result:AstType, flags:Array<Int>):AstType
		return switch result {
			case FunctionType(nextArguments, finalResult, nextFlags):
				FunctionType(arguments.concat(nextArguments), finalResult,
					ArgumentFlags.canonical([
						for (index in 0...arguments.length)
							ArgumentFlags.flag(flags, index)
					].concat(nextFlags)));
			default: FunctionType(arguments, result, flags);
		};

	function parseAtomicType():AstType {
		if (recovering && isExpressionTerminator(kindOf(current()))) {
			var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
			recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected type", span));
			return ErrorType(span);
		}
		if (match(TokenKind.LeftBrace)) {
			var fields = [];
			while (!check(TokenKind.RightBrace)) {
				var optional = false;
				var isFinal = false, readOnly = false;
				var readAccess:Null<AstFieldAccess> = null, writeAccess:Null<AstFieldAccess> = null;
				var metadata = parseMetadata();
				for (entry in metadata)
					if (entry.name == "optional")
						optional = true;
				while (check(TokenKind.Question) || check(TokenKind.Final) || check(TokenKind.Var))
					if (match(TokenKind.Question)) {
						if (optional)
							fail(previous(), "Duplicate optional field marker");
						optional = true;
					} else if (match(TokenKind.Final))
						isFinal = true;
					else
						advance();
				// A `function` field is a method: read-only, as a `(default, null)` field of its function type is.
				var method = match(TokenKind.Function);
				if (method)
					{
					isFinal = true;
					readOnly = true;
				}
				var name = consume(TokenKind.Identifier);
				var type:AstType;
				if (method)
					type = parseMethodFieldType();
				else {
					if (match(TokenKind.LeftParen)) {
						if (isFinal)
							fail(name, 'Final structure field "${textOf(name)}" cannot declare property accessors');
						var read = parseFieldAccess();
						consume(TokenKind.Comma);
						var write = parseFieldAccess();
						consume(TokenKind.RightParen);
						if (read == SetAccess)
							fail(name, 'Invalid read access mode "set" on structure field "${textOf(name)}"');
						if (write == GetAccess)
							fail(name, 'Invalid write access mode "get" on structure field "${textOf(name)}"');
						if (read != DefaultAccess)
							readAccess = read;
						if (write != DefaultAccess)
							writeAccess = write;
						if (write == NullAccess || write == NeverAccess) {
							isFinal = true;
							readOnly = true;
						}
					}
					consume(TokenKind.Colon);
					type = parseType();
				}
				fields.push({
					name: textOf(name),
					type: type,
					optional: optional,
					isFinal: isFinal,
					readOnly: readOnly ? true : null,
					readAccess: readAccess,
					writeAccess: writeAccess,
					metadata: metadata,
					span: spanBetween(name, previous())
				});
				if (!match(TokenKind.Comma))
					match(TokenKind.Semicolon);
			}
			consume(TokenKind.RightBrace);
			return AnonymousType(fields);
		}
		if (match(TokenKind.TypeInt))
			return IntType;
		if (match(TokenKind.TypeBool))
			return BoolType;
		if (match(TokenKind.TypeFloat))
			return FloatType;
		if (match(TokenKind.TypeString))
			return StringType;
		if (match(TokenKind.Void))
			return VoidType;
		if (check(TokenKind.Identifier))
			if (textOf(current()) == "Array") {
				advance();
				consume(TokenKind.Less);
				var element = parseType();
				consume(TokenKind.Greater);
				return ArrayType(element);
			} else if (textOf(current()) == "Map") {
				advance();
				consume(TokenKind.Less);
				var key = parseType();
				consume(TokenKind.Comma);
				var value = parseType();
				consume(TokenKind.Greater);
				return MapType(key, value);
			} else if (textOf(current()) == "Null") {
				advance();
				consume(TokenKind.Less);
				var element = parseType();
				consume(TokenKind.Greater);
				return NullableType(element);
			}
		var name = parseQualifiedName();
		if (check(TokenKind.Less) && peekKind(1) == TokenKind.StringLiteral) {
			advance();
			var tag = consume(TokenKind.StringLiteral),
				value = decodeString(textOf(tag), spanOf(tag));
			consume(TokenKind.Greater);
			return NativeAbstractType(name, value);
		}
		if (match(TokenKind.Less)) {
			var arguments = [];
			do arguments.push(parseType()) while (match(TokenKind.Comma));
			consume(TokenKind.Greater);
			return AppliedType(name, arguments);
		}
		return switch widthAlias(name) {
			case "Int": IntType;
			case "Float": FloatType;
			default: NamedType(name);
		};
	}

	/** `Int` for `Int32` and `Float` for `Float64`, the names of those types at their width (ADR 0024); null for any other. */
	public static function widthAlias(name:String):Null<String>
		return switch name {
			case "Int32": "Int";
			case "Float64": "Float";
			default: null;
		};

	function failType(message:String):AstType
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, spanOf(current())));

	function parseStatementOrBlock():Int {
		var b = activeBuilder;
		var mark = stmtStack.length;
		if (!match(TokenKind.LeftBrace)) {
			if (check(TokenKind.Defer))
				fail(current(), "A defer statement requires an enclosing block");
			if (check(TokenKind.Identifier) && textOf(current()) == "scoped" && peekKind(1) == TokenKind.Var)
				fail(current(), "A scoped binding requires an enclosing block");
			parseStatements();
			var count = stmtStack.length - mark;
			lastSliceStart = b.pushPoolStmts(stmtStack, mark);
			return count;
		}
		while (!check(TokenKind.RightBrace) && !check(TokenKind.Eof)) {
			var statementStart = position;
			parseStatements();
			if (recovering && position == statementStart)
				fail(current(), 'Unexpected ${describeToken(current())}');
		}
		consume(TokenKind.RightBrace);
		var count = stmtStack.length - mark;
		lastSliceStart = b.pushPoolStmts(stmtStack, mark);
		return count;
	}

	function statementEndCol(start:Int, count:Int):SourceSpan
		return count == 0 ? spanOf(previous()) : activeBuilder.stmtSpanAt(activeBuilder.poolAt(start + count - 1));

	function statementEnd(statements:Array<AstStatement>):SourceSpan
		return statements.length == 0 ? spanOf(previous()) : statementSpan(statements[statements.length - 1]);

	inline function match(kind:TokenKind):Bool {
		if (tokens.kind(current()) != kind)
			return false;
		position++;
		return true;
	}

	function consume(kind:TokenKind):TokenId {
		var token = current();
		if (tokens.kind(token) == kind) {
			position++;
			return token;
		}
		if (recovering && canInsert(kind))
			return insertMissing(kind);
		fail(token, 'Expected $kind, got ${tokens.kind(token)}');
		return token;
	}

	/**
	 * Whether recovery repairs a member access whose name is missing (`value.` as it is typed): the access is left out, and the
	 * value before the dot is what the expression is.
	 */
	function missingMemberName():Bool {
		if (!recovering || (!isExpressionTerminator(kindOf(current())) && !isStatementKeyword(kindOf(current()))))
			return false;
		var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
		recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected member name",
			span));
		return true;
	}

	function recoveringAtEnd():Bool
		return recovering && check(TokenKind.Eof);

	/** Whether a declaration of a local follows, which no expression holds: where what is being typed has ended. */
	function declaresNext():Bool
		return check(TokenKind.Var) || check(TokenKind.Final);

	function canInsert(kind:TokenKind):Bool
		return switch kind {
			case TokenKind.Semicolon:
				check(TokenKind.RightBrace) || check(TokenKind.Eof) || isTopLevelStart(current()) || declaresNext();
			case TokenKind.RightParen:
				check(TokenKind.LeftBrace)
					|| check(TokenKind.Colon)
					|| check(TokenKind.Semicolon)
					|| check(TokenKind.Arrow)
					|| check(TokenKind.RightBrace)
					|| declaresNext()
					|| check(TokenKind.Eof);
			case TokenKind.RightBracket:
				check(TokenKind.Assign)
					|| check(TokenKind.Semicolon)
					|| check(TokenKind.Comma)
					|| check(TokenKind.RightParen)
					|| check(TokenKind.RightBrace)
					|| declaresNext()
					|| check(TokenKind.Eof);
			case TokenKind.Colon, TokenKind.LeftBrace:
				check(TokenKind.Eof);
			case TokenKind.RightBrace:
				check(TokenKind.Eof);
			default: false;
		};

	/** A token recovery inserts, which the cursor never reaches: an id past the source's tokens. */
	function insertMissing(kind:TokenKind):TokenId {
		var replacement = tokenText(kind),
			span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
		recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR,
			'Expected $kind, got ${kindOf(current())}', span,
			compiler.core.Diagnostic.DiagnosticSeverity.Error,
			[
				{
					id: "insert-" + replacement,
					title: 'Insert "$replacement"',
					edits: [{span: span, replacement: replacement}]
				}
			]));
		inserted.push(new Token(kind, replacement, span));
		return TokenId.ofRow(tokenCount + inserted.length - 1);
	}

	function missingFunctionBody():Void {
		var span = new SourceSpan(spanOf(current()).file, startOf(current()), startOf(current()));
		recordRecoveryDiagnostic(new compiler.core.Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Expected function body",
			span,
			compiler.core.Diagnostic.DiagnosticSeverity.Error, [
				{id: "insert-function-body", title: "Insert function body", edits: [{span: span, replacement: " {}"}]}
			]));
	}

	function recordRecoveryDiagnostic(diagnostic:compiler.core.Diagnostic):Void {
		// A part parsed again after a rewind reports its error again.
		for (known in recoveryDiagnostics)
			if (known.span.start == diagnostic.span.start && known.message == diagnostic.message)
				return;
		if (recoveryDiagnostics.length < MAX_RECOVERY_DIAGNOSTICS)
			recoveryDiagnostics.push(diagnostic);
	}

	static function tokenText(kind:TokenKind):String
		return switch kind {
			case TokenKind.Semicolon: ";";
			case TokenKind.RightParen: ")";
			case TokenKind.RightBracket: "]";
			case TokenKind.Colon: ":";
			case TokenKind.LeftBrace: "{";
			case TokenKind.RightBrace: "}";
			default: "";
		};

	function consumeName():TokenId {
		if (!isNameToken(kindOf(current())))
			fail(current(), 'Expected name, got ${kindOf(current())}');
		return advance();
	}

	function expressionEndCol(expression:AstExprId):SourceSpan {
		var b = activeBuilder;
		if (match(TokenKind.Semicolon))
			return spanOf(previous());
		// As in Haxe, an expression whose last token closes a brace needs no semicolon: `var x = try f() catch (e:Dynamic) { 0; }`; nor does
		// one whose last token ended a statement, as an arrow function with a loop body does: `var f = () -> for (x in xs) g(x);`.
		if (isBracedExpressionCol(b, expression)
			|| kindOf(previous()) == TokenKind.RightBrace
			|| kindOf(previous()) == TokenKind.Semicolon
			|| (tryBodyDepth > 0 && check(TokenKind.Catch)))
			return b.exprSpanAt(expression);
		// `if (c) a else b`: the `then` branch needs no semicolon before its `else`.
		if (check(TokenKind.Else))
			return b.exprSpanAt(expression);
		return spanOf(consume(TokenKind.Semicolon));
	}

	static function isBracedExpressionCol(b:AstBodyBuilder, expression:AstExprId):Bool
		return switch b.exprKindAt(expression) {
			case KSwitchExpression, KBlockExpression: true;
			case KConditional: isBracedExpressionCol(b, b.exprArg1At(expression))
				|| isBracedExpressionCol(b, b.exprAuxAt(expression));
			default: false;
		};

	function expressionEnd(expression:AstExpression):SourceSpan {
		if (match(TokenKind.Semicolon))
			return spanOf(previous());
		if (isBracedExpression(expression)
			|| kindOf(previous()) == TokenKind.RightBrace
			|| kindOf(previous()) == TokenKind.Semicolon
			|| (tryBodyDepth > 0 && check(TokenKind.Catch)))
			return expressionSpan(expression);
		if (check(TokenKind.Else))
			return expressionSpan(expression);
		return spanOf(consume(TokenKind.Semicolon));
	}

	static function isBracedExpression(expression:AstExpression):Bool
		return switch expression {
			case SwitchExpression(_, _, _, _), BlockExpression(_, _, _): true;
			case Conditional(_, whenTrue, whenFalse, _): isBracedExpression(whenTrue) || isBracedExpression(whenFalse);
			default: false;
		};

	static function isNameToken(kind:TokenKind):Bool {
		return switch kind {
			case TokenKind.Identifier, TokenKind.TypeInt, TokenKind.TypeBool, TokenKind.TypeFloat, TokenKind.TypeString,
				TokenKind.Void: true;
			default:
				false;
		};
	}

	inline function check(kind:TokenKind):Bool
		return tokens.kind(current()) == kind;

	function advance():TokenId
		return TokenId.ofRow(position++);

	inline function current():TokenId
		return TokenId.ofRow(position);

	/** The token `offset` tokens ahead of the cursor. */
	inline function ahead(offset:Int):TokenId
		return TokenId.ofRow(position + offset);

	function peekKind(offset:Int):TokenKind
		return position + offset < tokenCount ? tokens.kind(ahead(offset)) : TokenKind.Eof;

	inline function kindAt(row:Int):TokenKind
		return tokens.kind(TokenId.ofRow(row));

	function previous():TokenId
		return TokenId.ofRow(position - 1);

	function spanOf(token:TokenId):SourceSpan
		return token.row < tokenCount ? tokens.span(token) : inserted[token.row - tokenCount].span;

	function textOf(token:TokenId):String
		return token.row < tokenCount ? tokens.text(token) : inserted[token.row - tokenCount].text;

	function kindOf(token:TokenId):TokenKind
		return token.row < tokenCount ? tokens.kind(token) : inserted[token.row - tokenCount].kind;

	/** Where `token` starts and ends: offsets of a source token, without making its span. */
	function startOf(token:TokenId):Int
		return token.row < tokenCount ? tokens.start(token) : inserted[token.row - tokenCount].span.start;

	function endOf(token:TokenId):Int
		return token.row < tokenCount ? tokens.end(token) : inserted[token.row - tokenCount].span.end;

	/** The file of the tokens. */
	function fileOf(token:TokenId):SourceFile
		return token.row < tokenCount ? tokens.file : inserted[token.row - tokenCount].span.file;

	/** `spanOf(first).merge(spanOf(last))`, without making either token's span. */
	function spanBetween(first:TokenId, last:TokenId):SourceSpan {
		var start = startOf(first), end = endOf(last);
		return new SourceSpan(fileOf(first), start < startOf(last) ? start : startOf(last),
			end > endOf(first) ? end : endOf(first));
	}

	/** `start.merge(spanOf(last))`, without making the token's span. */
	function spanTo(start:SourceSpan, last:TokenId):SourceSpan {
		var from = startOf(last), to = endOf(last);
		return new SourceSpan(start.file, start.start < from ? start.start : from, start.end > to ? start.end : to);
	}

	/** `spanOf(first).merge(span)`, without making the token's span. */
	function spanFrom(first:TokenId, span:SourceSpan):SourceSpan {
		var from = startOf(first), to = endOf(first);
		return new SourceSpan(fileOf(first), from < span.start ? from : span.start, to > span.end ? to : span.end);
	}

	function fail(token:TokenId, message:String):Void
		failAt(spanOf(token), message);

	function failAt(span:SourceSpan, message:String):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, span));

	/**
	 * The literal `token` (after a `-` when `negative`) is: an `Int` within the 32-bit range, which a hexadecimal literal
	 * reads unsigned, and an `Int64` beyond it (ADR 0019). A hexadecimal literal of up to 64 bits is those bits, as a
	 * `UInt64` takes them.
	 */
	function integerLiteralCol(token:TokenId, negative:Bool, span:SourceSpan):AstExprId {
		var b = activeBuilder;
		var bitLiteral = isHexIntegerToken(token) || isBinaryIntegerToken(token),
			limit = bitLiteral && !negative ? UINT32_MAX : negative ? INT32_MAGNITUDE_MIN : INT32_MAX,
			magnitude = parseIntegerMagnitude(token),
			signed = negative ? Int64.neg(magnitude) : magnitude;
		if (Int64.compare(magnitude, ZERO) < 0) {
			if (negative)
				fail(token, 'Integer literal "-${textOf(token)}" is outside the supported range');
			return b.emitInt64Literal(magnitude.high, magnitude.low, span);
		}
		if (Int64.compare(magnitude, limit) > 0)
			return b.emitInt64Literal(signed.high, signed.low, span);
		if (bitLiteral && !negative && Int64.compare(signed, INT32_MAX) > 0)
			return b.emitHexBitsLiteral(Int64.toInt(Int64.sub(signed, UINT32_RANGE)), span);
		return b.emitIntLiteral(Int64.toInt(signed), span);
	}

	static final ZERO = Int64.ofInt(0);
	static final INT32_MAX = Int64.ofInt(0x7FFFFFFF);
	static final INT32_MAGNITUDE_MIN = Int64.make(0, 0x80000000);
	static final UINT32_MAX = Int64.make(0, 0xFFFFFFFF);
	static final UINT32_RANGE = Int64.make(1, 0);

	/** The greatest value a decimal literal's digits may reach before one more, which keeps the next within 64 bits. */
	static final DECIMAL_STEP_LIMIT = Int64.make(0x0CCCCCCC, 0xCCCCCCCC);

	function isHexIntegerToken(token:TokenId):Bool
		return textOf(token).startsWith("0x") || textOf(token).startsWith("0X");

	function isBinaryIntegerToken(token:TokenId):Bool
		return textOf(token).startsWith("0b") || textOf(token).startsWith("0B");

	/**
	 * The value of the digits of `token`, decimal, hexadecimal, or binary, read in place. A hexadecimal or binary literal of
	 * up to 64 bits is those bits, so its magnitude may be negative; a decimal one beyond the signed 64-bit range is outside it.
	 */
	function parseIntegerMagnitude(token:TokenId):Int64 {
		var hexadecimal = isHexIntegerToken(token),
			binary = isBinaryIntegerToken(token),
			normalized = normalizeNumericLiteral(textOf(token)),
			value = ZERO;
		for (index in (hexadecimal || binary ? 2 : 0)...normalized.byteLength()) {
			var code = normalized.utf8Bytes().get(index);
			if (binary) {
				if (Int64.compare(Int64.ushr(value, 63), ZERO) != 0)
					fail(token, 'Integer literal "${textOf(token)}" is outside the supported range');
				value = Int64.or(Int64.shl(value, 1), Int64.ofInt(code - "0".code));
			} else if (hexadecimal) {
				var digit = (code >= "0".code
					&& code <= "9".code) ? code - "0".code : (code >= "A".code
					&& code <= "F".code) ? code - "A".code + 10 : code - "a".code + 10;
				if (Int64.compare(Int64.ushr(value, 60), ZERO) != 0)
					fail(token, 'Integer literal "${textOf(token)}" is outside the supported range');
				value = Int64.or(Int64.shl(value, 4), Int64.ofInt(digit));
			} else {
				var digit = code - "0".code;
				if (Int64.compare(value, DECIMAL_STEP_LIMIT) > 0)
					fail(token, 'Integer literal "${textOf(token)}" is outside the supported range');
				value = Int64.add(Int64.mul(value, Int64.ofInt(10)), Int64.ofInt(digit));
				// Past the limit's last step only 9223372036854775808 and 9223372036854775809 wrap, to below zero.
				if (Int64.compare(value, ZERO) < 0)
					fail(token, 'Integer literal "${textOf(token)}" is outside the supported range');
			}
		}
		return value;
	}

	static inline function normalizeNumericLiteral(value:String):String
		return value.replace("_", "");

	function parseKeyPathLiteralCol(start:SourceSpan):AstExprId {
		var name = parseQualifiedName(), root:AstType = NamedType(name), fields:Array<String> = [];
		if (match(TokenKind.Less)) {
			var arguments:Array<AstType> = [];
			do arguments.push(parseType()) while (match(TokenKind.Comma));
			consume(TokenKind.Greater);
			root = AppliedType(name, arguments);
			while (match(TokenKind.Dot))
				fields.push(textOf(consume(TokenKind.Identifier)));
		}
		return activeBuilder.emitKeyPathLiteral(root, fields, spanTo(start, previous()));
	}

	function isUnitDeclarationStart():Bool
		return check(TokenKind.Identifier) && textOf(current()) == "unit"
			&& (peekKind(1) == TokenKind.Identifier || peekKind(1) == TokenKind.In)
			&& peekKind(2) == TokenKind.Assign;

	public static function splitQuantityLiteral(text:String):{spelling:String, suffix:String} {
		var index = 0, length = text.byteLength();
		while (index < length) {
			var code = text.utf8Bytes().get(index);
			if ((code >= "0".code && code <= "9".code) || code == "_".code)
				index++;
			else
				break;
		}
		if (index + 1 < length && text.utf8Bytes().get(index) == ".".code) {
			var next = text.utf8Bytes().get(index + 1);
			if (next >= "0".code && next <= "9".code) {
				index++;
				while (index < length) {
					var code = text.utf8Bytes().get(index);
					if ((code >= "0".code && code <= "9".code) || code == "_".code)
						index++;
					else
						break;
				}
			}
		}
		if (index + 1 < length) {
			var exp = text.utf8Bytes().get(index);
			if (exp == "e".code || exp == "E".code) {
				var next = text.utf8Bytes().get(index + 1);
				if ((next >= "0".code && next <= "9".code) || next == "+".code || next == "-".code) {
					index++;
					if (next == "+".code || next == "-".code)
						index++;
					while (index < length) {
						var code = text.utf8Bytes().get(index);
						if ((code >= "0".code && code <= "9".code) || code == "_".code)
							index++;
						else
							break;
					}
				}
			}
		}
		return {
			spelling: text.utf8Bytes().slice(0, index),
			suffix: text.utf8Bytes().slice(index, length)
		};
	}

	public static function expressionSpan(expression:AstExpression):SourceSpan
		return switch expression {
			case AnnotatedExpression(_, _, span): span;
			case IntegerLiteral(_, span), HexBitsLiteral(_, span), Int64Literal(_, span), FloatLiteral(_, span),
				QuantityLiteral(_, _, span),
				StringLiteral(_, span),
				BoolLiteral(_, span),
				NullLiteral(span), Unreachable(span),
				EmptyExpression(span), ErrorExpression(span), Variable(_, span), TemporaryVariable(_, span),
				DeclaredVariable(_, _, span),
				Member(_, _, span),
				Add(_, _, span),
				Sub(_, _, span), Mul(_, _, span),
				Div(_, _, span), Mod(_, _, span), BitAnd(_, _, span), BitXor(_, _, span), BitOr(_, _, span),
				ShiftLeft(_, _, span), ShiftRight(_, _, span),
				UnsignedShiftRight(_, _, span), Negate(_, span), Less(_, _, span), LessEqual(_, _, span),
				Greater(_, _, span), GreaterEqual(_, _, span),
				Equal(_, _, span), NotEqual(_, _, span), Not(_, span), Call(_, _, span), ClosureCall(_, _, span),
				MethodCall(_, _, _, span), GenericCall(_, _, span), New(_, _, span),
				NewGeneric(_, _, _, span), NativeLayoutQuery(_, _, _, span), KeyPathLiteral(_, _, span),
				NewArray(_, _, span), NewMap(_, _, span), Index(_, _, span),
				PostfixIncrement(_, _, span), AssignmentValue(_, span), Lambda(_, _, _, span), And(_, _, span),
				Or(_, _, span), Conditional(_, _, _, span), BlockExpression(_, _, span),
				ThrowExpression(_, span), Propagate(_, span), Await(_, span), BreakExpression(span),
				ContinueExpression(span),
				SwitchExpression(_, _, _, span), Cast(_, _, span), CheckType(_, _, span), IsType(_, _, span),
				SafeCast(_, _, span),
				TextOf(_, span),
				Capture(_, _, span), Extractor(_, _, span), Spread(_, span), NamedArgument(_, _, span),
				DefaultArgument(span): span;
			case ObjectLiteral(_, span), ObjectInitializer(_, _, span), ArrayLiteral(_, span), MapLiteral(_, span),
				ArrayComprehension(_, _, _, _, _, _, span, _, _),
				MapComprehension(_, _, _, _, _, _, span, _, _), Range(_, _, span): span;
		}

	/** The text of a quoted literal, with escapes decoded. Runs between escapes are copied whole: appending one character at a time made a long literal quadratic. */
	static function decodeString(text:String, span:SourceSpan):String {
		var end = text.byteLength() - 1, escapeAt = byteFrom(text, "\\".code, 1, end);
		if (escapeAt == end)
			return text.utf8Bytes().slice(1, end);
		var out = new StringBuilder(), start = 1;
		while (escapeAt < end) {
			out.append(text.utf8Bytes().slice(start, escapeAt));
			var escape = readEscape(text, escapeAt + 1, end, span);
			out.append(escape.value);
			start = escape.next;
			escapeAt = byteFrom(text, "\\".code, start, end);
		}
		if (start < end)
			out.append(text.utf8Bytes().slice(start, end));
		return out.toString();
	}

	/**
	 * Decodes the escape whose character after the backslash is at `index`; `end` bounds the literal's content.
	 * Besides the single-character escapes it reads `\xHH`, `\uHHHH`, `\u{H...}` and three-digit octal `\NNN`
	 * (first digit 0-3) as Unicode code points, and joins a `\uD83D\uDE00` surrogate pair into one character.
	 * Any other escaped character stands for itself.
	 */
	static function readEscape(text:String, index:Int, end:Int, span:SourceSpan):{value:String, next:Int} {
		if (index >= end)
			return {value: "\\", next: index};
		switch text.utf8Bytes().get(index) {
			case "n".code:
				return {value: "\n", next: index + 1};
			case "r".code:
				return {value: "\r", next: index + 1};
			case "t".code:
				return {value: "\t", next: index + 1};
			case "x".code:
				var code = hexDigits(text, index + 1, 2, end);
				if (code < 0)
					invalidEscape("\\x needs two hexadecimal digits", span);
				return {value: codePointString(code, span), next: index + 3};
			case "u".code:
				if (index + 1 < end && text.utf8Bytes().get(index + 1) == "{".code) {
					var close = byteFrom(text, "}".code, index + 2, end);
					if (close >= end || close == index + 2 || close - index - 2 > 6)
						invalidEscape("\\u{...} needs one to six hexadecimal digits", span);
					var braced = hexDigits(text, index + 2, close - index - 2, end);
					if (braced < 0)
						invalidEscape("\\u{...} needs one to six hexadecimal digits", span);
					return {value: codePointString(braced, span), next: close + 1};
				}
				var unit = hexDigits(text, index + 1, 4, end);
				if (unit < 0)
					invalidEscape("\\u needs four hexadecimal digits", span);
				if (unit >= 0xD800 && unit <= 0xDBFF && index + 6 < end && text.utf8Bytes().get(index + 5) == "\\".code
					&& text.utf8Bytes().get(index + 6) == "u".code) {
					var low = hexDigits(text, index + 7, 4, end);
					if (low >= 0xDC00 && low <= 0xDFFF)
						return {
							value: codePointString(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00), span),
							next: index + 11
						};
				}
				return {value: codePointString(unit, span), next: index + 5};
			case "0".code, "1".code, "2".code, "3".code:
				var octal = 0, digits = 0;
				while (digits < 3 && index + digits < end) {
					var digit = text.utf8Bytes().get(index + digits) - "0".code;
					if (digit < 0 || digit > 7)
						break;
					octal = octal * 8 + digit;
					digits++;
				}
				if (digits != 3)
					invalidEscape("an octal escape needs three digits", span);
				return {value: codePointString(octal, span), next: index + 3};
			default:
				// Any other character stands for itself, whole.
				var next = index + 1;
				while (next < end && text.utf8Bytes().get(next) & 0xC0 == 0x80)
					next++;
				return {value: text.utf8Bytes().slice(index, next), next: next};
		}
	}

	/** The value of exactly `count` hexadecimal digits at `start`, or -1 when they are not all there. */
	static function hexDigits(text:String, start:Int, count:Int, end:Int):Int {
		if (count <= 0 || start + count > end)
			return -1;
		var value = 0;
		for (offset in 0...count) {
			var code = text.utf8Bytes().get(start + offset), digit = -1;
			if (code >= "0".code && code <= "9".code)
				digit = code - "0".code;
			else if (code >= "a".code && code <= "f".code)
				digit = code - "a".code + 10;
			else if (code >= "A".code && code <= "F".code)
				digit = code - "A".code + 10;
			if (digit < 0)
				return -1;
			value = value * 16 + digit;
		}
		return value;
	}

	/** Where the first byte `byte` from `from` on is, before `end`; `end` when there is none. */
	static function byteFrom(text:String, byte:Int, from:Int, end:Int):Int {
		while (from < end && text.utf8Bytes().get(from) != byte)
			from++;
		return from < end ? from : end;
	}

	/** One Unicode code point as a string, encoded as UTF-8 so it reads the same on every host. */
	static function codePointString(code:Int, span:SourceSpan):String {
		if (code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF))
			invalidEscape("U+" + Format.hex(code, 4).toUpperCase() + " is not a Unicode scalar value", span);
		// HashLink strings are NUL-terminated and cannot hold one; fail here, at the literal, not when the module is written.
		if (code == 0)
			invalidEscape("a String cannot contain NUL (U+0000); use Bytes for binary data", span);
		var bytes = new std.bytes.BytesBuffer();
		if (code < 0x80)
			bytes.writeByte(code);
		else if (code < 0x800) {
			bytes.writeByte(0xC0 | (code >> 6));
			bytes.writeByte(0x80 | (code & 0x3F));
		} else if (code < 0x10000) {
			bytes.writeByte(0xE0 | (code >> 12));
			bytes.writeByte(0x80 | ((code >> 6) & 0x3F));
			bytes.writeByte(0x80 | (code & 0x3F));
		} else {
			bytes.writeByte(0xF0 | (code >> 18));
			bytes.writeByte(0x80 | ((code >> 12) & 0x3F));
			bytes.writeByte(0x80 | ((code >> 6) & 0x3F));
			bytes.writeByte(0x80 | (code & 0x3F));
		}
		return bytes.getBytes().toString();
	}

	@:noReturn
	static function invalidEscape(message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.LEXICAL_ERROR, 'Invalid escape sequence: $message', span));

	function parseStringExpressionCol(token:TokenId):AstExprId {
		var b = activeBuilder;
		var text = textOf(token);
		if (!text.startsWith("'") || !text.contains("$"))
			return b.emitStringLiteral(decodeString(text, spanOf(token)), spanOf(token));
		var parts:Array<AstExprId> = [], literal = new StringBuilder(), index = 1, end = text.byteLength() - 1;
		while (index < end) {
			var character = text.utf8Bytes().get(index);
			if (character == "\\".code) {
				var escape = readEscape(text, index + 1, end, spanOf(token));
				literal.append(escape.value);
				index = escape.next;
				continue;
			}
			if (character != "$".code) {
				var next = index + 1;
				while (next < end && text.utf8Bytes().get(next) != "\\".code && text.utf8Bytes().get(next) != "$".code)
					next++;
				literal.append(text.utf8Bytes().slice(index, next));
				index = next;
				continue;
			}
			if (index + 1 < end && text.utf8Bytes().get(index + 1) == "$".code) {
				literal.append("$");
				index += 2;
				continue;
			}
			if (index + 1 >= end || (text.utf8Bytes().get(index + 1) != "{".code
				&& !isInterpolationIdentifierStart(text.utf8Bytes().get(index + 1)))) {
				literal.append("$");
				index++;
				continue;
			}
			appendStringLiteralCol(b, parts, literal.toString(), spanOf(token));
			literal = new StringBuilder();
			var expressionStart = index + 1, expressionEnd = expressionStart;
			if (expressionStart < end && text.utf8Bytes().get(expressionStart) == "{".code) {
				expressionStart++;
				expressionEnd = interpolationEnd(text, expressionStart, end, spanOf(token));
				index = expressionEnd + 1;
			} else {
				while (expressionEnd < end
					&& isInterpolationIdentifierPart(text.utf8Bytes().get(expressionEnd)))
					expressionEnd++;
				index = expressionEnd;
			}
			var expression = parseInterpolatedExpressionCol(text.utf8Bytes().slice(expressionStart, expressionEnd),
				spanOf(token), expressionStart);
			parts.push(b.emitTextOf(expression, b.exprSpanAt(expression)));
		}
		appendStringLiteralCol(b, parts, literal.toString(), spanOf(token));
		var result = parts[0];
		for (partIndex in 1...parts.length)
			result = b.emitBinary(KAdd, result, parts[partIndex],
				b.exprSpanAt(result).merge(b.exprSpanAt(parts[partIndex])));
		return result;
	}

	static function appendStringLiteralCol(b:AstBodyBuilder, parts:Array<AstExprId>, value:String,
			span:SourceSpan):Void {
		if (!value.isEmpty() || parts.length == 0)
			parts.push(b.emitStringLiteral(value, span));
	}

	/** Where the `}` that closes an interpolated string's `${`, whose expression begins at byte `start`, is. */
	public static function interpolationEnd(text:String, start:Int, end:Int, span:SourceSpan):Int {
		var depth = 1, index = start;
		while (index < end) {
			var code = text.utf8Bytes().get(index),
				next = index + 1 < end ? text.utf8Bytes().get(index + 1) : -1;
			if (code == "/".code && next == "/".code) {
				index += 2;
				while (index < end && text.utf8Bytes().get(index) != "\n".code)
					index++;
				continue;
			}
			if (code == "/".code && next == "*".code) {
				index += 2;
				while (index + 1 < end
					&& !(text.utf8Bytes().get(index) == "*".code
					&& text.utf8Bytes().get(index + 1) == "/".code))
					index++;
				index = index + 2 <= end ? index + 2 : end;
				continue;
			}
			if (code == "\"".code || code == "'".code) {
				var quote = code;
				index++;
				var escaped = false;
				while (index < end) {
					var sc = text.utf8Bytes().get(index),
						sn = index + 1 < end ? text.utf8Bytes().get(index + 1) : -1;
					if (escaped) {
						escaped = false;
						index++;
					} else if (sc == "\\".code) {
						escaped = true;
						index++;
					} else if (quote == "'".code && sc == "$".code && sn == "$".code) {
						index += 2;
					} else if (quote == "'".code && sc == "$".code && sn == "{".code) {
						index = interpolationEnd(text, index + 2, end, span) + 1;
					} else if (sc == quote) {
						index++;
						break;
					} else {
						index++;
					}
				}
				continue;
			}
			if (code == "{".code)
				depth++;
			else if (code == "}".code) {
				depth--;
				if (depth == 0)
					return index;
			}
			index++;
		}
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, "Unterminated string interpolation", span));
	}

	function parseInterpolatedExpressionCol(source:String, outer:SourceSpan, offset:Int):AstExprId {
		// The expression's tokens, at their places in the outer file.
		var interpolationFile = new compiler.core.Source.SourceFile(outer.file.path, source),
			lexed = new Lexer(interpolationFile).tokenizeTable();
		var parser = new Parser(lexed.moved(outer.file, outer.start + offset), embedded, null, null, activeBuilder);
		parser.lambdaMember = lambdaMember;
		parser.lambdaCounts = lambdaCounts;
		parser.temporaries = temporaries;
		parser.lambdaUndo = lambdaUndo;
		parser.lambdaPath = lambdaPath.copy();
		parser.escapingByDefault = escapingByDefault;
		var expression = parser.parseExpr();
		parser.consume(TokenKind.Eof);
		lambdaCounts = parser.lambdaCounts;
		return expression;
	}

	public static function isInterpolationIdentifierPart(code:Int):Bool
		return isInterpolationIdentifierStart(code) || (code >= 48 && code <= 57);

	public static function isInterpolationIdentifierStart(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code == 95;

	static function statementSpan(statement:AstStatement):SourceSpan
		return switch statement {
			case ErrorStatement(span), AnnotatedStatement(_, _, span): span;
			case UninitializedDeclaration(_, _, span, _), VarDeclaration(_, _, _, span, _),
				ScopedDeclaration(_, _, _, span, _),
				Assignment(_, _, span), TemporaryDeclaration(_, _, _, span), TemporaryAssignment(_, _, span),
				DeclaredAssignment(_, _, _, span),
				IndexAssignment(_, _, _, span), FieldAssignment(_, _, _, span), Return(_, span), ReturnVoid(span),
				Throw(_, span), Defer(_, span),
				Try(_, _, span), If(_, _, _, span), While(_, _, span),
				DoWhile(_, _,
				span), ForIn(_, _, _, _, span, _, _), Break(span), Continue(span), Switch(_, _, _, _, span),
				Increment(_, _, span), Expression(_, span): span;
		}
}

/** A type as `Parser.parseTypeUnit` reads it: `(A)` in parentheses is one argument of an arrow after it, `A -> B` a chain. */
private struct ParsedType {
	public final type:AstType;
	public final parenthesized:Bool;
}
