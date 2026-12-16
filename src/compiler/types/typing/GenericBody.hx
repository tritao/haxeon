package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedTypeMap;
import compiler.types.analysis.ClosureEscapes.CheckedParameter;

/**
 * A generic body typed once, under its declaration's name, with its own and its owner's type parameters as themselves
 * (docs/design/GENERIC_TYPING_ONCE.md): what the elaboration pass makes each of its representations from (`GenericElaboration`,
 * `BodyTyper.elaborateFunction`). A generic function's specializations, a generic class's erased methods and those of its owner
 * specializations, an abstract's members and an enum's methods are made from it, and its typing is the body's check, whether
 * anything calls it or not.
 *
 * Typing it wrote what it made into an output of its own (`output`), which no unit merges, and recorded what it read apart
 * (`reads`): each function made from it makes and reads them again, under its own name (`TypingOutput.replayInto`).
 */
@:lifetime(typed)
@:nullSafety(Strict)
class GenericBody {
	/** The declaration's name, which the body's typing gave what it named after its function. */
	public final name:String;

	public final declaration:AstFunction;
	public final owner:Null<String>;
	public final isStatic:Bool;

	/** The receiver the body takes as its first argument (an abstract's, a specialized instance method's), or null. */
	public final receiver:Null<CompilerType>;

	/** The own type parameters of the body and its owner, each as itself. */
	public final substitutions:Map<String, CompilerType>;

	/** Why typing it failed, which every function made from it fails with; null once it typed. */
	public final error:Null<CompileError>;

	public final arguments:Array<TypedArgument>;
	public final result:CompilerType;
	public final body:Null<TypedBody>;
	public final borrowedExprIds:Null<Array<Int>>;
	public final isConstructor:Bool;

	/** What typing made, which no unit merges: each function made from it makes it again. */
	public final output:Null<TypingOutput>;

	/** What typing read, up to its error if it failed, which each function made from it reads too, and its check. */
	public final reads:Array<Int>;

	/** The body's typing context as typing left it, whose state each function made from it takes up (`TypingContext.adoptState`). */
	public final context:Null<TypingContext>;

	/** The body's cells, in the order it made them, with their types and kinds. */
	public final cells:Array<{
		local:TypedLocal,
		cellClass:String,
		type:CompilerType,
		kind:compiler.types.TypedAst.CellStorageKind
	}>;

	/** The warnings typing raised. */
	public final warnings:Array<Diagnostic>;

	/** The parameters whose closures may not escape, and the `@:scoped` ones, which `check` checks once. */
	final closureParameters:Array<CheckedParameter>;

	final scopedParameters:Array<CheckedParameter>;

	/** What `check` found: whether it ran, why the body fails it, and the warnings it raised. */
	var checked = false;

	var checkError:Null<CompileError> = null;
	var checkWarnings:Array<Diagnostic> = [];

	public function new(name:String, declaration:AstFunction, owner:Null<String>, isStatic:Bool,
			receiver:Null<CompilerType>, substitutions:Map<String, CompilerType>, reads:Array<Int>, typed:Null<{
				arguments:Array<TypedArgument>,
				result:CompilerType,
				body:Null<TypedBody>,
				borrowedExprIds:Null<Array<Int>>,
				isConstructor:Bool,
				output:TypingOutput,
				context:TypingContext,
				cells:Array<{
					local:TypedLocal,
					cellClass:String,
					type:CompilerType,
					kind:compiler.types.TypedAst.CellStorageKind
				}>,
				closureParameters:Array<CheckedParameter>,
				scopedParameters:Array<CheckedParameter>
			}>, error:Null<CompileError>) {
		this.name = name;
		this.declaration = declaration;
		this.owner = owner;
		this.isStatic = isStatic;
		this.receiver = receiver;
		this.substitutions = substitutions;
		this.error = error;
		this.reads = reads;
		if (typed == null) {
			arguments = [];
			result = TVoid;
			body = null;
			borrowedExprIds = null;
			isConstructor = false;
			output = null;
			context = null;
			cells = [];
			warnings = [];
			closureParameters = [];
			scopedParameters = [];
		} else {
			arguments = typed.arguments;
			result = typed.result;
			body = typed.body;
			borrowedExprIds = typed.borrowedExprIds;
			isConstructor = typed.isConstructor;
			output = typed.output;
			context = typed.context;
			cells = typed.cells;
			warnings = typed.context.warnings.copy();
			closureParameters = typed.closureParameters;
			scopedParameters = typed.scopedParameters;
		}
	}

	/** The key a body is typed once by: the declaration and how it takes its receiver, which change what typing gives. */
	public static function key(name:String, isStatic:Bool, receiver:Bool):String
		return name + (isStatic ? ":static" : ":instance") + (receiver ? ":receiver" : "");

	/** Fails as typing the body failed, if it did. */
	public function requireTyped():Void {
		var failed = error;
		if (failed != null)
			throw failed;
	}

	/**
	 * Checks once what is checked once per source function, not per function made from it: closures passed to a parameter that
	 * does not keep them do not escape (`ClosureEscapes`), `@:scoped` spans do not outlive the call (`ScopedSpans`), and a struct
	 * changed through a copy is reported (`LostStructChanges`). Fails as the check fails; returns the warnings it raised.
	 */
	public function check(typer:BodyTyper, session:TypingSession):Array<Diagnostic> {
		requireTyped();
		if (!checked) {
			checked = true;
			var typedContext = context;
			if (typedContext != null)
				try {
					var before = typedContext.warnings.length;
					session.withLexicalContext(typedContext, () -> typer.checkOnce(this, closureParameters,
						scopedParameters));
					checkWarnings = typedContext.warnings.slice(before);
				} catch (failed:CompileError) {
					checkError = failed;
				}
		}
		var failed = checkError;
		if (failed != null)
			throw failed;
		return checkWarnings;
	}
}

/**
 * A copy of what a generic body's typing made (`GenericBody.output`), for a function made from it: renamed after that function
 * (`BodyRename`), with its types as typed, which the elaboration pass makes once the function's own code is made.
 */
@:nullSafety(Strict)
class GenericBodyCopy extends TypedTypeMap {
	final rename:BodyRename;

	public function new(rename:BodyRename) {
		this.rename = rename;
		super(type -> type);
	}

	override function isStructuralMap():Bool
		return true;

	/** The body typed once keeps what it made, for the next function made from it. */
	override function releasesSource():Bool
		return false;

	override public function name(value:String):String
		return rename.name(value);

	override public function local(value:TypedLocal):TypedLocal
		return rename.local(value);
}
