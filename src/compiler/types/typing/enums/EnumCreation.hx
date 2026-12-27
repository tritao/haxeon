package compiler.types.typing.enums;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.typing.ThrownValue;
import compiler.types.typing.TypingSession;

/**
 * Haxe's `Type.createEnumIndex`, `Type.createEnum` and `Type.allEnums`, intrinsics, and the `runtime.EnumOf` functions of the
 * same names that `haxe.EnumTools` calls. On an enum named where they are called (`Type.createEnumIndex(Color, i)`) they are
 * written out as a choice on the constructor, so they need no runtime enum descriptor. On an enum held as a value (`Enum<T>`)
 * they are ordinary code in `runtime.EnumOf`, whose native (`CREATE_NATIVE`) calls the enum's creator: the same choice, made
 * once per enum as a helper (`creator`), that the native reaches through the enum's descriptor. Both throw what HashLink's
 * `Type` throws: for an index out of range, an unknown name, a constructor with arguments given none, or a count of arguments
 * its constructor does not take.
 */
class EnumCreation {
	static inline final TEMPORARY_PREFIX = "$enum-creation:";

	/**
	 * The native that makes a value of an enum held as a value. Typed code that calls it asks for the program's enum creators
	 * (`EnumEqualityGenerator.requestCreators`): a program that does not reach it types none.
	 */
	public static inline final CREATE_NATIVE = "runtime.EnumOf.nativeCreate";

	/**
	 * The functions written out on an enum named where they are called, each to the `Type` function it is. `Type`'s are
	 * intrinsics without a body: on an enum held as a value each is a call of `runtime.EnumOf`'s function of its name
	 * (`held`), so a call on a named enum reaches no body that calls the native, which would type every enum's creator.
	 */
	public static final FUNCTIONS:Map<String, String> = [
		StdlibNames.TYPE_CREATE_ENUM_INDEX => StdlibNames.TYPE_CREATE_ENUM_INDEX,
		HELD_CREATE_ENUM_INDEX => StdlibNames.TYPE_CREATE_ENUM_INDEX,
		StdlibNames.TYPE_CREATE_ENUM => StdlibNames.TYPE_CREATE_ENUM,
		HELD_CREATE_ENUM => StdlibNames.TYPE_CREATE_ENUM,
		StdlibNames.TYPE_ALL_ENUMS => StdlibNames.TYPE_ALL_ENUMS,
		HELD_ALL_ENUMS => StdlibNames.TYPE_ALL_ENUMS
	];

	static inline final HELD_CREATE_ENUM_INDEX = "runtime.EnumOf.createEnumIndex";

	static inline final HELD_CREATE_ENUM = "runtime.EnumOf.createEnum";
	static inline final HELD_ALL_ENUMS = "runtime.EnumOf.allEnums";

	/**
	 * The `runtime.EnumOf` function a call of `name` on an enum held as a value is: `Type`'s intrinsic's, whose signature it has;
	 * null for one of `runtime.EnumOf`'s own, an ordinary call.
	 */
	public static function held(name:String):Null<String>
		return switch name {
			case StdlibNames.TYPE_CREATE_ENUM_INDEX: HELD_CREATE_ENUM_INDEX;
			case StdlibNames.TYPE_CREATE_ENUM: HELD_CREATE_ENUM;
			case StdlibNames.TYPE_ALL_ENUMS: HELD_ALL_ENUMS;
			default: null;
		};

	public static function handles(name:String):Bool
		return FUNCTIONS.exists(name);

	/** The call `name(arguments)` written out on the enum its first argument names; null when it names none (a held enum). */
	public static function expand(session:TypingSession, name:String, arguments:Array<AstExpression>,
			span:SourceSpan, expectedType:Null<CompilerType>):Null<AstExpression> {
		var kind = FUNCTIONS.get(name), allEnums = kind == StdlibNames.TYPE_ALL_ENUMS;
		if (allEnums ? arguments.length != 1 : arguments.length < 2 || arguments.length > 3)
			fail(DiagnosticCode.CALL_FORM,
				'Function "$name" expects ${allEnums ? "1 argument" : "2 or 3 arguments"}, got ${arguments.length}',
				span);
		var enumName = switch arguments[0] {
			case Variable(value, _) if (session.hasEnum(value)): value;
			default: return null;
		},
			declaration:AstEnum = session.enumDecls.get(enumName),
			cases = declaration.cases;
		// A generic enum's arguments come from the expected type, as Haxe infers them; with nothing to infer them from, they
		// are Dynamic. The type is written out for any enum: where every constructor takes arguments and none are given, each
		// choice throws, and nothing else says what the call makes.
		var inferred = switch expectedType {
			case TInstance(NominalKind.Enum, expectedName, _) | TNullable(TInstance(NominalKind.Enum, expectedName, _)):
				expectedName.name == enumName;
			case TArray(TInstance(NominalKind.Enum, expectedName, _)): allEnums && expectedName.name == enumName;
			default: false;
		};
		function typed(value:AstExpression):AstExpression {
			if (inferred)
				return value;
			var type = declaration.typeParameters.length == 0 ? NamedType(enumName) : dynamicType(enumName,
				declaration);
			return CheckType(value, allEnums ? ArrayType(type) : type, span);
		}
		if (allEnums)
			return typed(ArrayLiteral([
				for (index in 0...cases.length)
					if (cases[index].params.length == 0) Variable(constructor(enumName, cases, index), span)
			], span));
		var index = temporary(session, "index"), statements:Array<AstStatement> = [];
		// `Type.createEnum` looks the name up first, then creates as `createEnumIndex` does.
		if (kind == StdlibNames.TYPE_CREATE_ENUM) {
			var constructorName = temporary(session, "name"),
				unknown = 'Unknown enum constructor ${display(enumName)}.',
				found = ThrownValue.generated(Add(StringLiteral(unknown, span),
					TemporaryVariable(constructorName, span),
					span), span);
			var candidate = cases.length;
			while (--candidate >= 0)
				found = Conditional(Equal(TemporaryVariable(constructorName, span),
					StringLiteral(cases[candidate].name, span),
					span), IntegerLiteral(candidate, span), found, span);
			statements.push(TemporaryDeclaration(constructorName, StringType, arguments[1], span));
			statements.push(TemporaryDeclaration(index, IntType, found, span));
		} else {
			statements.push(TemporaryDeclaration(index, IntType, arguments[1], span));
			statements.push(checkIndex(enumName, cases.length, index, span));
		}
		var parameters = temporary(session, "parameters");
		if (arguments.length == 3)
			statements.push(TemporaryDeclaration(parameters, NullableType(ArrayType(NamedType("Dynamic"))),
				arguments[2], span));
		function withoutArguments(candidate:Int):AstExpression
			return ThrownValue.generated(StringLiteral('Constructor ${display(enumName)}.${cases[candidate].name} takes parameters',
				span), span);
		var given = arguments.length == 3 ? parameters : null;
		return typed(BlockExpression(statements,
			choice(enumName, cases, index, given, withoutArguments, value -> value, span),
			span));
	}

	/**
	 * The body of the creator of the enum `enumName` (`EnumEqualityGenerator`): the value of the case `index` made with
	 * `parameters`, as `Type.createEnumIndex` makes it on the enum named, as `Dynamic`; but null where that throws for a case
	 * with arguments given none, which `Type.allEnums` skips and `Type.createEnumIndex` throws for, naming the case.
	 */
	public static function creator(session:TypingSession, enumName:String, index:TemporaryLocal,
			parameters:TemporaryLocal, span:SourceSpan):AstExpression {
		var declaration:AstEnum = session.enumDecls.required(enumName);
		final type = declaration.typeParameters.length == 0 ? null : dynamicType(enumName, declaration);
		return BlockExpression([checkIndex(enumName, declaration.cases.length, index, span)],
			choice(enumName, declaration.cases, index, parameters, _ -> NullLiteral(span),
			value -> {
				var t = type;
				t == null ? value : CheckType(value, t, span);
			}, span), span);
	}

	/**
	 * The case held by `index` made with the arguments held by `parameters` (none when null): `withoutArguments(case)` where
	 * that case takes arguments and none are given, and each value made `typed`.
	 */
	static function choice(enumName:String, cases:Array<compiler.syntax.Ast.AstEnumCase>, index:TemporaryLocal,
			parameters:Null<TemporaryLocal>, withoutArguments:(Int) -> AstExpression,
			typed:(AstExpression) -> AstExpression,
			span:SourceSpan):AstExpression {
		function choose(of:(Int) -> AstExpression):AstExpression {
			// No index of an enum without constructors is in range.
			if (cases.length == 0)
				return ThrownValue.generated(StringLiteral('Invalid enum index ${display(enumName)}', span), span);
			var chosen = of(cases.length - 1), candidate = cases.length - 1;
			while (--candidate >= 0)
				chosen = Conditional(Equal(TemporaryVariable(index, span), IntegerLiteral(candidate, span), span),
					of(candidate),
					chosen, span);
			return chosen;
		}
		function unargued(candidate:Int):AstExpression
			return cases[candidate].params.length == 0 ? typed(Variable(constructor(enumName, cases, candidate), span))
				: withoutArguments(candidate);
		if (parameters == null)
			return choose(unargued);
		var given = TemporaryVariable(parameters, span);
		function argued(candidate:Int):AstExpression {
			var count = cases[candidate].params.length, name = constructor(enumName, cases, candidate);
			var created = count == 0 ? Variable(name, span) : Call(name, [
				for (field in 0...count)
					Index(given, IntegerLiteral(field, span), span)
			], span);
			var wrong = 'Constructor ${display(enumName)}.${cases[candidate].name} does not takes ',
				length = Member(given, "length", span);
			return Conditional(Equal(length, IntegerLiteral(count, span), span), typed(created),
				ThrownValue.generated(Add(Add(StringLiteral(wrong, span), length, span),
				StringLiteral(" parameters", span),
				span), span), span);
		}
		return Conditional(Or(Equal(given, NullLiteral(span), span),
			Equal(Member(given, "length", span), IntegerLiteral(0, span), span), span), choose(unargued),
			choose(argued), span);
	}

	/** Throws for an `index` outside the enum's `count` cases. */
	static function checkIndex(enumName:String, count:Int, index:TemporaryLocal, span:SourceSpan):AstStatement
		return If(Or(Less(TemporaryVariable(index, span), IntegerLiteral(0, span), span),
			GreaterEqual(TemporaryVariable(index, span), IntegerLiteral(count, span), span), span),
			[ThrownValue.generatedStatement(Add(StringLiteral('Invalid enum index ${display(enumName)}.', span),
			TemporaryVariable(index, span),
			span), span)],
			[], span);

	static function constructor(enumName:String, cases:Array<compiler.syntax.Ast.AstEnumCase>, index:Int):String
		return enumName + "." + cases[index].name;

	/** The enum at `Dynamic` arguments, what a generic enum is made as when nothing tells its arguments. */
	static function dynamicType(enumName:String, declaration:AstEnum):AstType
		return AppliedType(enumName, [for (_ in declaration.typeParameters) NamedType("Dynamic")]);

	static function display(enumName:String):String
		return compiler.semantic.SemanticSignature.display(TInstance(NominalKind.Enum, DeclarationId.of(enumName), []));

	static function temporary(session:TypingSession, purpose:String):TemporaryLocal
		return session.numberedTemporary(TEMPORARY_PREFIX + '$purpose:');

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
