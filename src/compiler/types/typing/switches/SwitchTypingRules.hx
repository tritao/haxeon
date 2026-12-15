package compiler.types.typing.switches;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.TypedBody.TypedExprId;

typedef SwitchPattern = {
	valueId:TypedExprId,
	enumName:String,
	index:Int,
	bindings:Array<TypedSwitchBinding>,
	predicates:Array<TypedSwitchPredicate>
};

typedef SwitchArrayElementId = {
	final type:CompilerType;
	final valueId:TypedExprId;
	final subjectBinding:Null<TypedLocal>;
	final isCatchAll:Bool;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<TypedSwitchPredicate>;
}

typedef SwitchArrayPatternId = {
	final elements:Array<SwitchArrayElementId>;
}

typedef SwitchArmId = {
	final valueId:TypedExprId;
	final subjectBinding:Null<TypedLocal>;
	final arrayPattern:Null<SwitchArrayPatternId>;
	final isCatchAll:Bool;
	final guardId:TypedExprId;
	final enumName:Null<String>;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<TypedSwitchPredicate>;
	final span:SourceSpan;
}

/** One case pattern, classified: the name it binds the subject to, whether it matches every value, and what it tests. */
typedef SwitchCasePattern = {
	/** The pattern left to match once a `name =` capture is removed. */
	value:AstExpression,

	subjectBinding:Null<TypedLocal>,
	isCatchAll:Bool,
	arrayPattern:Null<SwitchArrayPatternId>,
	enumPattern:Null<SwitchPattern>
};
