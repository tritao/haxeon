package lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.ImportOrder;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Lexer;
import compiler.syntax.Token;
import lint.LocalBindingLint.LocalBindings;
import lint.PolicyAndMaintainabilityLint.PolicyAstWalker;

/** A replacement a finding's fix makes, at byte offsets of the source. */
typedef LintEdit = {
	final start:Int;
	final end:Int;
	final text:String;

	/** Removes a statement, with its line when nothing else is on it (`SourceEdits.removeStatement`). */
	final ?statement:Bool;
}

/** One thing a file-level rule reports: where, what `haxeon lint` prints there, and the edits that fix it. */
typedef LintFinding = {
	final start:Int;
	final message:String;
	final edits:Array<LintEdit>;

	/** Whether `--fix` leaves this one, which then fails the run. */
	final ?unfixable:Bool;

	/** Whether only the types show that a fix is right, so that `--fix` hands the file to the typed rule of the same name. */
	final ?needsTypes:Bool;

	/** What an editor calls the fix, when the finding has edits. */
	final ?title:String;

	/** Where an editor starts to mark the finding, when that is not `start`, whose line `haxeon lint` prints. */
	final ?from:Int;

	/** Where an editor's mark ends; when absent, where the last edit does, or else one past its start. */
	final ?end:Int;

	/** False for a fix that changes a type or is one choice among others, which an editor must not apply unasked. */
	final ?preferred:Bool;

	/** False for a rewrite an editor offers where nothing is wrong, found only for one (`LintContext.editor`). */
	final ?reported:Bool;
}

/** How a rule finds what it reports, by what it reads of a file. A file that input cannot be read from has no findings. */
enum LintCheck {
	/** The tokens as written: a file with `#if` directives has none. */
	RawTokens(find:(context:LintContext, tokens:Array<Token>) -> Array<LintFinding>);

	/** The tokens read through the conditional directives (`ImportOrder.tokens`). */
	OrderTokens(find:(context:LintContext, tokens:Array<Token>) -> Array<LintFinding>);

	/** The formatter's tokens without comments and whitespace. */
	FormatTokens(find:(context:LintContext, code:Array<FormatToken>) -> Array<LintFinding>);

	/** The syntax tree (`UnwrapInTryLint.parseProgram`). */
	ErrorAst(find:(context:LintContext, program:AstProgram) -> Array<LintFinding>);

	/** The text alone, or whatever of the above the rule asks the context for. */
	Text(find:(context:LintContext) -> Array<LintFinding>);
}

/** How `--fix` applies a rule's edits. */
typedef LintFix = {
	/**
	 * The rule's place among those a file's fixes run one after another, each on what the one before wrote: rules that rewrite
	 * whole statements first, then those that rewrite what is inside them.
	 */
	final step:Int;

	/** Whether the step runs again until it changes nothing: a rewrite can bring out another, or hold one. */
	final ?repeats:Bool;

	/** The findings of one pass of the step to fix; all of them when absent. */
	final ?pick:(findings:Array<LintFinding>) -> Array<LintFinding>;

	/** Whether edits of one pass may nest, so that a file with such a finding is fixed step by step even for this rule alone. */
	final ?nests:Bool;

	/** Another rule beside which this one is fixed step by step. */
	final ?nestsWith:String;

	/** Writes the fixes of the whole file at once, in place of the findings' own edits. */
	final ?write:(context:LintContext, edits:SourceEdits) -> Void;
}

/** A rule `haxeon lint` checks one file at a time without the compiler's analysis; `LintRegistry.RULES` has them all. */
class LintRule {
	public final name:String;

	public final check:LintCheck;

	/** Null for a rule without a step of its own: one with no fix (`guidance`), or `import-order`, which runs after every other. */
	public final fix:Null<LintFix>;

	/** What to do about a finding of a rule that has no fix, as `--fix --only RULE` says it; null for one that has. */
	public final guidance:Null<String>;

	/** Whether the rule says nothing of a project with `compat = ["haxe"]`. */
	public final skipsCompatHaxe:Bool;

	/** Whether a typed rule of the same name takes this one's place where the compiler can be run. */
	public final typedInstead:Bool;

	public function new(name:String, check:LintCheck, ?fix:LintFix, ?guidance:String, skipsCompatHaxe:Bool = false,
			typedInstead:Bool = false) {
		this.name = name;
		this.check = check;
		this.fix = fix;
		this.guidance = guidance;
		this.skipsCompatHaxe = skipsCompatHaxe;
		this.typedInstead = typedInstead;
	}

	/** What the rule finds in the file of `context`, none when the input it reads cannot be read. */
	public function find(context:LintContext):Array<LintFinding>
		return switch check {
			case RawTokens(find):
				var tokens = context.rawTokens();
				tokens == null ? [] : find(context, tokens);
			case OrderTokens(find):
				var tokens = context.orderTokens();
				tokens == null ? [] : find(context, tokens);
			case FormatTokens(find):
				var code = context.code();
				code == null ? [] : find(context, code);
			case ErrorAst(find):
				var program = context.program();
				program == null ? [] : find(context, program);
			case Text(find): find(context);
		};
}

/**
 * One file as its rules read it: the text, and each form of it some rule needs, made when first asked for and once. The rules one
 * walk of the syntax tree answers together share that walk, which looks for what the file's active rules ask.
 */
class LintContext {
	public final path:String;
	public final source:String;
	public final file:SourceFile;

	/** Whether the findings are to be fixed, for those whose edits cost more than finding them. */
	public final fix:Bool;

	/** Whether an editor reads the findings, which shows each fix beside its finding and offers rewrites without one. */
	public final editor:Bool;

	/** Resolves an import path against the file's source roots. */
	public final resolve:(importPath:String) -> Null<ImportTarget>;

	/** The names a package or module exports, with the import of each. */
	public final listSymbols:(packagePath:String) -> Null<Map<String, String>>;

	/** The names of the rules that read the file. */
	final active:Map<String, Bool>;

	var raw:Null<{tokens:Null<Array<Token>>}> = null;
	var ordered:Null<{tokens:Null<Array<Token>>}> = null;
	var formatted:Null<{tokens:Null<Array<FormatToken>>}> = null;
	var parsed:Null<{program:Null<AstProgram>}> = null;
	var bound:Null<{bindings:Null<LocalBindings>}> = null;
	var nullWalk:Null<{coalesce:Array<NullIdiomsLint.NullIdiomFinding>,
		safeNav:Array<NullIdiomsLint.NullIdiomFinding>}> = null;
	var stdlibWalk:Null<StdlibIdiomsLint> = null;
	var policyWalk:Null<PolicyAstWalker> = null;
	var bugWalk:Null<{
		mutateIter:Array<BugPreventionLint.BugFinding>,
		identityTernary:Array<BugPreventionLint.BugFinding>,
		mixedLogical:Array<BugPreventionLint.BugFinding>
	}> = null;

	public function new(path:String, source:String, active:Array<LintRule>, fix:Bool,
			escaping resolve:(importPath:String) -> Null<ImportTarget>,
			escaping listSymbols:(packagePath:String) -> Null<Map<String, String>>, editor = false, ?file:SourceFile) {
		this.path = path;
		this.source = source;
		this.fix = fix;
		this.editor = editor;
		this.resolve = resolve;
		this.listSymbols = listSymbols;
		this.active = [for (rule in active) rule.name => true];
		this.file = file ?? new SourceFile(path, source);
	}

	/** The same file with the text `edited`, read by `rule` alone. */
	public function after(edited:String, rule:LintRule):LintContext
		return new LintContext(path, edited, [rule], fix, resolve, listSymbols);

	public function rawTokens():Null<Array<Token>> {
		var known = raw;
		if (known == null)
			raw = known = {tokens: try new Lexer(file).tokenize() catch (_: haxe.Exception) null};
		return known.tokens;
	}

	public function orderTokens():Null<Array<Token>> {
		var known = ordered;
		if (known == null)
			ordered = known = {tokens: try ImportOrder.tokens(path, source) catch (_: haxe.Exception) null};
		return known.tokens;
	}

	public function code():Null<Array<FormatToken>> {
		var known = formatted;
		if (known == null)
			formatted = known = {tokens: try FormatTokenTools.code(path, source) catch (_: haxe.Exception) null};
		return known.tokens;
	}

	public function program():Null<AstProgram> {
		var known = parsed;
		if (known == null)
			parsed = known = {program: UnwrapInTryLint.parseProgram(file)};
		return known.program;
	}

	/** The locals `prefer-final` and `shadowed-local` read, with the renames that fix the latter when its fixes are read. */
	public function bindings():Null<LocalBindings> {
		var known = bound;
		if (known == null)
			bound = known = {bindings: LocalBindingLint.find(path, source,
				(fix || editor) && active.exists("shadowed-local"))};
		return known.bindings;
	}

	public function nullIdioms(program:AstProgram) {
		var known = nullWalk;
		if (known == null)
			nullWalk = known = NullIdiomsLint.findInProgram(file, program, active.exists("prefer-null-coalesce"),
				active.exists("prefer-safe-navigation"));
		return known;
	}

	public function stdlibIdioms(program:AstProgram):StdlibIdiomsLint {
		var known = stdlibWalk;
		if (known == null)
			stdlibWalk = known = StdlibIdiomsLint.findInProgram(file, program, active.exists("prefer-stdlib-methods"),
				active.exists("prefer-array-predicate-helpers"), active.exists("prefer-std-comparison"),
				active.exists("prefer-map-key-value-iter"), active.exists("prefer-math-sqrt"),
				active.exists("inline-array-contains"), active.exists("map-double-lookup"));
		return known;
	}

	public function bugs(program:AstProgram) {
		var known = bugWalk;
		if (known == null)
			bugWalk = known = BugPreventionLint.findInProgram(file, program,
				active.exists("mutate-collection-during-iteration"), active.exists("identity-ternary"),
				active.exists("mixed-logical-operators"));
		return known;
	}

	public function policies(program:AstProgram):PolicyAstWalker {
		var known = policyWalk;
		if (known == null)
			policyWalk = known = PolicyAndMaintainabilityLint.findInProgram(file, program, active.exists("no-unwrap"),
				active.exists("no-checked-cast"), active.exists("no-nested-ternary"),
				active.exists("no-chained-assignment"), active.exists("max-parameters"),
				active.exists("sentinel-extrema-literal"), active.exists("max-function-lines"),
				active.exists("max-nesting-depth"));
		return known;
	}
}
