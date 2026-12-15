package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.syntax.Ast.AstArgument;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.types.typing.MonomorphFrames.MonomorphFrame;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedAst.TypedSwitchCoverageCase;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.analysis.Scope;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCasePattern;

/**
 * What the body typer's collaborators (ExpressionTyper, CallResolver, StatementTyper, ClosureTyper, GenericInstantiation,
 * InlineConstantResolver) call back into. BodyTyper implements it and hands itself to each of them once.
 *
 * A default a method declares here only makes its parameter optional: the one that applies is BodyTyper's, which fills
 * it, as for any call through an interface (`DefaultArguments`).
 */
interface BodyTyping {
	// Expressions, statements and types.
	function typeExpression(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression;
	function typeExpressionId(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId;
	function typeArgumentId(expressions:compiler.syntax.AstExprList, index:Int, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId;
	function typeArgument(expressions:compiler.syntax.AstExprList, index:Int, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression;
	function typeWrittenId(value:compiler.syntax.AstExprRef, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId;
	function typeWritten(value:compiler.syntax.AstExprRef, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression;
	function typeVariable(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope):TypedExpression;
	function typeColumnarExpression(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId, scope:Scope,
			?expectedType:CompilerType, inferDynamicLambdaResult:Bool = false):TypedExpression;
	function typeColumnarExpressionId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId, scope:Scope,
			?expectedType:CompilerType, inferDynamicLambdaResult:Bool = false):compiler.types.TypedBody.TypedExprId;
	function typeColumnarBlockExpressionId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId;
	function typeVariableExpressionId(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope, expectedType:Null<CompilerType>, ?bound:compiler.types.analysis.Scope.LocalBinding,
			rawGeneric:Bool = false, receiver:Bool = false):compiler.types.TypedBody.TypedExprId;
	function typeBoundVariableId(binding:Null<compiler.types.analysis.Scope.LocalBinding>, name:String,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):compiler.types.TypedBody.TypedExprId;
	function coerceId(valueId:compiler.types.TypedBody.TypedExprId, expected:CompilerType, context:String,
			?code:DiagnosticCode, ?use:NullSafetyUse):compiler.types.TypedBody.TypedExprId;
	function coerceArgumentId(valueId:compiler.types.TypedBody.TypedExprId, expected:CompilerType, callee:String,
			position:Int, ?use:NullSafetyUse):compiler.types.TypedBody.TypedExprId;
	/** `declared`, the receiver of a method call, as the value the method is called on (`BodyTyper.methodReceiver`). */
	function methodReceiver(declared:TypedExpression):TypedExpression;
	function methodReceiverId(declaredId:compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId;

	function coerce(value:TypedExpression, expected:CompilerType, context:String, ?code:DiagnosticCode,
			?use:NullSafetyUse):TypedExpression;

	/**
	 * `coerce` for argument `position` (from 1) of a call to `callee`, its mismatch message spelled only on a mismatch. `use` is what
	 * the null-safety checker names it, by default the argument of the declared `callee`.
	 */
	function coerceArgument(value:TypedExpression, expected:CompilerType, callee:String, position:Int,
			?use:NullSafetyUse):TypedExpression;

	/** Whether `type` is a span, which `@:scoped` may mark (`ScopedSpans`). */
	function isSpanType(type:CompilerType):Bool;

	/** Fails unless parameter `name`, marked `@:scoped`, is a span. */
	function rejectUnscopable(name:String, type:CompilerType, span:compiler.core.Source.SourceSpan):Void;

	/** Records one argument against its corresponding parameter. */
	function recordBorrowedArgument(argument:TypedExpression, type:CompilerType, flag:Int):Void;
	function recordBorrowedArgumentId(argumentId:compiler.types.TypedBody.TypedExprId, type:CompilerType,
			flag:Int):Void;

	/** Records the arguments a call passes to parameters that do not keep them (`TypingContext.borrowedArguments`). */
	function recordBorrowedArguments(arguments:Array<TypedExpression>, types:Array<CompilerType>,
			flags:Array<Int>):Void;
	function recordBorrowedArgumentsId(argumentIds:Array<compiler.types.TypedBody.TypedExprId>,
			types:Array<CompilerType>, flags:Array<Int>):Void;

	function typeBuiltStatements(statements:Array<AstStatement>, scope:Scope, result:Null<CompilerType>):Void;
	function typeBuiltStatement(statement:AstStatement, scope:Scope,
			result:Null<CompilerType>):compiler.types.TypedBody.TypedStmtId;
	function typeColumnarBlock(body:compiler.syntax.AstBody, start:Int, count:Int, scope:Scope,
			result:Null<CompilerType>, ?prologue:compiler.syntax.AstBody):Void;
	var activeBuilder(get, never):compiler.types.TypedBody.TypedBodyBuilder;
	function pushBuilder(?borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>):compiler.types.TypedBody.TypedBodyBuilder;
	function finishBuilder(rootStart:Int, rootCount:Int):compiler.types.TypedBody;
	function abortBuilder():Void;
	function decodedId(build:compiler.types.TypedBody.TypedBodyBuilder->compiler.types.TypedBody
		.TypedExprId):TypedExpression;
	function settleMonomorphs(frame:MonomorphFrame, statements:Array<TypedStatement>):Array<TypedStatement>;
	function settleMonomorphsBody(frame:MonomorphFrame, body:compiler.types.TypedBody):compiler.types.TypedBody;
	function lowerType(type:AstType, span:SourceSpan):CompilerType;
	function functionResultType(fn:AstFunction, span:SourceSpan):CompilerType;
	function dynamicIndexId(indexId:compiler.types.TypedBody.TypedExprId):compiler.types.TypedBody.TypedExprId;
	function abstractIndexCallId(receiverId:compiler.types.TypedBody.TypedExprId, index:compiler.syntax.AstExprRef,
			stored:Null<compiler.syntax.AstExprRef>, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function arrayElementType(type:CompilerType, span:SourceSpan):CompilerType;
	function exhaustiveSwitch(type:CompilerType, cases:Array<TypedSwitchCase>):Bool;

	// Expression forms BodyTyper owns.
	function typeVariableExpression(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope, expectedType:Null<CompilerType>,
			?bound:compiler.types.analysis.Scope.LocalBinding, rawGeneric:Bool = false,
			receiver:Bool = false):TypedExpression;

	function typeReceiver(object:AstExpression, scope:Scope):TypedExpression;
	function typeColumnarReceiverId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function typeColumnarMemberId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function typeColumnarMethodCallId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId;
	function typeColumnarCallId(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId, scope:Scope,
			?expectedType:CompilerType):compiler.types.TypedBody.TypedExprId;

	function referenceBinding(referenceName:String, referenceSpan:SourceSpan, name:String,
			scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>;

	function localAt(expression:AstExpression, scope:Scope):Null<compiler.types.analysis.Scope.LocalBinding>;

	function typeMember(object:AstExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression;
	function contextualColumnarExpressionType(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstExprId,
			scope:Scope):Null<CompilerType>;

	// Functions, arguments and inline constants.
	function typeFunction(fn:AstFunction, ?owner:String, isStatic:Bool = false,
			?substitutions:Map<String, CompilerType>,
			?specializedName:String, ?abstractReceiver:CompilerType, ?physicalOwner:String,
			?ownerTypeArguments:Array<CompilerType>, ?inference:DeclarationTypeTable.FunctionInference):TypedFunction;
	function typeGenericBody(fn:AstFunction, owner:Null<String>, isStatic:Bool,
			terms:() -> {substitutions:Map<String, CompilerType>, receiver:Null<CompilerType>}):GenericBody;
	function elaborateFunction(body:GenericBody, specializedName:Null<String>, physicalOwner:Null<String>,
			ownerTypeArguments:Null<Array<CompilerType>>, elaboration:GenericElaboration):TypedFunction;
	function argumentTypesOf(fn:AstFunction, ?substitutions:Map<String, CompilerType>):Array<CompilerType>;
	function elaborateBoundary(value:TypedExpression, target:CompilerType):TypedExpression;
	function elaborateCast(value:TypedExpression, target:CompilerType, span:SourceSpan,
			fromDynamic:Bool):TypedExpression;
	function elaborateCastId(valueId:compiler.types.TypedBody.TypedExprId, target:CompilerType, span:SourceSpan,
			fromDynamic:Bool):compiler.types.TypedBody.TypedExprId;
	function elaborateBinding(value:TypedExpression, target:CompilerType):TypedExpression;
	function elaborateOperation(operation:compiler.types.TypedAst.ParameterOperation, arguments:Array<TypedExpression>,
			span:compiler.core.Source.SourceSpan):TypedExpression;
	function elaborateName(provisional:String, map:CompilerType->CompilerType):String;
	function elaborateDecision(decision:compiler.types.TypedAst.ParameterDecision, values:Array<TypedExpression>,
			@:escaping map:CompilerType->CompilerType):TypedExpression;
	function elaborateGenericCall(call:compiler.types.TypedAst.ParameterGenericCall, arguments:Array<TypedExpression>,
			span:compiler.core.Source.SourceSpan, @:escaping represent:CompilerType->CompilerType):TypedExpression;
	function typeDefaultExpression(argument:AstArgument, expected:CompilerType,
			declarationName:String):TypedExpression;
	function typeDefaultExpressionId(argument:AstArgument, expected:CompilerType,
			declarationName:String):compiler.types.TypedBody.TypedExprId;
	function posInfosExpression(span:SourceSpan):AstExpression;
	function typeInlineInitializer(field:compiler.syntax.Ast.AstField, owner:String, expected:Null<CompilerType>,
			typeParameters:Array<String>):TypedExpression;

	// Members, fields and receivers.
	function findFieldType(type:CompilerType, name:String):Null<CompilerType>;
	function fieldType(type:CompilerType, name:String, span:SourceSpan):CompilerType;
	function typedMember(typedObject:TypedExpression, name:String, span:SourceSpan):TypedExpression;
	function typedMemberWithFlow(object:TypedExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression;
	function typedMemberWithFlowId(objId:compiler.types.TypedBody.TypedExprId, name:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function resolveReceiver(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope):Null<TypedExpression>;
	function resolveReceiverId(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function lexicalMethod(name:String):Null<SemanticMethodInfo>;
	function findStaticFieldNullable(className:String, name:String):Null<{owner:String, type:CompilerType}>;
	function findStaticField(className:String, name:String, span:SourceSpan):{owner:String, type:CompilerType};
	function rejectInlineFieldMutation(owner:String, name:String, span:SourceSpan):Void;
	function writeReceiver(object:TypedExpression, name:String, span:SourceSpan, scope:Scope):TypedExpression;
	function writeReceiverId(objectId:compiler.types.TypedBody.TypedExprId, name:String, span:SourceSpan,
			scope:Scope):compiler.types.TypedBody.TypedExprId;
	function propertySetterCall(object:TypedExpression, setter:String, value:TypedExpression,
			span:SourceSpan):TypedExpression;
	function propertySetterCallId(objectId:compiler.types.TypedBody.TypedExprId, setter:String,
			valueId:compiler.types.TypedBody.TypedExprId, span:SourceSpan):compiler.types.TypedBody.TypedExprId;
	function accessorPropertyWrite(object:TypedExpression, name:String, valueExpr:compiler.syntax.AstExprRef,
			span:SourceSpan, scope:Scope, ?assigned:AssignedValue):Null<TypedExpression>;
	function accessorPropertyWriteId(objectId:compiler.types.TypedBody.TypedExprId, name:String,
			valueExpr:compiler.syntax.AstExprRef, span:SourceSpan, scope:Scope,
			?assigned:AssignedValue):compiler.types.TypedBody.TypedExprId;
	/** An assignment used as a value (`AssignmentValue`), with Haxe's value: see `StatementTyper.typeAssignmentValue`. */
	function typeAssignmentValue(body:compiler.syntax.AstBody, id:compiler.syntax.AstBody.AstStmtId, span:SourceSpan,
			scope:Scope):TypedExpression;
	function implicitReceiver(span:SourceSpan, scope:Scope):TypedExpression;
	function implicitReceiverId(span:SourceSpan, scope:Scope):compiler.types.TypedBody.TypedExprId;

	// Captured locals.
	function bindCell(binding:compiler.types.analysis.Scope.LocalBinding, type:CompilerType):Void;

	// Switch rules, shared by statement switches and switch expressions.
	function typePatternValue(value:AstExpression, scope:Scope, expected:CompilerType):TypedExpression;
	function requireCaseConstant(value:TypedExpression):TypedExpression;
	function switchCasePattern(value:AstExpression, expected:CompilerType, scope:Scope):SwitchCasePattern;
	function rejectMatchPatternVariable(span:SourceSpan):Void;
	function enterStructureSwitch(span:SourceSpan, columns:Array<String>):Void;
	function leaveStructureSwitch():Void;
	function structureSwitchColumns(span:SourceSpan):Null<Array<String>>;
	function switchTuplePattern(value:AstExpression, elementTypes:Array<CompilerType>, caseSpan:SourceSpan,
			scope:Scope):SwitchCasePattern;

	/** The type constant cases compare as (the subject's, or the value type of a nullable one), or null when none apply. */
	function switchConstantType(subject:CompilerType):Null<CompilerType>;

	function switchArrayPatternKey(pattern:TypedSwitchArrayPattern):Null<String>;
	function switchCaseKey(value:TypedExpression, predicates:Array<TypedSwitchPredicate>):Null<String>;

	/** While a case's pattern is typed, the names it binds, in order (`SwitchCaseTyper`); null otherwise. */
	var patternNames:Null<Array<{
		name:String,
		type:CompilerType,
		span:SourceSpan,
		binding:compiler.types.analysis.Scope.LocalBinding
	}>>;

	function isAssignableTo(actual:CompilerType, expected:CompilerType):Bool;

	function enumCaseCovered(type:CompilerType, constructorIndex:Int, cases:Array<TypedSwitchCoverageCase>):Bool;

	/** The values of a closed enum abstract keyed as switch cases are (with `null` for a nullable one), or null when the subject is not one. */
	function closedEnumAbstractValues(type:CompilerType):Null<Array<{name:String, key:String}>>;

	/** What a switch over a closed `type` throws for a value none of its cases name. */
	function unmatchedValue(type:CompilerType, span:SourceSpan):TypedExpression;

	/** What a switch over `type` that leaves out `missing` reports. */
	function missingEnumAbstractValues(type:CompilerType, missing:Array<String>):String;

	/** The enum abstract value `name` names, qualified (`Color.Blue`) or bare (`Blue`), or null when it names none. */
	function enumAbstractValueReference(name:String, span:SourceSpan):Null<TypedExpression>;
}
