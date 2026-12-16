package compiler.types.typing.switches;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedBody.TypedExprId;

typedef SwitchPredicateId = {
	final valueId:TypedExprId;
	final arrayLength:Int;
	final type:CompilerType;
	final fieldStorageType:CompilerType;
	final index:Int;
	final path:Array<TypedSwitchStep>;
	final ?nestedConstructorIndex:Int;
}

typedef SwitchCoverageCaseId = {
	final constructorIndex:Int;
	final subjectBinding:Null<TypedLocal>;
	final isCatchAll:Bool;
	final guarded:Bool;
	final predicates:Array<SwitchPredicateId>;
}

typedef SwitchPattern = {
	valueId:TypedExprId,
	enumName:String,
	index:Int,
	bindings:Array<TypedSwitchBinding>,
	predicates:Array<SwitchPredicateId>
};

typedef SwitchArrayElementId = {
	final type:CompilerType;
	final valueId:TypedExprId;
	final subjectBinding:Null<TypedLocal>;
	final isCatchAll:Bool;
	final constructorIndex:Int;
	final bindings:Array<TypedSwitchBinding>;
	final predicates:Array<SwitchPredicateId>;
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
	final predicates:Array<SwitchPredicateId>;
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
