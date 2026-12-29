package compiler.types.analysis;

import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstType;

/**
 * The locals of a function or lambda that need a cell, and those a closure can write, by identity (`BindingWalker`) with their
 * names, read from the
 * body's resolution. A local needs a cell when a lambda captures it and it is written somewhere (a field of a value local
 * counts), when a local function refers to itself, or when it is written inside a `try` it was declared outside of, so the
 * value survives the exception edge. Only the locals the function or lambda declares itself are its own: a nested lambda's
 * are decided when it is typed.
 */
class StorageRequirements {
	public final mutableCaptures:Map<Int, String> = [];
	public final exceptionCells:Map<Int, String> = [];
	public final closureWrites:Map<Int, Bool> = [];

	final resolution:BodyResolution;
	final arguments:Null<Array<AstArgument>>;
	final mayHoldValue:Null<(Null<AstType>, Null<AstExpression>) -> Bool>;
	final mayBeKeyPath:Null<(Null<AstType>, Null<AstExpression>) -> Bool>;

	/** Whether each declaration asked about may hold a value type, by id. */
	final values:Map<Int, Bool> = [];

	final firstDeclaration:Int;

	function new(resolution:BodyResolution, arguments:Null<Array<AstArgument>>, firstDeclaration:Int,
			mayHoldValue:Null<(Null<AstType>, Null<AstExpression>) -> Bool>,
			mayBeKeyPath:Null<(Null<AstType>, Null<AstExpression>) -> Bool>) {
		this.resolution = resolution;
		this.arguments = arguments;
		this.firstDeclaration = firstDeclaration;
		this.mayHoldValue = mayHoldValue;
		this.mayBeKeyPath = mayBeKeyPath;
	}

	/**
	 * The requirements of the whole body of `resolution`, for the copy of its function with parameters `arguments`
	 * (`BodyResolution.declarationType`).
	 */
	public static function ofBody(resolution:BodyResolution, arguments:Null<Array<AstArgument>>,
			mayHoldValue:Null<(Null<AstType>, Null<AstExpression>) -> Bool>,
			mayBeKeyPath:Null<(Null<AstType>, Null<AstExpression>) -> Bool>):StorageRequirements {
		var result = new StorageRequirements(resolution, arguments, 0, mayHoldValue, mayBeKeyPath);
		result.collect(0, resolution.length, resolution.declarationIdentities.length, 0);
		return result;
	}

	/** The requirements of the lambda at `position` in `resolution`, or null when it has no such lambda. */
	public static function ofLambda(resolution:BodyResolution, arguments:Null<Array<AstArgument>>, position:Int,
			mayHoldValue:Null<(Null<AstType>, Null<AstExpression>) -> Bool>,
			mayBeKeyPath:Null<(Null<AstType>, Null<AstExpression>) -> Bool>):Null<StorageRequirements> {
		var lambda = resolution.lambdaAt(position);
		if (lambda == null)
			return null;
		var result = new StorageRequirements(resolution, arguments, lambda.firstDeclaration, mayHoldValue,
			mayBeKeyPath);
		result.collect(lambda.first, lambda.end, lambda.endDeclaration, lambda.depth);
		return result;
	}

	/** Reads references `[first, end)` for the declarations from `firstDeclaration` to `endDeclaration` at lambda `depth`. */
	function collect(first:Int, end:Int, endDeclaration:Int, depth:Int):Void {
		// Made for the first declaration written: most bodies write none of theirs.
		var written:Null<Map<Int, Bool>> = null;
		inline function own(declaration:Int):Bool
			return declaration >= firstDeclaration && declaration < endDeclaration
				&& resolution.declarationLambdaDepths[declaration] == depth;
		for (index in first...end) {
			var declaration = resolution.declarations[index];
			if (own(declaration) && writes(index, declaration)) {
				var found:Map<Int, Bool> = written ?? new Map<Int, Bool>();
				found.set(declaration, true);
				written = found;
			}
		}
		for (index in first...end) {
			var declaration = resolution.declarations[index];
			if (!own(declaration))
				continue;
			var identity = resolution.declarationIdentities[declaration],
				name = resolution.declarationNames[declaration],
				captured = resolution.hasFlag(index, BodyResolution.CAPTURED);
			switch resolution.referenceAt(index) {
				case Write if (resolution.names[index].indexOf(".") < 0):
					if (captured) {
						mutableCaptures.set(identity, name);
						closureWrites.set(identity, true);
					}
					if (resolution.hasFlag(index, BodyResolution.DEEPER_TRY))
						exceptionCells.set(identity, name);
				case Use, Callee, Receiver, MemberCall:
					if (refersToItself(index, declaration)
						|| (captured && written != null && written.exists(declaration)))
						mutableCaptures.set(identity, name);
					// `local.method()` may write a value local through its receiver.
					if (resolution.referenceAt(index) == MemberCall && captured && isValue(declaration)) {
						mutableCaptures.set(identity, name);
						closureWrites.set(identity, true);
					}
				default:
					if (captured && writes(index, declaration)) {
						mutableCaptures.set(identity, name);
						closureWrites.set(identity, true);
					}
			}
		}
	}

	/** Whether reference `index` writes `declaration` or a field of it. */
	function writes(index:Int, declaration:Int):Bool
		return switch resolution.referenceAt(index) {
			case Write: resolution.names[index].indexOf(".") < 0 || isValue(declaration);
			case PlaceWrite, MemberCall: isValue(declaration);
			case PathSet: pathReceiver(index) && isValue(declaration);
			default: false;
		};

	/** A reference to a local function from its own body: the function lives in a cell that exists before the closure does. */
	function refersToItself(index:Int, declaration:Int):Bool {
		var position = resolution.localFunctionAt(declaration);
		if (position == null)
			return false;
		var lambda = resolution.lambdaAt(position);
		return lambda != null && index >= lambda.first && index < lambda.end;
	}

	/** Whether the receiver of the `set` call of `PathSet` `index` may be a key path. */
	function pathReceiver(index:Int):Bool {
		var path = resolution.pathTargetAt(index), check = mayBeKeyPath;
		if (check == null || path == null)
			return false;
		return switch path.target {
			case Variable(name, _) if (name.indexOf(".") < 0):
				path.declaration < 0
					|| check(resolution.declarationType(path.declaration, arguments),
					resolution.storageInitializerAt(path.declaration));
			default: check(null, path.target);
		};
	}

	function isValue(declaration:Int):Bool {
		var check = mayHoldValue;
		if (check == null)
			return false;
		var known = values.get(declaration);
		if (known == null) {
			known = check(resolution.declarationType(declaration, arguments),
				resolution.storageInitializerAt(declaration));
			values.set(declaration, known);
		}
		return known;
	}
}
