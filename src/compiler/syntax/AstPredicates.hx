package compiler.syntax;

import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;

/** Small shared predicates over source syntax. */
class AstPredicates {
	/** Whether a type annotation mentions a parameter of the enclosing declaration. */
	public static function containsSyntaxParameter(type:AstType, parameter:String):Bool return switch type {
		case NamedType(name): name == parameter;
		case AppliedType(_, arguments):
			var found = false;
			for (argument in arguments) if (containsSyntaxParameter(argument, parameter)) found = true;
			found;
		case ArrayType(element), NullableType(element): containsSyntaxParameter(element, parameter);
		case MapType(key, value): containsSyntaxParameter(key, parameter) || containsSyntaxParameter(value, parameter);
		case FunctionType(arguments, result, _):
			var found = containsSyntaxParameter(result, parameter);
			for (argument in arguments) if (containsSyntaxParameter(argument, parameter)) found = true;
			found;
		case AnonymousType(fields):
			var found = false;
			for (field in fields) if (containsSyntaxParameter(field.type, parameter)) found = true;
			found;
		default: false;
	};

	/** Inspect a statement's structure without discarding its typing-time metadata. */
	public static function unannotatedStatement(value:AstStatement):AstStatement
		return switch value {
			case AnnotatedStatement(_, inner, _): unannotatedStatement(inner);
			default: value;
		};

	/** Inspect an expression's structure without discarding its typing-time metadata. */
	public static function unannotatedExpression(value:AstExpression):AstExpression
		return switch value {
			case AnnotatedExpression(_, inner, _): unannotatedExpression(inner);
			default: value;
		};

	/**
	 * Whether a block ends in an expression statement, through metadata and each branch of a final `try`: the statement whose
	 * value an arrow function's block returns (`Parser.returnArrowValue`) and a `function` lambda's drops.
	 */
	public static function endsInExpression(statements:Array<AstStatement>):Bool {
		if (statements.length == 0)
			return false;
		switch unannotatedStatement(statements[statements.length - 1]) {
			case Expression(_, _):
				return true;
			case Try(body, catches, _):
				if (endsInExpression(body))
					return true;
				for (clause in catches)
					if (endsInExpression(clause.statements))
						return true;
				return false;
			default:
				return false;
		}
	}

	/** `endsInExpression` of the block of `body` at `[start, start + count)`. */
	public static function endsInExpressionBlock(body:AstBody, start:Int, count:Int):Bool {
		if (count == 0)
			return false;
		var id:AstBody.AstStmtId = body.poolAt(start + count - 1);
		while (body.stmtKindAt(id) == SAnnotatedStatement)
			id = body.stmtArg1At(id);
		return switch body.stmtKindAt(id) {
			case SExpression: true;
			case STry:
				if (endsInExpressionBlock(body, body.stmtArg0At(id), body.stmtArg1At(id)))
					return true;
				var meta = body.stmtArg2At(id), cold = body.cold;
				if (meta >= 0 && cold != null && cold.catches != null) {
					var catches = cold.catches, first = body.poolAt(meta);
					for (index in 0...body.poolAt(meta + 1)) {
						var clause = catches[first + index];
						if (endsInExpressionBlock(body, clause.stmtsStart, clause.stmtsCount))
							return true;
					}
				}
				false;
			default: false;
		};
	}

	public static function isNullExpression(value:Null<AstExpression>):Bool
		return switch value == null ? null : unannotatedExpression(value) {
			case null, NullLiteral(_): true;
			default: false;
		};

	/** The written identifier of a potential capture, before module and import qualification. */
	public static function patternCaptureName(name:String,
			reference:Null<compiler.syntax.Ast.AstReference>):Null<String> {
		var written = compiler.syntax.Ast.AstReference.bareName(reference) ?? name;
		if (written == "_" || written.contains("."))
			return null;
		var first = written.codePointAt(written.startIndex());
		return first != null && first >= "A".code && first <= "Z".code ? null : written;
	}

	/** Whether a call may omit `argument`: it is written `?x` or has a default value, as Haxe's optional flag. */
	public static function isOptionalArgument(argument:AstArgument):Bool
		return argument.optional || argument.defaultValue != null;

	/**
	 * Whether `argument` may be kept past the call (ADR 0015): it is written `@:escaping`, or its package lets function-typed
	 * parameters escape by default (`AstArgument.escapesByDefault`). The mark means nothing on an argument that is not a function.
	 */
	public static function isEscapingArgument(argument:AstArgument):Bool
		return marksEscaping(argument.metadata) || argument.escapesByDefault == true;

	/** Whether `argument` is written `@:escaping`, not only escaping by its package's default. */
	public static function isMarkedEscaping(argument:AstArgument):Bool
		return marksEscaping(argument.metadata);

	/**
	 * Whether `argument` escapes only by its package's default: an override or implementation then takes what the method it
	 * stands for allows (`DeclarationIndex.contractBorrowed`).
	 */
	public static function escapesOnlyByDefault(argument:AstArgument):Bool
		return argument.escapesByDefault == true && !marksEscaping(argument.metadata);

	/** Whether the metadata written before an argument, in a declaration or a function type, holds `@:escaping`. */
	public static function marksEscaping(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == ESCAPING_METADATA)
					return true;
		return false;
	}

	/** The metadata that marks an escaping argument, without its `@:`. */
	public static inline final ESCAPING_METADATA = "escaping";

	/**
	 * Whether `argument` is written `@:scoped`: a span the function borrows only for the call (ADR 0029 decision 8), which it
	 * may read, slice and pass to another `@:scoped` parameter but not keep.
	 */
	public static function isScopedArgument(argument:AstArgument):Bool
		return marksScoped(argument.metadata);

	/** Whether the metadata written before an argument, in a declaration or a function type, holds `@:scoped`. */
	public static function marksScoped(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == SCOPED_METADATA)
					return true;
		return false;
	}

	/** The metadata that marks a scoped span argument, without its `@:`. */
	public static inline final SCOPED_METADATA = "scoped";

	/** The metadata that marks a closure parameter invoked concurrently across worker threads (ADR 0039). */
	public static inline final PARALLEL_METADATA = "parallel";

	/** The metadata that marks a type or static field as safe for concurrent access across threads (ADR 0039). */
	public static inline final THREAD_SAFE_METADATA = "threadSafe";

	/**
	 * The metadata that marks a method, property, field or local whose `std.Disposable` another owner disposes of, without its
	 * `@:`: `UnclosedDisposables` does not ask whoever holds it to.
	 */
	public static inline final BORROWED_METADATA = "borrowed";

	/** Whether `metadata` holds `@:borrowed`. */
	public static function marksBorrowed(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool
		return hasMetadata(metadata, BORROWED_METADATA);

	/** Whether `metadata` holds `@:parallel`. */
	public static function marksParallel(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool
		return hasMetadata(metadata, PARALLEL_METADATA);

	/** Whether `metadata` holds `@:threadSafe`. */
	public static function marksThreadSafe(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool
		return hasMetadata(metadata, THREAD_SAFE_METADATA);

	static function hasMetadata(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>, name:String):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	/**
	 * Whether `argument`'s type is made nullable, by Haxe's rule: `?x:Int` and `?x:Int = 7` are `Null<Int>`, as is
	 * `x:Int = null`; `x:Int = 7` is `Int`.
	 */
	public static function isNullableArgument(argument:AstArgument):Bool
		return argument.optional || (argument.defaultValue != null && isNullExpression(argument.defaultValue));
}
