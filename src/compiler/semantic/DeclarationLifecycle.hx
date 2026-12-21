package compiler.semantic;

import compiler.core.InternalError;
import compiler.types.DeclarationIndex;

/** Ordered readiness of a declaration within one candidate semantic snapshot. */
enum abstract DeclarationStage(Int) from Int to Int {
	var Declared = 0;
	var ShapeConnected = 1;
	var SignatureTyped = 2;
	var BodyTyped = 3;
	var Finalized = 4;
}

/**
 * Candidate-local declaration state machine. Every declaration of a candidate is at the same stage: analysis and typing move
 * them together, and a declaration that joins later (a module registered on demand) is at the stage the others reached.
 */
class DeclarationLifecycle {
	final declarations:DeclarationIndex;
	var current:DeclarationStage;

	public function new(declarations:DeclarationIndex, initial:DeclarationStage = Declared) {
		this.declarations = declarations;
		current = initial;
	}

	/** The same declarations, each at `initial`: a lifecycle of its own. */
	public function restarted(initial:DeclarationStage):DeclarationLifecycle
		return new DeclarationLifecycle(declarations, initial);

	public function stage(id:String):DeclarationStage {
		if (!declarations.symbols.exists(id))
			throw new InternalError('Unknown declaration lifecycle identity "$id"');
		return current;
	}

	public function advanceAll(next:DeclarationStage):Void {
		if ((next:Int) < (current:Int))
			return;
		if ((next:Int) > (current:Int) + 1)
			throw new InternalError('Declarations cannot advance from ${name(current)} to ${name(next)}');
		current = next;
	}

	public function requireAtLeast(required:DeclarationStage):Void
		if ((current:Int) < (required:Int))
			throw new InternalError('Declarations are ${name(current)}; ${name(required)} is required');

	public static function name(stage:DeclarationStage):String
		return switch stage {
			case Declared: "declared";
			case ShapeConnected: "shape-connected";
			case SignatureTyped: "signature-typed";
			case BodyTyped: "body-typed";
			case Finalized: "finalized";
			default: "unknown";
		};
}
