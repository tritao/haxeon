package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.core.WideDigest;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

/** How positions count in the digest of a canonical form (`CanonicalDigest`). */
enum abstract PositionsCount(Int) {
	/** Not at all: a reader sees the structure and the names, not where they are. */
	var Ignored = 0;

	/** By file and line: debug metadata names lines, so code copied or inlined into a reader carries them. */
	var Lines = 1;

	/** By offset: a generic function's specializations name their lambdas and debug mappings by offset. */
	var Offsets = 2;

	/** By file, line, and anchor-relative byte offsets: a generic owner method's IR positions count from its declaration anchor. */
	var RelativeOffsets = 3;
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
	/** What a `final` declaration writes for its kind, where a `var` one writes 3: a closure narrows only the first. */
	static inline final FINAL_DECLARATION = 25;

	/** What `target with { ... }` writes for its kind. */
	static inline final RECORD_UPDATE = 74;

	final digest:WideDigest;
	var filePathDigest:Null<WideDigest> = null;
	var lastPathFile:Null<compiler.core.Source.SourceFile> = null;
	var lastPath0 = 0;
	var lastPath1 = 0;
	var lastPath2 = 0;
	var lastPath3 = 0;
	var positions = PositionsCount.Ignored;
	var baseOffset = 0;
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

	public function representationType(type:AstType):Void
		with(PositionsCount.Ignored, null).astType(type);

	public function body(body:AstBody, positions:PositionsCount, baseOffset:Int = 0):Void {
		this.baseOffset = baseOffset;
		with(positions, null);
		columnarBlock(body, body.rootStart, body.rootCount);
	}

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

	public function dimensionDeclaration(decl:AstDimension, positions:PositionsCount):Void
		with(positions, null).astDimension(decl);

	public function abstractValues(values:Null<Array<AstEnumAbstractValue>>, positions:PositionsCount):Void
		with(positions, null).optionalArray(values, astEnumAbstractValue);

	public function interfaceDeclaration(decl:AstInterface, positions:PositionsCount, ?skipped:Array<String>):Void
		with(positions, skipped).astInterface(decl);

	public function alias(decl:AstTypeAlias, positions:PositionsCount):Void
		with(positions, null).astTypeAlias(decl);

	@:processWide("skipped fields for class header comparison, never mutated")
	static final CLASS_HEADER_SKIP = [
		"fields",
		"methods"
	];

	/** Whether two classes have the same header (name, modifiers, visibility, type parameters/constraints, metadata, base, interfaces). */
	public static function sameClassHeaders(left:AstClass, right:AstClass):Bool {
		var digest = new WideDigest(), canonical = new CanonicalDigest(digest);
		canonical.classDeclaration(left, PositionsCount.Ignored, CLASS_HEADER_SKIP);
		digest.finish();
		var first = digest.first, second = digest.second, third = digest.third, fourth = digest.fourth;
		canonical.classDeclaration(right, PositionsCount.Ignored, CLASS_HEADER_SKIP);
		digest.finish();
		return first == digest.first && second == digest.second && third == digest.third && fourth == digest.fourth;
	}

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

	inline function span(span:SourceSpan):Void {
		var reason = span.generatedReason;
		if (reason == null)
			digest.bool(false);
		else {
			digest.bool(true);
			digest.string(reason);
		}
		if (positions != Ignored)
			spanPositions(span);
	}

	function spanPath(file:compiler.core.Source.SourceFile):Void {
		if (file != lastPathFile) {
			var pathDigest = filePathDigest;
			if (pathDigest == null) {
				pathDigest = new WideDigest();
				filePathDigest = pathDigest;
			}
			pathDigest.string(file.path);
			pathDigest.finish();
			lastPathFile = file;
			lastPath0 = pathDigest.first;
			lastPath1 = pathDigest.second;
			lastPath2 = pathDigest.third;
			lastPath3 = pathDigest.fourth;
		}
		digest.int(lastPath0);
		digest.int(lastPath1);
		digest.int(lastPath2);
		digest.int(lastPath3);
	}

	function spanPositions(span:SourceSpan):Void {
		switch positions {
			case Ignored:
			case Lines:
				spanPath(span.file);
				int(span.file.text.isEmpty() ? 0 : span.file.lineAt(span.start));
			case Offsets:
				spanPath(span.file);
				int(span.start);
				int(span.end);
			case RelativeOffsets:
				spanPath(span.file);
				int(span.file.text.isEmpty() ? 0 : span.file.lineAt(span.start));
				int(span.start - baseOffset);
				int(span.end - baseOffset);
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

	function array<T>(values:Array<T>, each:(T) -> Void):Void {
		digest.int(values.length);
		for (value in values)
			each(value);
	}

	inline function optionalAstType(value:Null<AstType>):Void {
		digest.bool(value != null);
		if (value != null)
			astType(value);
	}

	function optional<T>(value:Null<T>, each:(T) -> Void):Void {
		digest.bool(value != null);
		if (value != null)
			each(value);
	}

	function optionalArray<T>(values:Null<Array<T>>, each:(T) -> Void):Void {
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
		var bits = runtime.FloatBits.toInt64(value);
		digest.int(bits.low);
		digest.int(bits.high);
	}

	function int64(value:Int64):Void {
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
			case QuantityLiteral(v0, v1, v2):
				digest.int(76);
				string(v0);
				string(v1);
				span(v2);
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
			case Await(v0, v1):
				digest.int(72);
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
			case SafeCast(v0, v1, v2):
				digest.int(73);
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
			case ObjectInitializer(v0, v1, v2, isUpdate):
				digest.int(isUpdate == true ? RECORD_UPDATE : 71);
				astExpression(v0);
				array(v1, astObjectField);
				span(v2);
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
			case Lambda(v0, v1, v2, v3, v4, v5, vg, v6):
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
				optionalBool(v6);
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
			case VarDeclaration(v0, v1, v2, v3, _, isFinal):
				digest.int(isFinal == true ? FINAL_DECLARATION : 3);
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
			case Assignment(v0, v1, v2, v3, v4):
				digest.int(5);
				string(v0);
				astExpression(v1);
				span(v2);
				optionalBool(v3);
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
			case Generated:
				digest.int(3);
			case Borrowed:
				digest.int(4);
			case Tested:
				digest.int(5);
			case Unsafe:
				digest.int(6);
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
		optionalBool(node.readOnly);
		optional(node.readAccess, astFieldAccess);
		optional(node.writeAccess, astFieldAccess);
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

	function astUnit(node:AstUnit):Void {
		string(node.name);
		array(node.metadata, astMetadata);
		astExpression(node.factor);
		span(node.span);
	}

	function astDimension(node:AstDimension):Void {
		string(node.name);
		visibility(node.visibility);
		array(node.metadata, astMetadata);
		span(node.span);
	}

	function astDimensionExpr(node:AstDimensionExpr):Void {
		switch node {
			case DimOne(s):
				digest.int(0);
				span(s);
			case DimRef(name, s):
				digest.int(1);
				string(name);
				span(s);
			case DimMul(left, right, s):
				digest.int(2);
				astDimensionExpr(left);
				astDimensionExpr(right);
				span(s);
			case DimDiv(left, right, s):
				digest.int(3);
				astDimensionExpr(left);
				astDimensionExpr(right);
				span(s);
			case DimPow(base, exp, s):
				digest.int(4);
				astDimensionExpr(base);
				int(exp);
				span(s);
		}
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
		if (!skips("units"))
			optionalArray(node.units, astUnit);
		optional(node.dimension, astDimensionExpr);
		span(node.span);
	}

	function astCatch(node:AstCatch):Void {
		string(node.name);
		astType(node.type);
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
		array(node.statements, astStatement);
		span(node.span);
	}

	function astFunction(node:AstFunction):Void {
		optionalBool(node.isDynamic);
		optionalBool(node.isAbstract);
		optionalBool(node.isOverride);
		optionalBool(node.isFinal);
		optionalBool(node.isDefault);
		interfaceDefault(node.interfaceDefault);
		string(node.name);
		bool(node.isStatic);
		visibility(node.visibility);
		optionalBool(node.isExtern);
		optionalBool(node.isInline);
		optionalBool(node.isAsync);
		optionalBool(node.isUnsafe);
		optionalArray(node.metadata, astMetadata);
		optionalStrings(node.typeParameters);
		optionalArray(node.typeConstraints, astTypeConstraint);
		array(node.arguments, astArgument);
		astType(node.result);
		if (!skips("statements")) {
			columnarBlock(node.body, node.body.rootStart, node.body.rootCount);
		}
		span(node.span);
	}

	function astTypeConstraint(node:AstTypeConstraint):Void {
		string(node.parameter);
		astType(node.type);
		span(node.span);
	}

	function columnarReference(body:AstBody, code:Int):Void {
		if (code == 0) {
			digest.int(0);
			return;
		}
		digest.int(1);
		if (code == 1) {
			bool(true);
			optionalString(null);
		} else if (code == 2) {
			bool(false);
			optionalString(null);
		} else {
			var v = code - 3;
			bool((v & 1) != 0);
			optionalString(body.strings[v >>> 1]);
		}
	}

	function columnarBlock(body:AstBody, start:Int, count:Int):Void {
		digest.int(count);
		for (i in 0...count)
			columnarStatement(body, body.poolAt(start + i));
	}

	function columnarExprList(body:AstBody, start:Int, count:Int):Void {
		digest.int(count);
		for (i in 0...count)
			columnarExpression(body, body.poolAt(start + i));
	}

	function columnarTypeList(body:AstBody, start:Int, count:Int):Void {
		digest.int(count);
		for (i in 0...count)
			astType(body.typeAt(body.poolAt(start + i)));
	}

	function columnarStatement(body:AstBody, id:AstStmtId):Void {
		var sp = body.stmtSpanAt(id);
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				digest.int(0);
				scopeMetadata(AstBody.decodeScopeMetadata(body.stmtArg0At(id)));
				columnarStatement(body, body.stmtArg1At(id));
				span(sp);
			case SErrorStatement:
				digest.int(1);
				span(sp);
			case SUninitializedDeclaration:
				digest.int(2);
				string(body.strings[body.stmtArg0At(id)]);
				astType(body.typeAt(body.stmtArg1At(id)));
				span(sp);
			case SVarDeclaration:
				digest.int(body.isFinalDeclaration(id) ? FINAL_DECLARATION : 3);
				string(body.strings[body.stmtArg0At(id)]);
				var arg2 = body.stmtArg2At(id);
				optionalAstType(arg2 >= 0 ? null : body.typeAt(body.poolAt(~arg2)));
				columnarExpression(body, body.stmtArg1At(id));
				span(sp);
			case SScopedDeclaration:
				digest.int(4);
				string(body.strings[body.stmtArg0At(id)]);
				var arg2 = body.stmtArg2At(id);
				optionalAstType(arg2 >= 0 ? null : body.typeAt(body.poolAt(~arg2)));
				columnarExpression(body, body.stmtArg1At(id));
				span(sp);
			case SAssignment:
				digest.int(5);
				var arg2 = body.stmtArg2At(id);
				string(body.strings[body.stmtArg0At(id)]);
				columnarExpression(body, body.stmtArg1At(id));
				span(sp);
				optionalBool(AstBody.decodeOptBool(arg2 & 3));
				columnarReference(body, arg2 >>> 2);
			case STemporaryDeclaration:
				digest.int(6);
				temporary(body.decodeTemporaryAt(body.stmtArg0At(id)));
				var typeId = body.stmtArg2At(id);
				optionalAstType(typeId < 0 ? null : body.typeAt(typeId));
				columnarExpression(body, body.stmtArg1At(id));
				span(sp);
			case STemporaryAssignment:
				digest.int(7);
				temporary(body.decodeTemporaryAt(body.stmtArg0At(id)));
				columnarExpression(body, body.stmtArg1At(id));
				span(sp);
			case SDeclaredAssignment:
				digest.int(8);
				string(body.strings[body.stmtArg0At(id)]);
				int(body.stmtArg1At(id));
				columnarExpression(body, body.stmtArg2At(id));
				span(sp);
			case SIndexAssignment:
				digest.int(9);
				columnarExpression(body, body.stmtArg0At(id));
				columnarExpression(body, body.stmtArg1At(id));
				columnarExpression(body, body.stmtArg2At(id));
				span(sp);
			case SFieldAssignment:
				digest.int(10);
				columnarExpression(body, body.stmtArg0At(id));
				string(body.strings[body.stmtArg1At(id)]);
				columnarExpression(body, body.stmtArg2At(id));
				span(sp);
			case SReturn:
				digest.int(11);
				columnarExpression(body, body.stmtArg0At(id));
				span(sp);
			case SReturnVoid:
				digest.int(12);
				span(sp);
			case SThrow:
				digest.int(13);
				columnarExpression(body, body.stmtArg0At(id));
				span(sp);
			case SDefer:
				digest.int(14);
				columnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id));
				span(sp);
			case STry:
				digest.int(15);
				columnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id));
				var meta = body.stmtArg2At(id);
				if (meta < 0) {
					digest.int(0);
				} else {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					digest.int(cCount);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							string(body.strings[c.name]);
							astType(body.typeAt(c.type));
							columnarBlock(body, c.stmtsStart, c.stmtsCount);
							span(body.extraSpanAt(c.span));
						}
				}
				span(sp);
			case SIf:
				digest.int(16);
				columnarExpression(body, body.stmtArg0At(id));
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					columnarBlock(body, body.stmtArg1At(id), arg2);
					digest.int(0);
				} else {
					var meta = body.stmtArg1At(id);
					columnarBlock(body, body.poolAt(meta), body.poolAt(meta + 1));
					columnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				}
				span(sp);
			case SWhile:
				digest.int(17);
				columnarExpression(body, body.stmtArg0At(id));
				columnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id));
				span(sp);
			case SDoWhile:
				digest.int(18);
				columnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id));
				columnarExpression(body, body.stmtArg0At(id));
				span(sp);
			case SForIn:
				digest.int(19);
				var meta = body.stmtArg1At(id);
				string(body.strings[body.poolAt(meta)]);
				var valNameId = body.poolAt(meta + 1);
				optionalString(valNameId < 0 ? null : body.strings[valNameId]);
				columnarExpression(body, body.stmtArg0At(id));
				columnarBlock(body, body.poolAt(meta + 4), body.poolAt(meta + 5));
				span(sp);
			case SBreak:
				digest.int(20);
				span(sp);
			case SContinue:
				digest.int(21);
				span(sp);
			case SSwitch:
				digest.int(22);
				columnarExpression(body, body.stmtArg0At(id));
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				digest.int(cCount);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						columnarExprList(body, sc.patternsStart, sc.patternsCount);
						digest.bool(sc.guardExpr != AstExprId.NONE);
						if (sc.guardExpr != AstExprId.NONE)
							columnarExpression(body, sc.guardExpr);
						columnarBlock(body, sc.stmtsStart, sc.stmtsCount);
						span(body.extraSpanAt(sc.span));
					}
				columnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				bool(body.stmtArg2At(id) != 0);
				span(sp);
			case SIncrement:
				digest.int(23);
				string(body.strings[body.stmtArg0At(id)]);
				int(body.stmtArg1At(id));
				span(sp);
				columnarReference(body, body.stmtArg2At(id));
			case SExpression:
				digest.int(24);
				columnarExpression(body, body.stmtArg0At(id));
				span(sp);
		}
	}

	function columnarExpression(body:AstBody, id:AstExprId):Void {
		var sp = body.exprSpanAt(id);
		switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				digest.int(0);
				scopeMetadata(AstBody.decodeScopeMetadata(body.exprArg0At(id)));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KIntegerLiteral:
				digest.int(1);
				int(body.exprArg0At(id));
				span(sp);
			case KHexBitsLiteral:
				digest.int(71);
				int(body.exprArg0At(id));
				span(sp);
			case KInt64Literal:
				digest.int(2);
				int64(std.Int64.make(body.exprArg0At(id), body.exprArg1At(id)));
				span(sp);
			case KFloatLiteral:
				digest.int(3);
				float(body.floats[body.exprArg0At(id)]);
				span(sp);
			case KQuantityLiteral:
				digest.int(76);
				string(body.strings[body.exprArg0At(id)]);
				string(body.strings[body.exprArg1At(id)]);
				span(sp);
			case KStringLiteral:
				digest.int(4);
				string(body.strings[body.exprArg0At(id)]);
				span(sp);
			case KBoolLiteral:
				digest.int(5);
				bool(body.exprArg0At(id) != 0);
				span(sp);
			case KNullLiteral:
				digest.int(6);
				span(sp);
			case KBreakExpression:
				digest.int(7);
				span(sp);
			case KContinueExpression:
				digest.int(8);
				span(sp);
			case KUnreachable:
				digest.int(9);
				span(sp);
			case KEmptyExpression:
				digest.int(10);
				span(sp);
			case KErrorExpression:
				digest.int(11);
				span(sp);
			case KVariable:
				digest.int(12);
				string(body.strings[body.exprArg0At(id)]);
				span(sp);
				columnarReference(body, body.exprArg1At(id));
			case KTemporaryVariable:
				digest.int(13);
				temporary(body.decodeTemporaryAt(body.exprArg0At(id)));
				span(sp);
			case KDeclaredVariable:
				digest.int(14);
				string(body.strings[body.exprArg0At(id)]);
				int(body.exprArg1At(id));
				span(sp);
			case KMember:
				digest.int(15);
				columnarExpression(body, body.exprArg0At(id));
				string(body.strings[body.exprArg1At(id)]);
				span(sp);
			case KAdd:
				digest.int(16);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KSub:
				digest.int(17);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KMul:
				digest.int(18);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KDiv:
				digest.int(19);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KMod:
				digest.int(20);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KBitAnd:
				digest.int(21);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KBitXor:
				digest.int(22);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KBitOr:
				digest.int(23);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KShiftLeft:
				digest.int(24);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KShiftRight:
				digest.int(25);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KUnsignedShiftRight:
				digest.int(26);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KNegate:
				digest.int(27);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KLess:
				digest.int(28);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KLessEqual:
				digest.int(29);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KGreater:
				digest.int(30);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KGreaterEqual:
				digest.int(31);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KEqual:
				digest.int(32);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KNotEqual:
				digest.int(33);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KNot:
				digest.int(34);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KPropagate:
				digest.int(35);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KAwait:
				digest.int(72);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KAnd:
				digest.int(36);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KOr:
				digest.int(37);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KConditional:
				digest.int(38);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				columnarExpression(body, body.exprAuxAt(id));
				span(sp);
			case KBlockExpression:
				digest.int(39);
				columnarBlock(body, body.exprArg0At(id), body.exprArg1At(id));
				columnarExpression(body, body.exprAuxAt(id));
				span(sp);
			case KCapture:
				digest.int(40);
				string(body.strings[body.exprArg0At(id)]);
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KExtractor:
				digest.int(41);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KSpread:
				digest.int(42);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KNamedArgument:
				digest.int(43);
				string(body.strings[body.exprArg0At(id)]);
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KDefaultArgument:
				digest.int(44);
				span(sp);
			case KThrowExpression:
				digest.int(45);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KCast:
				digest.int(46);
				columnarExpression(body, body.exprArg0At(id));
				var typeId = body.exprArg1At(id);
				optionalAstType(typeId < 0 ? null : body.typeAt(typeId));
				span(sp);
			case KCheckType:
				digest.int(47);
				columnarExpression(body, body.exprArg0At(id));
				astType(body.typeAt(body.exprArg1At(id)));
				span(sp);
			case KTextOf:
				digest.int(48);
				columnarExpression(body, body.exprArg0At(id));
				span(sp);
			case KIsType:
				digest.int(49);
				columnarExpression(body, body.exprArg0At(id));
				astType(body.typeAt(body.exprArg1At(id)));
				span(sp);
			case KSafeCast:
				digest.int(73);
				columnarExpression(body, body.exprArg0At(id));
				astType(body.typeAt(body.exprArg1At(id)));
				span(sp);
			case KGenericCall:
				digest.int(50);
				columnarExpression(body, body.exprArg0At(id));
				columnarTypeList(body, body.exprArg1At(id), body.exprAuxAt(id));
				span(sp);
			case KSwitchExpression:
				digest.int(51);
				columnarExpression(body, body.exprArg0At(id));
				var meta = body.exprAuxAt(id);
				if (meta < 0) {
					digest.int(0);
				} else {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					digest.int(cCount);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							columnarExprList(body, sc.patternsStart, sc.patternsCount);
							digest.bool(sc.guardExpr != AstExprId.NONE);
							if (sc.guardExpr != AstExprId.NONE)
								columnarExpression(body, sc.guardExpr);
							columnarExpression(body, sc.resultExpr);
							span(body.extraSpanAt(sc.span));
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				digest.bool(def != AstExprId.NONE);
				if (def != AstExprId.NONE)
					columnarExpression(body, def);
				span(sp);
			case KObjectLiteral:
				digest.int(52);
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				digest.int(count);
				for (i in 0...count) {
					var base = start + i * 3;
					string(body.strings[body.poolAt(base)]);
					columnarExpression(body, body.poolAt(base + 1));
					span(body.extraSpanAt(body.poolAt(base + 2)));
				}
				span(sp);
			case KObjectInitializer | KRecordUpdate:
				digest.int(body.exprKindAt(id) == KRecordUpdate ? RECORD_UPDATE : 71);
				columnarExpression(body, body.exprArg0At(id));
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				digest.int(count);
				for (i in 0...count) {
					var base = start + i * 3;
					string(body.strings[body.poolAt(base)]);
					columnarExpression(body, body.poolAt(base + 1));
					span(body.extraSpanAt(body.poolAt(base + 2)));
				}
				span(sp);
			case KArrayLiteral:
				digest.int(53);
				columnarExprList(body, body.exprArg0At(id), body.exprArg1At(id));
				span(sp);
			case KMapLiteral:
				digest.int(54);
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				digest.int(count);
				for (i in 0...count) {
					var base = start + i * 3;
					columnarExpression(body, body.poolAt(base));
					columnarExpression(body, body.poolAt(base + 1));
					span(body.extraSpanAt(body.poolAt(base + 2)));
				}
				span(sp);
			case KArrayComprehension:
				digest.int(55);
				var meta = body.exprAuxAt(id);
				string(body.strings[body.poolAt(meta)]);
				var valNameId = body.poolAt(meta + 1);
				optionalString(valNameId < 0 ? null : body.strings[valNameId]);
				columnarExpression(body, body.exprArg0At(id));
				var cond:AstExprId = body.poolAt(meta + 2);
				digest.bool(cond != AstExprId.NONE);
				if (cond != AstExprId.NONE)
					columnarExpression(body, cond);
				columnarExpression(body, body.exprArg1At(id));
				bool(body.poolAt(meta + 3) != 0);
				span(sp);
			case KMapComprehension:
				digest.int(56);
				var meta = body.exprAuxAt(id);
				string(body.strings[body.poolAt(meta)]);
				var valNameId = body.poolAt(meta + 1);
				optionalString(valNameId < 0 ? null : body.strings[valNameId]);
				columnarExpression(body, body.exprArg0At(id));
				var cond:AstExprId = body.poolAt(meta + 2);
				digest.bool(cond != AstExprId.NONE);
				if (cond != AstExprId.NONE)
					columnarExpression(body, cond);
				columnarExpression(body, body.exprArg1At(id));
				columnarExpression(body, body.poolAt(meta + 3));
				span(sp);
			case KRange:
				digest.int(57);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KCall:
				digest.int(58);
				string(body.strings[body.exprArg0At(id)]);
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count:Int, refCode:Int;
				if (aux >= 0) {
					count = aux >>> 1;
					refCode = aux & 1;
				} else {
					var meta = ~aux;
					count = body.poolAt(meta);
					refCode = body.poolAt(meta + 1);
				}
				columnarExprList(body, start, count);
				span(sp);
				columnarReference(body, refCode);
			case KNativeLayoutQuery:
				digest.int(59);
				nativeLayoutQueryKind(AstBody.decodeNativeLayoutQueryKind(body.exprArg0At(id)));
				astType(body.typeAt(body.exprArg1At(id)));
				var fieldId = body.exprAuxAt(id);
				optionalString(fieldId < 0 ? null : body.strings[fieldId]);
				span(sp);
			case KKeyPathLiteral:
				digest.int(60);
				astType(body.typeAt(body.exprArg0At(id)));
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				digest.int(count);
				for (i in 0...count)
					string(body.strings[body.poolAt(start + i)]);
				span(sp);
			case KClosureCall:
				digest.int(61);
				columnarExpression(body, body.exprArg0At(id));
				columnarExprList(body, body.exprArg1At(id), body.exprAuxAt(id));
				span(sp);
			case KMethodCall:
				digest.int(62);
				columnarExpression(body, body.exprArg0At(id));
				string(body.strings[body.exprArg1At(id)]);
				var meta = body.exprAuxAt(id);
				if (meta < 0)
					digest.int(0);
				else
					columnarExprList(body, body.poolAt(meta), body.poolAt(meta + 1));
				span(sp);
			case KNew:
				digest.int(63);
				string(body.strings[body.exprArg0At(id)]);
				columnarExprList(body, body.exprArg1At(id), body.exprAuxAt(id));
				span(sp);
			case KNewGeneric:
				digest.int(64);
				string(body.strings[body.exprArg0At(id)]);
				var meta = body.exprArg1At(id);
				columnarTypeList(body, body.poolAt(meta), body.poolAt(meta + 1));
				columnarExprList(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				span(sp);
			case KNewArray:
				digest.int(65);
				astType(body.typeAt(body.exprArg0At(id)));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KNewMap:
				digest.int(66);
				astType(body.typeAt(body.exprArg0At(id)));
				astType(body.typeAt(body.exprArg1At(id)));
				span(sp);
			case KIndex:
				digest.int(67);
				columnarExpression(body, body.exprArg0At(id));
				columnarExpression(body, body.exprArg1At(id));
				span(sp);
			case KPostfixIncrement:
				digest.int(68);
				columnarExpression(body, body.exprArg0At(id));
				int(body.exprArg1At(id));
				span(sp);
			case KAssignmentValue:
				digest.int(69);
				columnarStatement(body, body.exprArg0At(id));
				span(sp);
			case KLambda:
				digest.int(70);
				var coldData = body.cold;
				var lam = coldData != null && coldData.lambdas != null ? coldData.lambdas[body.exprArg0At(id)] : null;
				if (lam != null) {
					digest.int(lam.arguments.length);
					for (a in lam.arguments) {
						string(body.strings[a.name]);
						astType(body.typeAt(a.type));
						span(body.extraSpanAt(a.span));
						bool(a.optional);
						if (!skips("defaultValue")) {
							digest.bool(a.defaultValue != AstExprId.NONE);
							if (a.defaultValue != AstExprId.NONE)
								columnarExpression(body, a.defaultValue);
						}
						optional(a.local, temporary);
						optionalArray(a.metadata, astMetadata);
					}
					columnarBlock(body, body.exprArg1At(id), body.exprAuxAt(id));
					digest.string(body.strings[lam.identity]);
					span(sp);
					optionalBool(AstBody.decodeOptBool(lam.isInline));
					optionalBool(AstBody.decodeOptBool(lam.isNamed));
					var vg = lam.generic;
					digest.bool(vg != null);
					if (vg != null) {
						strings(vg.parameters);
						array(vg.constraints, astTypeConstraint);
					}
					optionalBool(AstBody.decodeOptBool(lam.isAsync));
				}
		}
	}
}
