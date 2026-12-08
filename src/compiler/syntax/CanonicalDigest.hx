package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.query.WideDigest;
import compiler.syntax.Ast;

/** How positions count in the digest of a canonical form (`CanonicalDigest`). */
enum abstract PositionsCount(Int) {
	/** Not at all: a reader sees the structure and the names, not where they are. */
	var Ignored = 0;

	/** By file and line: debug metadata names lines, so code copied or inlined into a reader carries them. */
	var Lines = 1;

	/** By offset: a generic function's specializations name their lambdas and debug mappings by offset. */
	var Offsets = 2;
}

/**
 * Digests the canonical form of a declaration, or of a part of one, into a `WideDigest`: the syntax with its names resolved, and
 * its positions as a `PositionsCount` counts them. Two forms with the same digest mean the same to a reader, so a print stored
 * for a fact is compared with the fact's new print instead of with the tree it was made from (`DeclarationPrints`). `skipped`
 * names the parts of the syntax objects a digest leaves out (`statements`, `initializer`, `values`, `fields`, `methods`,
 * `defaultValue`, `cases`), which are facts of their own. Every kind of node is matched by name, so a kind added to `Ast` does
 * not compile here until it is digested.
 */
class CanonicalDigest {
	final digest:WideDigest;
	var positions = PositionsCount.Ignored;
	var skippedParts:Null<Array<String>> = null;

	public function new(digest:WideDigest) {
		this.digest = digest;
	}

	function with(positions:PositionsCount, skipped:Null<Array<String>>):CanonicalDigest {
		this.positions = positions;
		skippedParts = skipped;
		return this;
	}

	function skips(part:String):Bool {
		var parts = skippedParts;
		return parts != null && parts.indexOf(part) >= 0;
	}

	public function functionDeclaration(fn:AstFunction, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astFunction(fn);

	public function statements(statements:Array<AstStatement>, positions:PositionsCount):Void
		with(positions, null).array(statements, astStatement);

	/** Expressions any of which may be absent, such as the default values of a function's arguments. */
	public function expressions(expressions:Array<Null<AstExpression>>, positions:PositionsCount):Void {
		with(positions, null);
		digest.int(expressions.length);
		for (expression in expressions)
			optional(expression, astExpression);
	}

	public function expression(expression:Null<AstExpression>, positions:PositionsCount):Void
		with(positions, null).optional(expression, astExpression);

	public function classDeclaration(decl:AstClass, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astClass(decl);

	public function fields(fields:Array<AstField>, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).array(fields, astField);

	public function field(field:AstField, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astField(field);

	public function enumDeclaration(decl:AstEnum, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astEnum(decl);

	public function enumCase(enumCase:AstEnumCase, positions:PositionsCount):Void
		with(positions, null).astEnumCase(enumCase);

	public function abstractDeclaration(decl:AstAbstract, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astAbstract(decl);

	public function abstractValues(values:Null<Array<AstEnumAbstractValue>>, positions:PositionsCount):Void
		with(positions, null).optionalArray(values, astEnumAbstractValue);

	public function interfaceDeclaration(decl:AstInterface, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astInterface(decl);

	public function alias(decl:AstTypeAlias, positions:PositionsCount):Void
		with(positions, null).astTypeAlias(decl);

	/** Whether two aliases have the same digest: the same canonical form, positions counted as `positions` counts them. */
	public static function sameAliases(left:AstTypeAlias, right:AstTypeAlias, positions:PositionsCount):Bool {
		var digest = new WideDigest(), canonical = new CanonicalDigest(digest);
		canonical.alias(left, positions);
		digest.finish();
		var first = digest.first, second = digest.second, third = digest.third, fourth = digest.fourth;
		canonical.alias(right, positions);
		digest.finish();
		return first == digest.first && second == digest.second && third == digest.third && fourth == digest.fourth;
	}

	/** What was written at a reference (`AstReference`), or that nothing was recorded. */
	function reference(reference:Null<AstReference>):Void {
		if (reference == null) {
			digest.int(0);
			return;
		}
		digest.int(1);
		bool(reference.isBare);
		optionalString(reference.written);
	}

	function span(span:SourceSpan):Void {
		optionalString(span.generatedReason);
		switch positions {
			case Ignored:
			case Lines:
				string(span.file.path);
				int(span.file.text.length == 0 ? 0 : span.file.lineAt(span.start));
			case Offsets:
				string(span.file.path);
				int(span.start);
				int(span.end);
		}
	}

	function temporary(local:TemporaryLocal):Void
		string(local.name);

	function interfaceDefault(value:Null<AstInterfaceDefault>):Void {
		digest.bool(value != null);
		if (value == null)
			return;
		string(value.owner);
		optionalStrings(value.typeParameters);
		array(value.typeArguments, astType);
	}

	function array<T>(values:Array<T>, each:T->Void):Void {
		digest.int(values.length);
		for (value in values)
			each(value);
	}

	function optional<T>(value:Null<T>, each:T->Void):Void {
		digest.bool(value != null);
		if (value != null)
			each(value);
	}

	function optionalArray<T>(values:Null<Array<T>>, each:T->Void):Void {
		digest.bool(values != null);
		if (values != null)
			array(values, each);
	}

	inline function string(value:String):Void
		digest.string(value);

	inline function int(value:Int):Void
		digest.int(value);

	inline function bool(value:Bool):Void
		digest.bool(value);

	inline function visibility(value:AstVisibility):Void
		digest.int(cast value);

	function float(value:Float):Void {
		var bits = haxe.io.FPHelper.doubleToI64(value);
		digest.int(bits.low);
		digest.int(bits.high);
	}

	function int64(value:haxe.Int64):Void {
		digest.int(value.low);
		digest.int(value.high);
	}

	function optionalString(value:Null<String>):Void {
		digest.bool(value != null);
		if (value != null)
			digest.string(value);
	}

	function optionalBool(value:Null<Bool>):Void
		digest.int(value == null ? 2 : value ? 1 : 0);

	function strings(values:Array<String>):Void {
		digest.int(values.length);
		for (value in values)
			digest.string(value);
	}

	function optionalStrings(values:Null<Array<String>>):Void {
		digest.bool(values != null);
		if (values != null)
			strings(values);
	}

	function ints(values:Array<Int>):Void {
		digest.int(values.length);
		for (value in values)
			digest.int(value);
	}

	function astType(node:AstType):Void
		switch node {
			case IntType:
				digest.int(0);
			case BoolType:
				digest.int(1);
			case FloatType:
				digest.int(2);
			case StringType:
				digest.int(3);
			case VoidType:
				digest.int(4);
			case InferredType:
				digest.int(5);
			case ErrorType(v0):
				digest.int(6);
				span(v0);
			case NativeAbstractType(v0, v1):
				digest.int(7);
				string(v0);
				string(v1);
			case NamedType(v0):
				digest.int(8);
				string(v0);
			case AppliedType(v0, v1):
				digest.int(9);
				string(v0);
				array(v1, astType);
			case ArrayType(v0):
				digest.int(10);
				astType(v0);
			case MapType(v0, v1):
				digest.int(11);
				astType(v0);
				astType(v1);
			case NullableType(v0):
				digest.int(12);
				astType(v0);
			case FunctionType(v0, v1, v2):
				digest.int(13);
				array(v0, astType);
				astType(v1);
				ints(v2);
			case AnonymousType(v0):
				digest.int(14);
				array(v0, astAnonymousField);
		}

	function astExpression(node:AstExpression):Void
		switch node {
			case AnnotatedExpression(v0, v1, v2):
				digest.int(0);
				scopeMetadata(v0);
				astExpression(v1);
				span(v2);
			case IntegerLiteral(v0, v1):
				digest.int(1);
				int(v0);
				span(v1);
			case HexBitsLiteral(v0, v1):
				digest.int(71);
				int(v0);
				span(v1);
			case Int64Literal(v0, v1):
				digest.int(2);
				int64(v0);
				span(v1);
			case FloatLiteral(v0, v1):
				digest.int(3);
				float(v0);
				span(v1);
			case StringLiteral(v0, v1):
				digest.int(4);
				string(v0);
				span(v1);
			case BoolLiteral(v0, v1):
				digest.int(5);
				bool(v0);
				span(v1);
			case NullLiteral(v0):
				digest.int(6);
				span(v0);
			case BreakExpression(v0):
				digest.int(7);
				span(v0);
			case ContinueExpression(v0):
				digest.int(8);
				span(v0);
			case Unreachable(v0):
				digest.int(9);
				span(v0);
			case EmptyExpression(v0):
				digest.int(10);
				span(v0);
			case ErrorExpression(v0):
				digest.int(11);
				span(v0);
			case Variable(v0, v1, v2):
				digest.int(12);
				string(v0);
				span(v1);
				reference(v2);
			case TemporaryVariable(v0, v1):
				digest.int(13);
				temporary(v0);
				span(v1);
			case DeclaredVariable(v0, v1, v2):
				digest.int(14);
				string(v0);
				int(v1);
				span(v2);
			case Member(v0, v1, v2):
				digest.int(15);
				astExpression(v0);
				string(v1);
				span(v2);
			case Add(v0, v1, v2):
				digest.int(16);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Sub(v0, v1, v2):
				digest.int(17);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Mul(v0, v1, v2):
				digest.int(18);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Div(v0, v1, v2):
				digest.int(19);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Mod(v0, v1, v2):
				digest.int(20);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case BitAnd(v0, v1, v2):
				digest.int(21);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case BitXor(v0, v1, v2):
				digest.int(22);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case BitOr(v0, v1, v2):
				digest.int(23);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case ShiftLeft(v0, v1, v2):
				digest.int(24);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case ShiftRight(v0, v1, v2):
				digest.int(25);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case UnsignedShiftRight(v0, v1, v2):
				digest.int(26);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Negate(v0, v1):
				digest.int(27);
				astExpression(v0);
				span(v1);
			case Less(v0, v1, v2):
				digest.int(28);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case LessEqual(v0, v1, v2):
				digest.int(29);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Greater(v0, v1, v2):
				digest.int(30);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case GreaterEqual(v0, v1, v2):
				digest.int(31);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Equal(v0, v1, v2):
				digest.int(32);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case NotEqual(v0, v1, v2):
				digest.int(33);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Not(v0, v1):
				digest.int(34);
				astExpression(v0);
				span(v1);
			case Propagate(v0, v1):
				digest.int(35);
				astExpression(v0);
				span(v1);
			case And(v0, v1, v2):
				digest.int(36);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Or(v0, v1, v2):
				digest.int(37);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Conditional(v0, v1, v2, v3):
				digest.int(38);
				astExpression(v0);
				astExpression(v1);
				astExpression(v2);
				span(v3);
			case BlockExpression(v0, v1, v2):
				digest.int(39);
				array(v0, astStatement);
				astExpression(v1);
				span(v2);
			case Capture(v0, v1, v2):
				digest.int(40);
				string(v0);
				astExpression(v1);
				span(v2);
			case Extractor(v0, v1, v2):
				digest.int(41);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Spread(v0, v1):
				digest.int(42);
				astExpression(v0);
				span(v1);
			case NamedArgument(v0, v1, v2):
				digest.int(43);
				string(v0);
				astExpression(v1);
				span(v2);
			case DefaultArgument(v0):
				digest.int(44);
				span(v0);
			case ThrowExpression(v0, v1):
				digest.int(45);
				astExpression(v0);
				span(v1);
			case Cast(v0, v1, v2):
				digest.int(46);
				astExpression(v0);
				optional(v1, astType);
				span(v2);
			case CheckType(v0, v1, v2):
				digest.int(47);
				astExpression(v0);
				astType(v1);
				span(v2);
			case TextOf(v0, v1):
				digest.int(48);
				astExpression(v0);
				span(v1);
			case IsType(v0, v1, v2):
				digest.int(49);
				astExpression(v0);
				astType(v1);
				span(v2);
			case GenericCall(v0, v1, v2):
				digest.int(50);
				astExpression(v0);
				array(v1, astType);
				span(v2);
			case SwitchExpression(v0, v1, v2, v3):
				digest.int(51);
				astExpression(v0);
				array(v1, astSwitchExpressionCase);
				optional(v2, astExpression);
				span(v3);
			case ObjectLiteral(v0, v1):
				digest.int(52);
				array(v0, astObjectField);
				span(v1);
			case ArrayLiteral(v0, v1):
				digest.int(53);
				array(v0, astExpression);
				span(v1);
			case MapLiteral(v0, v1):
				digest.int(54);
				array(v0, astMapEntry);
				span(v1);
			case ArrayComprehension(v0, v1, v2, v3, v4, v5, v6, _, _):
				digest.int(55);
				string(v0);
				optionalString(v1);
				astExpression(v2);
				optional(v3, astExpression);
				astExpression(v4);
				bool(v5);
				span(v6);
			case MapComprehension(v0, v1, v2, v3, v4, v5, v6, _, _):
				digest.int(56);
				string(v0);
				optionalString(v1);
				astExpression(v2);
				optional(v3, astExpression);
				astExpression(v4);
				astExpression(v5);
				span(v6);
			case Range(v0, v1, v2):
				digest.int(57);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case Call(v0, v1, v2, v3):
				digest.int(58);
				string(v0);
				array(v1, astExpression);
				span(v2);
				reference(v3);
			case NativeLayoutQuery(v0, v1, v2, v3):
				digest.int(59);
				nativeLayoutQueryKind(v0);
				astType(v1);
				optionalString(v2);
				span(v3);
			case KeyPathLiteral(v0, v1, v2):
				digest.int(60);
				astType(v0);
				strings(v1);
				span(v2);
			case ClosureCall(v0, v1, v2):
				digest.int(61);
				astExpression(v0);
				array(v1, astExpression);
				span(v2);
			case MethodCall(v0, v1, v2, v3):
				digest.int(62);
				astExpression(v0);
				string(v1);
				array(v2, astExpression);
				span(v3);
			case New(v0, v1, v2):
				digest.int(63);
				string(v0);
				array(v1, astExpression);
				span(v2);
			case NewGeneric(v0, v1, v2, v3):
				digest.int(64);
				string(v0);
				array(v1, astType);
				array(v2, astExpression);
				span(v3);
			case NewArray(v0, v1, v2):
				digest.int(65);
				astType(v0);
				astExpression(v1);
				span(v2);
			case NewMap(v0, v1, v2):
				digest.int(66);
				astType(v0);
				astType(v1);
				span(v2);
			case Index(v0, v1, v2):
				digest.int(67);
				astExpression(v0);
				astExpression(v1);
				span(v2);
			case PostfixIncrement(v0, v1, v2):
				digest.int(68);
				astExpression(v0);
				int(v1);
				span(v2);
			case AssignmentValue(v0, v1):
				digest.int(69);
				astStatement(v0);
				span(v1);
			case Lambda(v0, v1, v2, v3, v4, v5, vg):
				digest.int(70);
				array(v0, astArgument);
				array(v1, astStatement);
				digest.string(v2);
				span(v3);
				optionalBool(v4);
				optionalBool(v5);
				digest.bool(vg != null);
				if (vg != null) {
					strings(vg.parameters);
					array(vg.constraints, astTypeConstraint);
				}
		}

	function astStatement(node:AstStatement):Void
		switch node {
			case AnnotatedStatement(v0, v1, v2):
				digest.int(0);
				scopeMetadata(v0);
				astStatement(v1);
				span(v2);
			case ErrorStatement(v0):
				digest.int(1);
				span(v0);
			case UninitializedDeclaration(v0, v1, v2, _):
				digest.int(2);
				string(v0);
				astType(v1);
				span(v2);
			case VarDeclaration(v0, v1, v2, v3, _):
				digest.int(3);
				string(v0);
				optional(v1, astType);
				astExpression(v2);
				span(v3);
			case ScopedDeclaration(v0, v1, v2, v3, _):
				digest.int(4);
				string(v0);
				optional(v1, astType);
				astExpression(v2);
				span(v3);
			case Assignment(v0, v1, v2, _, v4):
				digest.int(5);
				string(v0);
				astExpression(v1);
				span(v2);
				reference(v4);
			case TemporaryDeclaration(v0, v1, v2, v3):
				digest.int(6);
				temporary(v0);
				optional(v1, astType);
				astExpression(v2);
				span(v3);
			case TemporaryAssignment(v0, v1, v2):
				digest.int(7);
				temporary(v0);
				astExpression(v1);
				span(v2);
			case DeclaredAssignment(v0, v1, v2, v3):
				digest.int(8);
				string(v0);
				int(v1);
				astExpression(v2);
				span(v3);
			case IndexAssignment(v0, v1, v2, v3):
				digest.int(9);
				astExpression(v0);
				astExpression(v1);
				astExpression(v2);
				span(v3);
			case FieldAssignment(v0, v1, v2, v3):
				digest.int(10);
				astExpression(v0);
				string(v1);
				astExpression(v2);
				span(v3);
			case Return(v0, v1):
				digest.int(11);
				astExpression(v0);
				span(v1);
			case ReturnVoid(v0):
				digest.int(12);
				span(v0);
			case Throw(v0, v1):
				digest.int(13);
				astExpression(v0);
				span(v1);
			case Defer(v0, v1):
				digest.int(14);
				array(v0, astStatement);
				span(v1);
			case Try(v0, v1, v2):
				digest.int(15);
				array(v0, astStatement);
				array(v1, astCatch);
				span(v2);
			case If(v0, v1, v2, v3):
				digest.int(16);
				astExpression(v0);
				array(v1, astStatement);
				array(v2, astStatement);
				span(v3);
			case While(v0, v1, v2):
				digest.int(17);
				astExpression(v0);
				array(v1, astStatement);
				span(v2);
			case DoWhile(v0, v1, v2):
				digest.int(18);
				array(v0, astStatement);
				astExpression(v1);
				span(v2);
			case ForIn(v0, v1, v2, v3, v4, _, _):
				digest.int(19);
				string(v0);
				optionalString(v1);
				astExpression(v2);
				array(v3, astStatement);
				span(v4);
			case Break(v0):
				digest.int(20);
				span(v0);
			case Continue(v0):
				digest.int(21);
				span(v0);
			case Switch(v0, v1, v2, v3, v4):
				digest.int(22);
				astExpression(v0);
				array(v1, astSwitchCase);
				array(v2, astStatement);
				bool(v3);
				span(v4);
			case Increment(v0, v1, v2, v3):
				digest.int(23);
				string(v0);
				int(v1);
				span(v2);
				reference(v3);
			case Expression(v0, v1):
				digest.int(24);
				astExpression(v0);
				span(v1);
		}

	function scopeMetadata(node:ScopeMetadata):Void
		switch node {
			case PrivateAccess:
				digest.int(0);
			case NullSafetyOff:
				digest.int(1);
			case NullableOnly:
				digest.int(2);
		}

	function nativeLayoutQueryKind(node:NativeLayoutQueryKind):Void
		switch node {
			case SizeOf:
				digest.int(0);
			case AlignOf:
				digest.int(1);
			case OffsetOf:
				digest.int(2);
			case TypeInfo:
				digest.int(3);
		}

	function astFieldAccess(node:AstFieldAccess):Void
		switch node {
			case DefaultAccess:
				digest.int(0);
			case NullAccess:
				digest.int(1);
			case NeverAccess:
				digest.int(2);
			case GetAccess:
				digest.int(3);
			case SetAccess:
				digest.int(4);
			case DynamicAccess:
				digest.int(5);
		}

	function astAnonymousField(node:AstAnonymousField):Void {
		string(node.name);
		astType(node.type);
		bool(node.optional);
		bool(node.isFinal);
		array(node.metadata, astMetadata);
		span(node.span);
	}

	function astArgument(node:AstArgument):Void {
		string(node.name);
		astType(node.type);
		span(node.span);
		bool(node.optional);
		if (!skips("defaultValue"))
			optional(node.defaultValue, astExpression);
		optional(node.local, temporary);
		optionalArray(node.metadata, astMetadata);
	}

	function astField(node:AstField):Void {
		string(node.name);
		visibility(node.visibility);
		array(node.metadata, astMetadata);
		optional(node.type, astType);
		if (!skips("initializer"))
			optional(node.initializer, astExpression);
		optional(node.readAccess, astFieldAccess);
		optional(node.writeAccess, astFieldAccess);
		bool(node.isStatic);
		bool(node.isInline);
		bool(node.isFinal);
		span(node.span);
		optional(node.declarationSpan, span);
	}

	function astClass(node:AstClass):Void {
		string(node.name);
		optionalBool(node.isStruct);
		optionalBool(node.isExtern);
		optionalBool(node.isAbstract);
		optionalBool(node.isFinal);
		strings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		visibility(node.visibility);
		array(node.metadata, astMetadata);
		optional(node.base, astType);
		array(node.interfaces, astType);
		if (!skips("fields"))
			array(node.fields, astField);
		if (!skips("methods"))
			array(node.methods, astFunction);
		span(node.span);
	}

	function astMetadata(node:AstMetadata):Void {
		string(node.name);
		array(node.arguments, astExpression);
		span(node.span);
	}

	function astInterface(node:AstInterface):Void {
		string(node.name);
		visibility(node.visibility);
		strings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		array(node.bases, astType);
		if (!skips("fields"))
			array(node.fields, astField);
		if (!skips("methods"))
			array(node.methods, astFunction);
		span(node.span);
	}

	function astTypeAlias(node:AstTypeAlias):Void {
		string(node.name);
		array(node.metadata, astMetadata);
		strings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		astType(node.type);
		visibility(node.visibility);
		span(node.span);
	}

	function astEnumParameter(node:AstEnumParameter):Void {
		optionalString(node.name);
		astType(node.type);
		bool(node.optional);
		span(node.span);
	}

	function astEnumCase(node:AstEnumCase):Void {
		string(node.name);
		array(node.metadata, astMetadata);
		array(node.params, astEnumParameter);
		span(node.span);
	}

	function astEnum(node:AstEnum):Void {
		string(node.name);
		visibility(node.visibility);
		strings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		optionalArray(node.conformances, astType);
		if (!skips("methods"))
			optionalArray(node.methods, astFunction);
		array(node.metadata, astMetadata);
		if (!skips("cases"))
			array(node.cases, astEnumCase);
		span(node.span);
	}

	function astEnumAbstractValue(node:AstEnumAbstractValue):Void {
		string(node.name);
		visibility(node.visibility);
		array(node.metadata, astMetadata);
		astExpression(node.value);
		span(node.span);
	}

	function astAbstract(node:AstAbstract):Void {
		string(node.name);
		visibility(node.visibility);
		optionalBool(node.isExtern);
		optionalArray(node.metadata, astMetadata);
		strings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		optionalArray(node.conformances, astType);
		astType(node.underlying);
		optionalBool(node.isRawEnum);
		array(node.fromTypes, astType);
		array(node.toTypes, astType);
		if (!skips("fields"))
			array(node.fields, astField);
		if (!skips("methods"))
			array(node.methods, astFunction);
		if (!skips("values"))
			optionalArray(node.values, astEnumAbstractValue);
		span(node.span);
	}

	function astCatch(node:AstCatch):Void {
		string(node.name);
		astType(node.type);
		if (!skips("statements"))
			array(node.statements, astStatement);
		span(node.span);
	}

	function astObjectField(node:AstObjectField):Void {
		string(node.name);
		astExpression(node.value);
		span(node.span);
	}

	function astMapEntry(node:AstMapEntry):Void {
		astExpression(node.key);
		astExpression(node.value);
		span(node.span);
	}

	function astSwitchExpressionCase(node:AstSwitchExpressionCase):Void {
		array(node.patterns, astExpression);
		optional(node.guard, astExpression);
		astExpression(node.result);
		span(node.span);
	}

	function astSwitchCase(node:AstSwitchCase):Void {
		array(node.patterns, astExpression);
		optional(node.guard, astExpression);
		if (!skips("statements"))
			array(node.statements, astStatement);
		span(node.span);
	}

	function astFunction(node:AstFunction):Void {
		optionalBool(node.isDynamic);
		optionalBool(node.isAbstract);
		optionalBool(node.isOverride);
		optionalBool(node.isDefault);
		interfaceDefault(node.interfaceDefault);
		string(node.name);
		bool(node.isStatic);
		visibility(node.visibility);
		optionalBool(node.isExtern);
		optionalBool(node.isInline);
		optionalArray(node.metadata, astMetadata);
		optionalStrings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		array(node.arguments, astArgument);
		astType(node.result);
		if (!skips("statements"))
			array(node.body.statements, astStatement);
		span(node.span);
	}

	function astTypeConstraint(node:AstTypeConstraint):Void {
		string(node.parameter);
		astType(node.type);
		span(node.span);
	}
}
