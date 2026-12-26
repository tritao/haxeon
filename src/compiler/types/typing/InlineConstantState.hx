package compiler.types.typing;

import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody;
import compiler.types.typing.AbstractUnits.ResolvedAbstractUnits;

typedef ResolvedInlineConstant = {
	/** Constants and enum abstract types read while resolving this value, including cached aliases. */
	final dependencies:Array<String>;
	final initializer:TypedBody;
	final value:TypedExpression;
}

/**
 * Inline constants and enum abstract values resolved so far. Each is resolved once, from the declarations alone, the first
 * time a body reads it; the in-progress sets reject a constant defined through itself.
 */
class InlineConstantState {
	public final inlineConstants:Map<String, ResolvedInlineConstant> = [];
	public final inlineConstantsInProgress:Map<String, Bool> = [];
	public final enumAbstractConstants:Map<String, TypedExpression> = [];
	public final enumAbstractConstantsInProgress:Map<String, Bool> = [];
	public final abstractUnits:Map<String, ResolvedAbstractUnits> = [];
	public final abstractUnitsInProgress:Map<String, Bool> = [];

	/** The enum abstract whose value is being resolved, if any. */
	public var enumAbstractConstantOwner:Null<String> = null;

	public function new() {}

	/** Seeds this worker state with already-resolved constants from `parent`. */
	public function seedFrom(parent:InlineConstantState):Void {
		for (key => value in parent.inlineConstants)
			inlineConstants.set(key, value);
		for (key => value in parent.enumAbstractConstants)
			enumAbstractConstants.set(key, value);
		for (key => value in parent.abstractUnits)
			abstractUnits.set(key, value);
	}

	/** Merges newly resolved constants into `target`. */
	public function mergeInto(target:InlineConstantState):Void {
		for (key => value in inlineConstants)
			if (!target.inlineConstants.exists(key))
				target.inlineConstants.set(key, value);
		for (key => value in enumAbstractConstants)
			if (!target.enumAbstractConstants.exists(key))
				target.enumAbstractConstants.set(key, value);
		for (key => value in abstractUnits)
			if (!target.abstractUnits.exists(key))
				target.abstractUnits.set(key, value);
	}

	/** Forgets the enum abstract values, which the next program may define differently. */
	public function clearEnumAbstractValues():Void {
		enumAbstractConstants.clear();
		enumAbstractConstantsInProgress.clear();
		abstractUnits.clear();
		abstractUnitsInProgress.clear();
	}
}
