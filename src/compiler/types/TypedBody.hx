package compiler.types;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.ir.IrByteColumn;
import compiler.ir.IrColumn;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst;
import haxe.ds.ReadOnlyArray;

/** Index into a `TypedBody`'s expression rows, or `NONE` (-1). */
enum abstract TypedExprId(Int) from Int to Int {
	public static inline final NONE:TypedExprId = -1;
}

/** Index into a `TypedBody`'s statement rows, or `NONE` (-1). */
enum abstract TypedStmtId(Int) from Int to Int {
	public static inline final NONE:TypedStmtId = -1;
}

/** Compact 7-bit discriminant for `TypedExpressionKind` (bit 7 of `bytes[id]` holds `stableFlowValue`). */
enum abstract TypedExprKind(Int) from Int to Int {
	var KIntLiteral = 0;
	var KInt64Literal = 1;
	var KFloatLiteral = 2;
	var KStringLiteral = 3;
	var KRuntimeDataAddress = 4;
	var KBoolLiteral = 5;
	var KEnumLiteral = 6;
	var KEnumConstruct = 7;
	var KEnumIndex = 8;
	var KEnumField = 9;
	var KNullLiteral = 10;
	var KUnreachable = 11;
	var KVoidLiteral = 12;
	var KNullableWrap = 13;
	var KCopy = 14;
	var KIntToFloat = 15;
	var KIntToInt64 = 16;
	var KFloatToInt = 17;
	var KToDynamic = 18;
	var KTypeTest = 19;
	var KLocal = 20;
	var KCaptured = 21;
	var KClassRef = 22;
	var KStaticField = 23;
	var KFunctionRef = 24;
	var KMethodRef = 25;
	var KLambda = 26;
	var KAdd = 27;
	var KSub = 28;
	var KMul = 29;
	var KDiv = 30;
	var KMod = 31;
	var KBitAnd = 32;
	var KBitXor = 33;
	var KBitOr = 34;
	var KShiftLeft = 35;
	var KShiftRight = 36;
	var KUnsignedShiftRight = 37;
	var KNegate = 38;
	var KLess = 39;
	var KLessEqual = 40;
	var KEqual = 41;
	var KNot = 42;
	var KAnd = 43;
	var KOr = 44;
	var KConditional = 45;
	var KBlockExpression = 46;
	var KThrowExpression = 47;
	var KBreakExpression = 48;
	var KContinueExpression = 49;
	var KNoReturn = 50;
	var KCast = 51;
	var KAbiCast = 52;
	var KParameterConversion = 53;
	var KParameterOperation = 54;
	var KSwitchExpression = 55;
	var KObjectLiteral = 56;
	var KArrayLiteral = 57;
	var KTuple = 58;
	var KMapLiteral = 59;
	var KArrayComprehension = 60;
	var KMapComprehension = 61;
	var KRange = 62;
	var KCall = 63;
	var KCNativeCall = 64;
	var KCollectionCall = 65;
	var KClosureCall = 66;
	var KToInterface = 67;
	var KNew = 68;
	var KNewArray = 69;
	var KNewMap = 70;
	var KField = 71;
	var KMethodCall = 72;
	var KSuperCall = 73;
	var KIndex = 74;
	var KPostfixLocal = 75;
	var KPostfixCaptured = 76;
	var KPostfixStaticField = 77;
	var KPostfixField = 78;
	var KPostfixIndex = 79;
	var KMapGet = 80;
	var KArrayLength = 81;
	var KStringLength = 82;
	var KStringIndexOf = 83;
	var KStringCharAt = 84;
	var KStringCharCodeAt = 85;
	var KStringFromCharCode = 86;
	var KStringSubstring = 87;
	var KArrayPush = 88;
	var KArrayUnshift = 89;
	var KArrayPop = 90;
	var KArraySort = 91;
	var KEnumDynamicBox = 92;
	var KEnumDynamicView = 93;
}

/** Compact 1-byte discriminant for `TypedStatement`. */
enum abstract TypedStmtKind(Int) from Int to Int {
	var SDeclare = 0;
	var SVar = 1;
	var SAssign = 2;
	var SCapturedAssign = 3;
	var SFieldAssign = 4;
	var SStaticFieldAssign = 5;
	var SIndexAssign = 6;
	var SMapAssign = 7;
	var SReturn = 8;
	var SReturnVoid = 9;
	var SThrow = 10;
	var SDefer = 11;
	var STry = 12;
	var SIf = 13;
	var SWhile = 14;
	var SDoWhile = 15;
	var SForIn = 16;
	var SBreak = 17;
	var SContinue = 18;
	var SSwitch = 19;
	var SIncrement = 20;
	var SCapturedIncrement = 21;
	var SExpression = 22;
}

/** Sparse extra metadata for the rare `TypedExpression` nodes that set non-boolean `TypedExpressionExtra` fields. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodyExtra {
	public final stableFlowValue:Bool;
	public final mapKeySource:TypedExprId;
	public final storageType:Int;
	public final semanticReference:Int;
	public final parameterSource:Null<TypedParameterSource>;

	public function new(stableFlowValue:Bool, mapKeySource:TypedExprId, storageType:Int, semanticReference:Int,
			parameterSource:Null<TypedParameterSource>) {
		this.stableFlowValue = stableFlowValue;
		this.mapKeySource = mapKeySource;
		this.storageType = storageType;
		this.semanticReference = semanticReference;
		this.parameterSource = parameterSource;
	}
}

/** Columnar catch arm belonging to a `STry` statement. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodyCatch {
	public final local:Int;
	public final type:Int;
	public final subject:TypedCatchSubject;
	public final stmtsStart:Int;
	public final stmtsCount:Int;
	public final spanFile:Int;
	public final spanStart:Int;
	public final spanEnd:Int;

	public function new(local:Int, type:Int, subject:TypedCatchSubject, stmtsStart:Int, stmtsCount:Int,
			spanFile:Int, spanStart:Int, spanEnd:Int) {
		this.local = local;
		this.type = type;
		this.subject = subject;
		this.stmtsStart = stmtsStart;
		this.stmtsCount = stmtsCount;
		this.spanFile = spanFile;
		this.spanStart = spanStart;
		this.spanEnd = spanEnd;
	}
}

/** Columnar closure capture belonging to a `KLambda` expression. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodyCapture {
	public static inline final SRC_LOCAL = 0;
	public static inline final SRC_RECEIVER = 1;
	public static inline final SRC_CELL_LOCAL = 2;
	public static inline final SRC_ENV_FIELD = 3;
	public static inline final SRC_CELL_ENV_FIELD = 4;
	public static inline final SRC_EXPRESSION = 5;

	public final field:Int;
	public final local:Int;
	public final type:Int;
	public final storageType:Int;
	public final sourceKind:Int;
	public final sourceArg0:Int;
	public final sourceArg1:Int;

	public function new(field:Int, local:Int, type:Int, storageType:Int, sourceKind:Int, sourceArg0:Int,
			sourceArg1:Int) {
		this.field = field;
		this.local = local;
		this.type = type;
		this.storageType = storageType;
		this.sourceKind = sourceKind;
		this.sourceArg0 = sourceArg0;
		this.sourceArg1 = sourceArg1;
	}
}

/** Columnar switch statement case. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodySwitchCase {
	public final armsStart:Int;
	public final armsCount:Int;
	public final stmtsStart:Int;
	public final stmtsCount:Int;

	public function new(armsStart:Int, armsCount:Int, stmtsStart:Int, stmtsCount:Int) {
		this.armsStart = armsStart;
		this.armsCount = armsCount;
		this.stmtsStart = stmtsStart;
		this.stmtsCount = stmtsCount;
	}
}

/** Columnar switch expression case. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodySwitchExprCase {
	public final armsStart:Int;
	public final armsCount:Int;
	public final resultExpr:TypedExprId;

	public function new(armsStart:Int, armsCount:Int, resultExpr:TypedExprId) {
		this.armsStart = armsStart;
		this.armsCount = armsCount;
		this.resultExpr = resultExpr;
	}
}

/** Columnar predicate inside a switch arm or array pattern element. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodySwitchPredicate {
	public final valueExpr:TypedExprId;
	public final arrayLength:Int;
	public final type:Int;
	public final fieldStorageType:Int;
	public final index:Int;
	public final path:Array<TypedSwitchStep>;
	public final nestedConstructorIndex:Null<Int>;

	public function new(valueExpr:TypedExprId, arrayLength:Int, type:Int, fieldStorageType:Int, index:Int,
			path:Array<TypedSwitchStep>, nestedConstructorIndex:Null<Int>) {
		this.valueExpr = valueExpr;
		this.arrayLength = arrayLength;
		this.type = type;
		this.fieldStorageType = fieldStorageType;
		this.index = index;
		this.path = path;
		this.nestedConstructorIndex = nestedConstructorIndex;
	}
}

/** Columnar element of a fixed-length switch array pattern. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodySwitchArrayElement {
	public final type:Int;
	public final valueExpr:TypedExprId;
	public final subjectBinding:Int;
	public final isCatchAll:Bool;
	public final constructorIndex:Int;
	public final bindings:Array<TypedSwitchBinding>;
	public final predicates:ReadOnlyArray<TypedBodySwitchPredicate>;

	public function new(type:Int, valueExpr:TypedExprId, subjectBinding:Int, isCatchAll:Bool, constructorIndex:Int,
			bindings:Array<TypedSwitchBinding>, predicates:ReadOnlyArray<TypedBodySwitchPredicate>) {
		this.type = type;
		this.valueExpr = valueExpr;
		this.subjectBinding = subjectBinding;
		this.isCatchAll = isCatchAll;
		this.constructorIndex = constructorIndex;
		this.bindings = bindings;
		this.predicates = predicates;
	}
}

/** Columnar switch arm shared by `SSwitch` and `KSwitchExpression`. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodySwitchArm {
	public final valueExpr:TypedExprId;
	public final subjectBinding:Int;
	public final arrayPattern:Null<Array<TypedBodySwitchArrayElement>>;
	public final isCatchAll:Bool;
	public final guardExpr:TypedExprId;
	public final enumName:Int;
	public final constructorIndex:Int;
	public final bindings:Array<TypedSwitchBinding>;
	public final predicates:ReadOnlyArray<TypedBodySwitchPredicate>;
	public final spanFile:Int;
	public final spanStart:Int;
	public final spanEnd:Int;

	public function new(valueExpr:TypedExprId, subjectBinding:Int,
			arrayPattern:Null<Array<TypedBodySwitchArrayElement>>, isCatchAll:Bool, guardExpr:TypedExprId,
			enumName:Int, constructorIndex:Int, bindings:Array<TypedSwitchBinding>,
			predicates:ReadOnlyArray<TypedBodySwitchPredicate>, spanFile:Int, spanStart:Int, spanEnd:Int) {
		this.valueExpr = valueExpr;
		this.subjectBinding = subjectBinding;
		this.arrayPattern = arrayPattern;
		this.isCatchAll = isCatchAll;
		this.guardExpr = guardExpr;
		this.enumName = enumName;
		this.constructorIndex = constructorIndex;
		this.bindings = bindings;
		this.predicates = predicates;
		this.spanFile = spanFile;
		this.spanStart = spanStart;
		this.spanEnd = spanEnd;
	}
}

/** Cold side-tables allocated only for bodies that contain switches, catches, lambdas, extras, multi-file spans, copies, or paramOps. */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBodyCold {
	public final extraExprIds:Null<Array<Int>>;
	public final extras:Null<Array<TypedBodyExtra>>;
	public final spanFiles:Null<IrColumn>;
	public final longSpans:Null<IrColumn>;
	public final catches:Null<Array<TypedBodyCatch>>;
	public final captures:Null<Array<TypedBodyCapture>>;
	public final switchCases:Null<Array<TypedBodySwitchCase>>;
	public final switchExprCases:Null<Array<TypedBodySwitchExprCase>>;
	public final switchArms:Null<Array<TypedBodySwitchArm>>;
	public final copyLayouts:Null<Array<ValueCopyLayout>>;
	public final paramOps:Null<Array<ParameterOperation>>;

	public function new(extraExprIds:Null<Array<Int>>, extras:Null<Array<TypedBodyExtra>>, spanFiles:Null<IrColumn>,
			longSpans:Null<IrColumn>, catches:Null<Array<TypedBodyCatch>>, captures:Null<Array<TypedBodyCapture>>,
			switchCases:Null<Array<TypedBodySwitchCase>>, switchExprCases:Null<Array<TypedBodySwitchExprCase>>,
			switchArms:Null<Array<TypedBodySwitchArm>>, copyLayouts:Null<Array<ValueCopyLayout>>,
			paramOps:Null<Array<ParameterOperation>>) {
		this.extraExprIds = extraExprIds;
		this.extras = extras;
		this.spanFiles = spanFiles;
		this.longSpans = longSpans;
		this.catches = catches;
		this.captures = captures;
		this.switchCases = switchCases;
		this.switchExprCases = switchExprCases;
		this.switchArms = switchArms;
		this.copyLayouts = copyLayouts;
		this.paramOps = paramOps;
	}
}

/**
 * Flat, pointer-free columnar representation of a `TypedFunction`'s statement and expression tree,
 * packed into TWO pointer-free collector buffers (`bytes:IrByteColumn` + `ints:IrColumn`):
 *
 * - `bytes`: `[exprKind | (stableFlowValue << 7) [0..exprCount), stmtKind[0..stmtCount)]`
 * - `ints`:
 *   - `[0 .. exprCount * 6)`: 6 ints per expr `(type, spanStart, spanEnd, arg0, arg1, aux)`
 *   - `[stmtBase .. poolBase)`: 5 ints per stmt `(spanStart, spanEnd, arg0, arg1, arg2)`
 *   - `[poolBase .. ints.length)`: flat `intPool` (child ID runs, object field / map entry pairs, aux tuples)
 *
 * `spanFile` is omitted from the hot columns when `files.length <= 1` (~99.9% of functions) and stored in
 * `cold.spanFiles` only when a body spans multiple `SourceFile`s (e.g. `generatedView` or inlined initializers).
 * Rare non-boolean `TypedExpressionExtra` records are stored sparsely in `cold.extraExprIds` / `cold.extras`.
 */
@:lifetime(typed)
@:nullSafety(Strict)
final class TypedBody {
	public static inline final EXPR_STRIDE = 5;
	public static inline final STMT_STRIDE = 4;
	public static inline final STABLE_FLOW_BIT = 0x80;

	public var bytes:IrByteColumn;
	public var ints:IrColumn;
	public var exprCount:Int;
	public var stmtBase:Int;
	public var poolBase:Int;
	public var rootStart:Int;
	public var rootCount:Int;

	public var floats:Array<Float>;
	public var strings:Array<String>;
	public var locals:Array<TypedLocal>;
	public var types:Array<CompilerType>;
	public var files:Array<SourceFile>;
	public var cold:Null<TypedBodyCold>;

	public function new(bytes:IrByteColumn, ints:IrColumn, exprCount:Int, stmtBase:Int, poolBase:Int, rootStart:Int,
			rootCount:Int, floats:Array<Float>, strings:Array<String>, locals:Array<TypedLocal>,
			types:Array<CompilerType>, files:Array<SourceFile>, cold:Null<TypedBodyCold>) {
		this.bytes = bytes;
		this.ints = ints;
		this.exprCount = exprCount;
		this.stmtBase = stmtBase;
		this.poolBase = poolBase;
		this.rootStart = rootStart;
		this.rootCount = rootCount;
		this.floats = floats;
		this.strings = strings;
		this.locals = locals;
		this.types = types;
		this.files = files;
		this.cold = cold;
	}

	/** Encodes `statements` into a compact `TypedBody`, optionally reusing `builder`'s scratch columns. */
	public static function encode(statements:Array<TypedStatement>, ?builder:TypedBodyBuilder):TypedBody {
		var active = builder != null ? builder : new TypedBodyBuilder();
		return active.encode(statements);
	}

	// Inline column accessors.
	public inline function exprKindAt(id:TypedExprId):TypedExprKind
		return bytes[id] & 0x7F;

	public inline function exprStableFlowAt(id:TypedExprId):Bool
		return (bytes[id] & STABLE_FLOW_BIT) != 0;

	public inline function exprTypeAt(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE];

	public inline function exprSpanFileAt(id:TypedExprId):Int {
		var c = cold;
		return c == null || c.spanFiles == null ? 0 : c.spanFiles[id];
	}

	public function longSpanAt(index:Int):Int {
		var c = cold;
		if (c == null || c.longSpans == null)
			return 0;
		return c.longSpans[index];
	}

	public inline function exprSpanStartAt(id:TypedExprId):Int {
		var packed = ints[id * EXPR_STRIDE + 1];
		return packed >= 0 ? (packed >>> 12) : longSpanAt((~packed) * 2);
	}

	public inline function exprSpanEndAt(id:TypedExprId):Int {
		var packed = ints[id * EXPR_STRIDE + 1];
		return packed >= 0 ? ((packed >>> 12) + (packed & 0xFFF)) : longSpanAt((~packed) * 2 + 1);
	}

	public inline function exprArg0At(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 2];

	public inline function setExprArg0At(id:TypedExprId, value:Int):Void
		ints[id * EXPR_STRIDE + 2] = value;

	public inline function exprArg1At(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 3];

	public inline function exprAuxAt(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 4];

	public function exprExtraAt(id:TypedExprId):Int {
		var c = cold;
		if (c == null)
			return -1;
		var ids = c.extraExprIds;
		if (ids == null)
			return -1;
		var low = 0, high = ids.length - 1, target:Int = id;
		while (low <= high) {
			var mid = (low + high) >> 1;
			var v = ids[mid];
			if (v == target)
				return mid;
			if (v < target)
				low = mid + 1;
			else
				high = mid - 1;
		}
		return -1;
	}

	public inline function stmtCount():Int
		return bytes.length - exprCount;

	public inline function stmtKindAt(id:TypedStmtId):TypedStmtKind
		return bytes[exprCount + id];

	public inline function stmtSpanFileAt(id:TypedStmtId):Int {
		var c = cold;
		return c == null || c.spanFiles == null ? 0 : c.spanFiles[exprCount + id];
	}

	public inline function stmtSpanStartAt(id:TypedStmtId):Int {
		var packed = ints[stmtBase + id * STMT_STRIDE];
		return packed >= 0 ? (packed >>> 12) : longSpanAt((~packed) * 2);
	}

	public inline function stmtSpanEndAt(id:TypedStmtId):Int {
		var packed = ints[stmtBase + id * STMT_STRIDE];
		return packed >= 0 ? ((packed >>> 12) + (packed & 0xFFF)) : longSpanAt((~packed) * 2 + 1);
	}

	public inline function stmtArg0At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 1];

	public inline function stmtArg1At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 2];

	public inline function stmtArg2At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 3];

	public inline function poolAt(offset:Int):Int
		return ints[poolBase + offset];

	/** Releases both pointer-free column buffers and clears pools so GC can reclaim them immediately. */
	public function release():Void {
		bytes.release();
		ints.release();
		var c = cold;
		if (c != null) {
			if (c.spanFiles != null)
				c.spanFiles.release();
			if (c.longSpans != null)
				c.longSpans.release();
		}
		exprCount = 0;
		stmtBase = 0;
		poolBase = 0;
		rootStart = 0;
		rootCount = 0;
		floats = [];
		strings = [];
		locals = [];
		types = [];
		files = [];
		cold = null;
	}

	/**
	 * Direct zero-allocation walk of this body's columns for `ReachedBodies.reachesOf`, matching
	 * `TypedChildren.ofStatement` and `TypedChildren.ofExpression` child-for-child.
	 */
	public function reaches(note:String->Void, create:String->Void):Void {
		reachesStmts(rootStart, rootCount, note, create);
	}

	function reachesStmts(start:Int, count:Int, note:String->Void, create:String->Void):Void {
		for (i in 0...count)
			reachesStmt(poolAt(start + i), note, create);
	}

	function reachesStmt(id:TypedStmtId, note:String->Void, create:String->Void):Void {
		switch stmtKindAt(id) {
			case SDeclare | SReturnVoid | SBreak | SContinue | SIncrement | SCapturedIncrement:
			case SVar | SAssign | SCapturedAssign:
				reachesExpr(stmtArg1At(id), note, create);
			case SStaticFieldAssign:
				reachesExpr(stmtArg2At(id), note, create);
			case SReturn | SThrow | SExpression:
				reachesExpr(stmtArg0At(id), note, create);
			case SFieldAssign:
				reachesExpr(stmtArg0At(id), note, create);
				reachesExpr(stmtArg2At(id), note, create);
			case SIndexAssign | SMapAssign:
				reachesExpr(stmtArg0At(id), note, create);
				reachesExpr(stmtArg1At(id), note, create);
				reachesExpr(stmtArg2At(id), note, create);
			case SDefer:
				reachesStmts(stmtArg0At(id), stmtArg1At(id), note, create);
			case STry:
				reachesStmts(stmtArg0At(id), stmtArg1At(id), note, create);
				var meta = stmtArg2At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var coldData = cold;
				var catchTable = coldData == null ? null : coldData.catches;
				if (catchTable != null)
					for (i in 0...cCount) {
						var c = catchTable[cStart + i];
						reachesStmts(c.stmtsStart, c.stmtsCount, note, create);
					}
			case SIf:
				reachesExpr(stmtArg0At(id), note, create);
				var meta = stmtArg1At(id);
				reachesStmts(poolAt(meta), poolAt(meta + 1), note, create);
				reachesStmts(poolAt(meta + 2), poolAt(meta + 3), note, create);
			case SWhile:
				reachesExpr(stmtArg0At(id), note, create);
				reachesStmts(stmtArg1At(id), stmtArg2At(id), note, create);
			case SDoWhile:
				reachesStmts(stmtArg1At(id), stmtArg2At(id), note, create);
				reachesExpr(stmtArg0At(id), note, create);
			case SForIn:
				reachesExpr(stmtArg0At(id), note, create);
				var meta = stmtArg1At(id);
				reachesStmts(poolAt(meta + 2), poolAt(meta + 3), note, create);
			case SSwitch:
				reachesExpr(stmtArg0At(id), note, create);
				var meta = stmtArg1At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount) {
								var guard = armTable[sc.armsStart + j].guardExpr;
								if (guard != TypedExprId.NONE)
									reachesExpr(guard, note, create);
							}
						reachesStmts(sc.stmtsStart, sc.stmtsCount, note, create);
					}
				reachesStmts(poolAt(meta + 2), poolAt(meta + 3), note, create);
			default:
		}
	}

	function reachesExpr(id:TypedExprId, note:String->Void, create:String->Void):Void {
		var kind = exprKindAt(id);
		switch kind {
			case KCall:
				var name = strings[exprArg0At(id)];
				note(name);
				if (compiler.types.typing.SpecializationMembers.readsByNameCall(name)) {
					var fieldName:Null<String> = null;
					if (exprAuxAt(id) >= 2) {
						var argument:TypedExprId = poolAt(exprArg1At(id) + 1);
						if (exprKindAt(argument) == KStringLiteral)
							fieldName = strings[exprArg0At(argument)];
					}
					var demand = compiler.types.typing.SpecializationMembers.callNote(name, fieldName);
					if (demand != null)
						note(demand);
				}
			case KFunctionRef:
				var name = strings[exprArg0At(id)];
				note(name);
				// A reference to a read by name is called with any name.
				if (compiler.types.typing.SpecializationMembers.readsByNameCall(name))
					note(compiler.types.typing.SpecializationMembers.REFLECTION);
			case KCollectionCall:
				var demand =
					compiler.types.typing.SpecializationMembers.mapOperationNote(types[exprTypeAt(exprArg0At(id))],
					strings[exprArg1At(id)]);
				if (demand != null)
					note(demand);
			case KField | KPostfixField:
				var demand = compiler.types.typing.SpecializationMembers.fieldNote(types[exprTypeAt(exprArg0At(id))],
					strings[exprArg1At(id)]);
				if (demand != null)
					note(demand);
			case KCast | KAbiCast:
				compiler.types.typing.SpecializationMembers.castNotes(types[exprTypeAt(exprArg0At(id))],
					types[exprTypeAt(id)], note);
			case KToInterface:
				if (compiler.types.typing.SpecializationMembers.readsByName(types[exprTypeAt(exprArg0At(id))]))
					note(compiler.types.typing.SpecializationMembers.REFLECTION);
			// A method taken as a value names its declaration, as a call does.
			case KMethodCall | KMethodRef:
				note(strings[exprArg1At(id)]);
			case KSuperCall:
				note(strings[exprArg0At(id)] + ".new");
			case KNew:
				create(strings[exprArg0At(id)]);
			case KStaticField:
				var owner = strings[exprArg0At(id)], field = strings[exprArg1At(id)];
				note(owner + ".get_" + field);
				note(owner + ".set_" + field);
			default:
		}
		switch kind {
			case KIntLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KRuntimeDataAddress | KBoolLiteral
				| KEnumLiteral | KNullLiteral | KUnreachable | KBreakExpression | KContinueExpression | KVoidLiteral
				| KLocal | KCaptured | KClassRef | KStaticField | KFunctionRef | KPostfixLocal | KPostfixCaptured
				| KPostfixStaticField | KNewMap:
			case KLambda:
				var meta = exprAuxAt(id);
				var coldData = cold;
				var capTable = coldData == null ? null : coldData.captures;
				if (meta >= 0 && capTable != null) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					for (i in 0...cCount) {
						var cap = capTable[cStart + i];
						if (cap.sourceKind == TypedBodyCapture.SRC_EXPRESSION)
							reachesExpr(cap.sourceArg0, note, create);
					}
				}
			case KEnumIndex | KEnumField | KNullableWrap | KCopy | KIntToFloat | KIntToInt64 | KFloatToInt | KToDynamic
				| KTypeTest | KMethodRef | KNegate | KNot | KThrowExpression | KNoReturn | KCast | KParameterConversion
				| KAbiCast | KToInterface | KField | KPostfixField | KArrayLength | KStringLength | KStringFromCharCode
				| KArrayPop | KEnumDynamicBox | KEnumDynamicView:
				reachesExpr(exprArg0At(id), note, create);
			case KNewArray:
				reachesExpr(exprArg1At(id), note, create);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KRange | KIndex | KPostfixIndex
				| KMapGet | KStringIndexOf | KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift
				| KArraySort:
				reachesExpr(exprArg0At(id), note, create);
				reachesExpr(exprArg1At(id), note, create);
			case KConditional:
				reachesExpr(exprArg0At(id), note, create);
				reachesExpr(exprArg1At(id), note, create);
				reachesExpr(exprAuxAt(id), note, create);
			case KBlockExpression:
				reachesStmts(exprArg0At(id), exprArg1At(id), note, create);
				reachesExpr(exprAuxAt(id), note, create);
			case KArrayLiteral | KTuple:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count)
					reachesExpr(poolAt(start + i), note, create);
			case KParameterOperation | KCall | KCNativeCall | KSuperCall:
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					reachesExpr(poolAt(start + i), note, create);
			case KEnumConstruct | KNew:
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						reachesExpr(poolAt(start + i), note, create);
				}
			case KSwitchExpression:
				reachesExpr(exprArg0At(id), note, create);
				var meta = exprAuxAt(id);
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount) {
								var guard = armTable[sc.armsStart + j].guardExpr;
								if (guard != TypedExprId.NONE)
									reachesExpr(guard, note, create);
							}
						reachesExpr(sc.resultExpr, note, create);
					}
				}
				var def = exprArg1At(id);
				if (def != TypedExprId.NONE)
					reachesExpr(def, note, create);
			case KObjectLiteral:
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						reachesExpr(poolAt(start + i * 2 + 1), note, create);
				}
			case KMapLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count) {
					reachesExpr(poolAt(start + i * 2), note, create);
					reachesExpr(poolAt(start + i * 2 + 1), note, create);
				}
			case KArrayComprehension:
				reachesExpr(exprArg0At(id), note, create);
				var meta = exprAuxAt(id);
				var cond = poolAt(meta + 2);
				if (cond != TypedExprId.NONE)
					reachesExpr(cond, note, create);
				reachesExpr(exprArg1At(id), note, create);
			case KMapComprehension:
				reachesExpr(exprArg0At(id), note, create);
				var meta = exprAuxAt(id);
				var cond = poolAt(meta + 2);
				if (cond != TypedExprId.NONE)
					reachesExpr(cond, note, create);
				reachesExpr(exprArg1At(id), note, create);
				reachesExpr(poolAt(meta + 3), note, create);
			case KCollectionCall | KMethodCall:
				reachesExpr(exprArg0At(id), note, create);
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						reachesExpr(poolAt(start + i), note, create);
				}
			case KClosureCall:
				reachesExpr(exprArg0At(id), note, create);
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					reachesExpr(poolAt(start + i), note, create);
			case KStringSubstring:
				reachesExpr(exprArg0At(id), note, create);
				reachesExpr(exprArg1At(id), note, create);
				var end = exprAuxAt(id);
				if (end != TypedExprId.NONE)
					reachesExpr(end, note, create);
			default:
		}
	}

	/**
	 * Visits the direct child expressions and statement ranges of statement `id`, matching
	 * `TypedChildren.ofStatement` child-for-child with zero tree allocation.
	 */
	public function forEachStmtChild(id:TypedStmtId, onExpr:TypedExprId->Void, onStmts:Int->Int->Void):Void {
		switch stmtKindAt(id) {
			case SDeclare | SReturnVoid | SBreak | SContinue | SIncrement | SCapturedIncrement:
			case SVar | SAssign | SCapturedAssign:
				onExpr(stmtArg1At(id));
			case SStaticFieldAssign:
				onExpr(stmtArg2At(id));
			case SReturn | SThrow | SExpression:
				onExpr(stmtArg0At(id));
			case SFieldAssign:
				onExpr(stmtArg0At(id));
				onExpr(stmtArg2At(id));
			case SIndexAssign | SMapAssign:
				onExpr(stmtArg0At(id));
				onExpr(stmtArg1At(id));
				onExpr(stmtArg2At(id));
			case SDefer:
				onStmts(stmtArg0At(id), stmtArg1At(id));
			case STry:
				onStmts(stmtArg0At(id), stmtArg1At(id));
				var meta = stmtArg2At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var coldData = cold;
				var catchTable = coldData == null ? null : coldData.catches;
				if (catchTable != null)
					for (i in 0...cCount) {
						var c = catchTable[cStart + i];
						onStmts(c.stmtsStart, c.stmtsCount);
					}
			case SIf:
				onExpr(stmtArg0At(id));
				var meta = stmtArg1At(id);
				onStmts(poolAt(meta), poolAt(meta + 1));
				onStmts(poolAt(meta + 2), poolAt(meta + 3));
			case SWhile:
				onExpr(stmtArg0At(id));
				onStmts(stmtArg1At(id), stmtArg2At(id));
			case SDoWhile:
				onStmts(stmtArg1At(id), stmtArg2At(id));
				onExpr(stmtArg0At(id));
			case SForIn:
				onExpr(stmtArg0At(id));
				var meta = stmtArg1At(id);
				onStmts(poolAt(meta + 2), poolAt(meta + 3));
			case SSwitch:
				onExpr(stmtArg0At(id));
				var meta = stmtArg1At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount) {
								var guard = armTable[sc.armsStart + j].guardExpr;
								if (guard != TypedExprId.NONE)
									onExpr(guard);
							}
						onStmts(sc.stmtsStart, sc.stmtsCount);
					}
				onStmts(poolAt(meta + 2), poolAt(meta + 3));
			default:
		}
	}

	/**
	 * Visits the direct child expressions and statement ranges of expression `id`, matching
	 * `TypedChildren.ofExpression` child-for-child with zero tree allocation.
	 */
	public function forEachExprChild(id:TypedExprId, onExpr:TypedExprId->Void, onStmts:Int->Int->Void,
			walkLambdaCaptures:Bool = true):Void {
		switch exprKindAt(id) {
			case KIntLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KRuntimeDataAddress | KBoolLiteral
				| KEnumLiteral | KNullLiteral | KUnreachable | KBreakExpression | KContinueExpression | KVoidLiteral
				| KLocal | KCaptured | KClassRef | KStaticField | KFunctionRef | KPostfixLocal | KPostfixCaptured
				| KPostfixStaticField | KNewMap:
			case KLambda:
				if (walkLambdaCaptures) {
					var meta = exprAuxAt(id);
					var coldData = cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var cStart = poolAt(meta), cCount = poolAt(meta + 1);
						for (i in 0...cCount) {
							var cap = capTable[cStart + i];
							if (cap.sourceKind == TypedBodyCapture.SRC_EXPRESSION)
								onExpr(cap.sourceArg0);
						}
					}
				}
			case KEnumIndex | KEnumField | KNullableWrap | KCopy | KIntToFloat | KIntToInt64 | KFloatToInt | KToDynamic
				| KTypeTest | KMethodRef | KNegate | KNot | KThrowExpression | KNoReturn | KCast | KParameterConversion
				| KAbiCast | KToInterface | KField | KPostfixField | KArrayLength | KStringLength | KStringFromCharCode
				| KArrayPop | KEnumDynamicBox | KEnumDynamicView:
				onExpr(exprArg0At(id));
			case KNewArray:
				onExpr(exprArg1At(id));
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KRange | KIndex | KPostfixIndex
				| KMapGet | KStringIndexOf | KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift
				| KArraySort:
				onExpr(exprArg0At(id));
				onExpr(exprArg1At(id));
			case KConditional:
				onExpr(exprArg0At(id));
				onExpr(exprArg1At(id));
				onExpr(exprAuxAt(id));
			case KBlockExpression:
				onStmts(exprArg0At(id), exprArg1At(id));
				onExpr(exprAuxAt(id));
			case KArrayLiteral | KTuple:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KParameterOperation | KCall | KCNativeCall | KSuperCall:
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KEnumConstruct | KNew:
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						onExpr(poolAt(start + i));
				}
			case KSwitchExpression:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				var armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (armTable != null)
							for (j in 0...sc.armsCount) {
								var guard = armTable[sc.armsStart + j].guardExpr;
								if (guard != TypedExprId.NONE)
									onExpr(guard);
							}
						onExpr(sc.resultExpr);
					}
				}
				var def = exprArg1At(id);
				if (def != TypedExprId.NONE)
					onExpr(def);
			case KObjectLiteral:
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						onExpr(poolAt(start + i * 2 + 1));
				}
			case KMapLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				for (i in 0...count) {
					onExpr(poolAt(start + i * 2));
					onExpr(poolAt(start + i * 2 + 1));
				}
			case KArrayComprehension:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				var cond = poolAt(meta + 2);
				if (cond != TypedExprId.NONE)
					onExpr(cond);
				onExpr(exprArg1At(id));
			case KMapComprehension:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				var cond = poolAt(meta + 2);
				if (cond != TypedExprId.NONE)
					onExpr(cond);
				onExpr(exprArg1At(id));
				onExpr(poolAt(meta + 3));
			case KCollectionCall | KMethodCall:
				onExpr(exprArg0At(id));
				var meta = exprAuxAt(id);
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						onExpr(poolAt(start + i));
				}
			case KClosureCall:
				onExpr(exprArg0At(id));
				var start = exprArg1At(id), count = exprAuxAt(id);
				for (i in 0...count)
					onExpr(poolAt(start + i));
			case KStringSubstring:
				onExpr(exprArg0At(id));
				onExpr(exprArg1At(id));
				var end = exprAuxAt(id);
				if (end != TypedExprId.NONE)
					onExpr(end);
			default:
		}
	}

	/**
	 * Pre-order walk of every reachable statement and expression in this body starting from its root statements,
	 * with zero tree materialization.
	 */
	public function walk(onStmt:TypedStmtId->Void, onExpr:TypedExprId->Void, walkLambdaCaptures:Bool = true):Void {
		// The child callbacks are bound once per walk, so visiting a node allocates nothing.
		var walkExpr:TypedExprId->Void = _ -> {};
		var walkStmts:Int->Int->Void = (_, _) -> {};
		walkExpr = id -> {
			onExpr(id);
			forEachExprChild(id, walkExpr, walkStmts, walkLambdaCaptures);
		};
		walkStmts = (start, count) -> for (i in 0...count) {
			var id:TypedStmtId = poolAt(start + i);
			onStmt(id);
			forEachStmtChild(id, walkExpr, walkStmts);
		};
		walkStmts(rootStart, rootCount);
	}

	/** Losslessly reconstructs the full `Array<TypedStatement>` tree from this columnar body. */
	public function decode():Array<TypedStatement> {
		return decodeStmts(rootStart, rootCount);
	}

	function decodeStmts(start:Int, count:Int):Array<TypedStatement> {
		if (count == 0)
			return [];
		var out:Array<TypedStatement> = [];
		for (i in 0...count)
			out.push(decodeStmt(poolAt(start + i)));
		return out;
	}

	function decodeExprs(start:Int, count:Int):Array<TypedExpression> {
		if (count == 0)
			return [];
		var out:Array<TypedExpression> = [];
		for (i in 0...count)
			out.push(decodeExpr(poolAt(start + i)));
		return out;
	}

	public function decodeStmtSpan(id:TypedStmtId):SourceSpan
		return new SourceSpan(files[stmtSpanFileAt(id)], stmtSpanStartAt(id), stmtSpanEndAt(id));

	public function decodeExprSpan(id:TypedExprId):SourceSpan
		return new SourceSpan(files[exprSpanFileAt(id)], exprSpanStartAt(id), exprSpanEndAt(id));

	function decodeStmt(id:TypedStmtId):TypedStatement {
		var span = decodeStmtSpan(id);
		return switch stmtKindAt(id) {
			case SDeclare: TDeclare(locals[stmtArg0At(id)], types[stmtArg1At(id)], span);
			case SVar: TVar(locals[stmtArg0At(id)], decodeExpr(stmtArg1At(id)), span);
			case SAssign: TAssign(locals[stmtArg0At(id)], decodeExpr(stmtArg1At(id)), span);
			case SCapturedAssign: TCapturedAssign(strings[stmtArg0At(id)], decodeExpr(stmtArg1At(id)), span);
			case SFieldAssign: TFieldAssign(decodeExpr(stmtArg0At(id)), strings[stmtArg1At(id)],
				decodeExpr(stmtArg2At(id)), span);
			case SStaticFieldAssign: TStaticFieldAssign(strings[stmtArg0At(id)], strings[stmtArg1At(id)],
				decodeExpr(stmtArg2At(id)), span);
			case SIndexAssign: TIndexAssign(decodeExpr(stmtArg0At(id)), decodeExpr(stmtArg1At(id)),
				decodeExpr(stmtArg2At(id)), span);
			case SMapAssign: TMapAssign(decodeExpr(stmtArg0At(id)), decodeExpr(stmtArg1At(id)),
				decodeExpr(stmtArg2At(id)), span);
			case SReturn: TReturn(decodeExpr(stmtArg0At(id)), span);
			case SReturnVoid: TReturnVoid(span);
			case SThrow: TThrow(decodeExpr(stmtArg0At(id)), span);
			case SDefer: TDefer(decodeStmts(stmtArg0At(id), stmtArg1At(id)), span, stmtArg2At(id) != 0);
			case STry:
				var tryBranch = decodeStmts(stmtArg0At(id), stmtArg1At(id));
				var meta = stmtArg2At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var decodedCatches:Array<TypedCatch> = [];
				var coldData = cold;
				var catchTable = coldData == null ? null : coldData.catches;
				if (catchTable != null)
					for (i in 0...cCount) {
						var c = catchTable[cStart + i];
						decodedCatches.push({
							local: locals[c.local],
							type: types[c.type],
							subject: c.subject,
							statements: decodeStmts(c.stmtsStart, c.stmtsCount),
							span: new SourceSpan(files[c.spanFile], c.spanStart, c.spanEnd)
						});
					}
				TTry(tryBranch, decodedCatches, span);
			case SIf:
				var meta = stmtArg1At(id);
				TIf(decodeExpr(stmtArg0At(id)), decodeStmts(poolAt(meta), poolAt(meta + 1)),
					decodeStmts(poolAt(meta + 2), poolAt(meta + 3)), span);
			case SWhile: TWhile(decodeExpr(stmtArg0At(id)), decodeStmts(stmtArg1At(id), stmtArg2At(id)), span);
			case SDoWhile: TDoWhile(decodeStmts(stmtArg1At(id), stmtArg2At(id)), decodeExpr(stmtArg0At(id)), span);
			case SForIn:
				var meta = stmtArg1At(id);
				var kId = poolAt(meta), vId = poolAt(meta + 1);
				TForIn(kId < 0 ? null : locals[kId], vId < 0 ? null : locals[vId], decodeExpr(stmtArg0At(id)),
					decodeStmts(poolAt(meta + 2), poolAt(meta + 3)), span);
			case SBreak: TBreak(span);
			case SContinue: TContinue(span);
			case SSwitch:
				var meta = stmtArg1At(id);
				var cStart = poolAt(meta), cCount = poolAt(meta + 1);
				var decodedCases:Array<TypedSwitchCase> = [];
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						decodedCases.push({
							arms: decodeSwitchArms(sc.armsStart, sc.armsCount),
							statements: decodeStmts(sc.stmtsStart, sc.stmtsCount)
						});
					}
				TSwitch(decodeExpr(stmtArg0At(id)), decodedCases, decodeStmts(poolAt(meta + 2), poolAt(meta + 3)),
					stmtArg2At(id) != 0, span);
			case SIncrement: TIncrement(locals[stmtArg0At(id)], types[stmtArg1At(id)], stmtArg2At(id), span);
			case SCapturedIncrement: TCapturedIncrement(strings[stmtArg0At(id)], types[stmtArg1At(id)],
				stmtArg2At(id), span);
			case SExpression: TExpression(decodeExpr(stmtArg0At(id)), span);
			default:
				throw new InternalError('Unknown TypedBody statement kind ${stmtKindAt(id)}');
		};
	}

	public function decodeSwitchArms(start:Int, count:Int):Array<TypedSwitchArm> {
		var out:Array<TypedSwitchArm> = [];
		var coldData = cold;
		var armTable = coldData == null ? null : coldData.switchArms;
		if (armTable == null)
			return out;
		for (i in 0...count) {
			var arm = armTable[start + i];
			var arrPat:Null<TypedSwitchArrayPattern> = null;
			if (arm.arrayPattern != null) {
				var elems:Array<TypedSwitchArrayElement> = [];
				for (el in arm.arrayPattern) {
					elems.push({
						type: types[el.type],
						value: el.valueExpr == TypedExprId.NONE ? null : decodeExpr(el.valueExpr),
						subjectBinding: el.subjectBinding < 0 ? null : locals[el.subjectBinding],
						isCatchAll: el.isCatchAll,
						constructorIndex: el.constructorIndex,
						bindings: el.bindings,
						predicates: decodeSwitchPredicates(el.predicates)
					});
				}
				arrPat = {elements: elems};
			}
			out.push({
				value: decodeExpr(arm.valueExpr),
				subjectBinding: arm.subjectBinding < 0 ? null : locals[arm.subjectBinding],
				arrayPattern: arrPat,
				isCatchAll: arm.isCatchAll,
				guard: arm.guardExpr == TypedExprId.NONE ? null : decodeExpr(arm.guardExpr),
				enumName: arm.enumName < 0 ? null : strings[arm.enumName],
				constructorIndex: arm.constructorIndex,
				bindings: arm.bindings,
				predicates: decodeSwitchPredicates(arm.predicates),
				span: new SourceSpan(files[arm.spanFile], arm.spanStart, arm.spanEnd)
			});
		}
		return out;
	}

	public function decodeSwitchPredicates(list:ReadOnlyArray<TypedBodySwitchPredicate>):Array<TypedSwitchPredicate> {
		if (list.length == 0)
			return [];
		var out:Array<TypedSwitchPredicate> = [];
		for (p in list) {
			out.push({
				value: p.valueExpr == TypedExprId.NONE ? null : decodeExpr(p.valueExpr),
				arrayLength: p.arrayLength,
				type: types[p.type],
				fieldStorageType: types[p.fieldStorageType],
				index: p.index,
				path: p.path,
				nestedConstructorIndex: p.nestedConstructorIndex
			});
		}
		return out;
	}

	var activeBorrowedIds:Null<Array<Int>> = null;
	var activeBorrowedOut:Null<haxe.ds.ObjectMap<TypedExpression, Bool>> = null;

	public function decodeWithBorrowed(borrowedIds:Array<Int>,
			borrowedOut:haxe.ds.ObjectMap<TypedExpression, Bool>):Array<TypedStatement> {
		if (borrowedIds.length == 0)
			return decode();
		activeBorrowedIds = borrowedIds;
		activeBorrowedOut = borrowedOut;
		try {
			var out = decode();
			activeBorrowedIds = null;
			activeBorrowedOut = null;
			return out;
		} catch (error:haxe.Exception) {
			activeBorrowedIds = null;
			activeBorrowedOut = null;
			throw error;
		}
	}

	public static function containsSortedInt(sorted:Array<Int>, target:Int):Bool {
		var lo = 0, hi = sorted.length - 1;
		while (lo <= hi) {
			var mid = (lo + hi) >> 1;
			var v = sorted[mid];
			if (v == target)
				return true;
			if (v < target)
				lo = mid + 1;
			else
				hi = mid - 1;
		}
		return false;
	}

	function decodeExpr(id:TypedExprId):TypedExpression {
		var kind = decodeExprKind(id);
		var type = types[exprTypeAt(id)];
		var span = decodeExprSpan(id);
		var stable = exprStableFlowAt(id);
		var nonNullCast = exprKindAt(id) == KCast && exprArg1At(id) != 0;
		var extraId = exprExtraAt(id);
		var result:TypedExpression;
		if (extraId < 0)
			result = stable || nonNullCast ? new TypedExpression(kind, type, span, stable, null, null, null, null,
				nonNullCast) : new TypedExpression(kind, type, span);
		else {
			var coldData = cold;
			var extraTable = coldData == null ? null : coldData.extras;
			if (extraTable == null)
				result = stable || nonNullCast ? new TypedExpression(kind, type, span, stable, null, null, null, null,
					nonNullCast) : new TypedExpression(kind, type, span);
			else {
				var extra = extraTable[extraId];
				result = new TypedExpression(kind, type, span, stable || extra.stableFlowValue,
					extra.mapKeySource == TypedExprId.NONE ? null : decodeExpr(extra.mapKeySource),
					extra.storageType < 0 ? null : types[extra.storageType],
					extra.semanticReference < 0 ? null : strings[extra.semanticReference], extra.parameterSource,
					nonNullCast);
			}
		}
		var bIds = activeBorrowedIds;
		var borrowedOut = activeBorrowedOut;
		if (bIds != null && borrowedOut != null && containsSortedInt(bIds, id))
			borrowedOut.set(result, true);
		return result;
	}

	function decodeExprKind(id:TypedExprId):TypedExpressionKind {
		return switch exprKindAt(id) {
			case KIntLiteral: TIntLiteral(exprArg0At(id));
			case KInt64Literal: TInt64Literal(exprArg0At(id), exprArg1At(id));
			case KFloatLiteral: TFloatLiteral(floats[exprArg0At(id)]);
			case KStringLiteral: TStringLiteral(strings[exprArg0At(id)]);
			case KRuntimeDataAddress:
				var start = exprArg0At(id), count = exprArg1At(id);
				var raw:Array<Int> = [];
				for (i in 0...count)
					raw.push(poolAt(start + i));
				TRuntimeDataAddress(raw);
			case KBoolLiteral: TBoolLiteral(exprArg0At(id) != 0);
			case KEnumLiteral: TEnumLiteral(strings[exprArg0At(id)], exprArg1At(id));
			case KEnumConstruct:
				var meta = exprAuxAt(id);
				var args = meta < 0 ? [] : decodeExprs(poolAt(meta), poolAt(meta + 1));
				TEnumConstruct(strings[exprArg0At(id)], exprArg1At(id), args);
			case KEnumIndex: TEnumIndex(decodeExpr(exprArg0At(id)));
			case KEnumField: TEnumField(decodeExpr(exprArg0At(id)), exprArg1At(id), exprAuxAt(id));
			case KNullLiteral: TNullLiteral;
			case KUnreachable: TUnreachable;
			case KVoidLiteral: TVoidLiteral;
			case KNullableWrap: TNullableWrap(decodeExpr(exprArg0At(id)));
			case KCopy:
				var coldData = cold;
				var layouts = coldData == null ? null : coldData.copyLayouts;
				if (layouts == null)
					throw new InternalError("Missing copyLayouts table in TypedBody");
				TCopy(decodeExpr(exprArg0At(id)), layouts[exprArg1At(id)]);
			case KIntToFloat: TIntToFloat(decodeExpr(exprArg0At(id)));
			case KIntToInt64: TIntToInt64(decodeExpr(exprArg0At(id)));
			case KFloatToInt: TFloatToInt(decodeExpr(exprArg0At(id)));
			case KToDynamic: TToDynamic(decodeExpr(exprArg0At(id)));
			case KTypeTest:
				var testKind = exprAuxAt(id) == 0 ? TypeTestKind.Instance : TypeTestKind.Exact;
				TTypeTest(decodeExpr(exprArg0At(id)), types[exprArg1At(id)], testKind);
			case KLocal: TLocal(locals[exprArg0At(id)]);
			case KCaptured: TCaptured(strings[exprArg0At(id)]);
			case KClassRef: TClassRef(strings[exprArg0At(id)]);
			case KStaticField: TStaticField(strings[exprArg0At(id)], strings[exprArg1At(id)]);
			case KFunctionRef: TFunctionRef(strings[exprArg0At(id)]);
			case KMethodRef:
				var dyn:Null<Bool> = switch exprAuxAt(id) {
					case 0: null;
					case 1: false;
					default: true;
				};
				TMethodRef(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)], dyn);
			case KLambda:
				var envId = exprArg1At(id), meta = exprAuxAt(id);
				var decodedCaptures:Array<TypedCapture> = [];
				var coldData = cold;
				var capTable = coldData == null ? null : coldData.captures;
				if (meta >= 0 && capTable != null) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					for (i in 0...cCount) {
						var cap = capTable[cStart + i];
						var source = switch cap.sourceKind {
							case TypedBodyCapture.SRC_LOCAL: CaptureLocal(locals[cap.sourceArg0]);
							case TypedBodyCapture.SRC_RECEIVER: CaptureReceiver;
							case TypedBodyCapture.SRC_CELL_LOCAL: CaptureCellLocal(locals[cap.sourceArg0],
								strings[cap.sourceArg1]);
							case TypedBodyCapture.SRC_ENV_FIELD: CaptureEnvironmentField(strings[cap.sourceArg0]);
							case TypedBodyCapture.SRC_CELL_ENV_FIELD: CaptureCellEnvironmentField(strings[cap.sourceArg0],
								strings[cap.sourceArg1]);
							default: CaptureExpression(decodeExpr(cap.sourceArg0));
						};
						decodedCaptures.push({
							field: strings[cap.field],
							local: locals[cap.local],
							type: types[cap.type],
							storageType: types[cap.storageType],
							source: source
						});
					}
				}
				TLambda(strings[exprArg0At(id)], envId < 0 ? null : strings[envId], decodedCaptures);
			case KAdd: TAdd(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KSub: TSub(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KMul: TMul(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KDiv: TDiv(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KMod: TMod(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KBitAnd: TBitAnd(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KBitXor: TBitXor(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KBitOr: TBitOr(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KShiftLeft: TShiftLeft(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KShiftRight: TShiftRight(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KUnsignedShiftRight: TUnsignedShiftRight(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KNegate: TNegate(decodeExpr(exprArg0At(id)));
			case KLess: TLess(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KLessEqual: TLessEqual(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KEqual: TEqual(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KNot: TNot(decodeExpr(exprArg0At(id)));
			case KAnd: TAnd(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KOr: TOr(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KConditional: TConditional(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)),
				decodeExpr(exprAuxAt(id)));
			case KBlockExpression: TBlockExpression(decodeStmts(exprArg0At(id), exprArg1At(id)),
				decodeExpr(exprAuxAt(id)));
			case KThrowExpression: TThrowExpression(decodeExpr(exprArg0At(id)));
			case KBreakExpression: TBreakExpression;
			case KContinueExpression: TContinueExpression;
			case KNoReturn: TNoReturn(decodeExpr(exprArg0At(id)));
			case KCast: TCast(decodeExpr(exprArg0At(id)));
			case KAbiCast: TAbiCast(decodeExpr(exprArg0At(id)));
			case KParameterConversion:
				var convKind = switch exprArg1At(id) {
					case 0: ParameterConversionKind.Coerce;
					case 1: ParameterConversionKind.Boundary;
					case 2: ParameterConversionKind.Cast;
					default: ParameterConversionKind.Bind;
				};
				TParameterConversion(decodeExpr(exprArg0At(id)), convKind);
			case KParameterOperation:
				var coldData = cold;
				var ops = coldData == null ? null : coldData.paramOps;
				if (ops == null)
					throw new InternalError("Missing paramOps table in TypedBody");
				TParameterOperation(ops[exprArg0At(id)], decodeExprs(exprArg1At(id), exprAuxAt(id)));
			case KSwitchExpression:
				var defId = exprArg1At(id), meta = exprAuxAt(id);
				var decodedCases:Array<TypedSwitchExpressionCase> = [];
				var coldData = cold;
				var caseTable = coldData == null ? null : coldData.switchExprCases;
				if (meta >= 0 && caseTable != null) {
					var cStart = poolAt(meta), cCount = poolAt(meta + 1);
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						decodedCases.push({
							arms: decodeSwitchArms(sc.armsStart, sc.armsCount),
							result: decodeExpr(sc.resultExpr)
						});
					}
				}
				TSwitchExpression(decodeExpr(exprArg0At(id)), decodedCases,
					defId == TypedExprId.NONE ? null : decodeExpr(defId));
			case KObjectLiteral:
				var meta = exprAuxAt(id);
				var fields:Array<TypedObjectField> = [];
				if (meta >= 0) {
					var start = poolAt(meta), count = poolAt(meta + 1);
					for (i in 0...count)
						fields.push({
							name: strings[poolAt(start + i * 2)],
							value: decodeExpr(poolAt(start + i * 2 + 1))
						});
				}
				TObjectLiteral(strings[exprArg0At(id)], fields, exprArg1At(id) != 0);
			case KArrayLiteral: TArrayLiteral(decodeExprs(exprArg0At(id), exprArg1At(id)));
			case KTuple: TTuple(decodeExprs(exprArg0At(id), exprArg1At(id)));
			case KMapLiteral:
				var start = exprArg0At(id), count = exprArg1At(id);
				var entries:Array<TypedMapEntry> = [];
				for (i in 0...count)
					entries.push({
						key: decodeExpr(poolAt(start + i * 2)),
						value: decodeExpr(poolAt(start + i * 2 + 1))
					});
				TMapLiteral(entries);
			case KArrayComprehension:
				var meta = exprAuxAt(id);
				var kId = poolAt(meta), vId = poolAt(meta + 1), condId = poolAt(meta + 2);
				TArrayComprehension(kId < 0 ? null : locals[kId], vId < 0 ? null : locals[vId],
					decodeExpr(exprArg0At(id)), condId == TypedExprId.NONE ? null : decodeExpr(condId),
					decodeExpr(exprArg1At(id)), poolAt(meta + 3) != 0);
			case KMapComprehension:
				var meta = exprAuxAt(id);
				var kId = poolAt(meta), vId = poolAt(meta + 1), condId = poolAt(meta + 2);
				TMapComprehension(kId < 0 ? null : locals[kId], vId < 0 ? null : locals[vId],
					decodeExpr(exprArg0At(id)), condId == TypedExprId.NONE ? null : decodeExpr(condId),
					decodeExpr(exprArg1At(id)), decodeExpr(poolAt(meta + 3)));
			case KRange: TRange(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KCall: TCall(strings[exprArg0At(id)], decodeExprs(exprArg1At(id), exprAuxAt(id)));
			case KCNativeCall: TCNativeCall(strings[exprArg0At(id)], decodeExprs(exprArg1At(id), exprAuxAt(id)));
			case KCollectionCall:
				var meta = exprAuxAt(id);
				var args = meta < 0 ? [] : decodeExprs(poolAt(meta), poolAt(meta + 1));
				TCollectionCall(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)], args);
			case KClosureCall: TClosureCall(decodeExpr(exprArg0At(id)), decodeExprs(exprArg1At(id), exprAuxAt(id)));
			case KToInterface: TToInterface(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)]);
			case KNew:
				var meta = exprAuxAt(id);
				var args = meta < 0 ? [] : decodeExprs(poolAt(meta), poolAt(meta + 1));
				TNew(strings[exprArg0At(id)], args, exprArg1At(id) != 0);
			case KNewArray: TNewArray(types[exprArg0At(id)], decodeExpr(exprArg1At(id)));
			case KNewMap: TNewMap(types[exprArg0At(id)], types[exprArg1At(id)]);
			case KField: TField(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)]);
			case KMethodCall:
				var meta = exprAuxAt(id);
				var args = meta < 0 ? [] : decodeExprs(poolAt(meta), poolAt(meta + 1));
				TMethodCall(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)], args);
			case KSuperCall: TSuperCall(strings[exprArg0At(id)], decodeExprs(exprArg1At(id), exprAuxAt(id)));
			case KIndex: TIndex(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KPostfixLocal: TPostfixLocal(locals[exprArg0At(id)], exprArg1At(id));
			case KPostfixCaptured: TPostfixCaptured(strings[exprArg0At(id)], exprArg1At(id));
			case KPostfixStaticField: TPostfixStaticField(strings[exprArg0At(id)], strings[exprArg1At(id)],
				exprAuxAt(id));
			case KPostfixField: TPostfixField(decodeExpr(exprArg0At(id)), strings[exprArg1At(id)], exprAuxAt(id));
			case KPostfixIndex: TPostfixIndex(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)), exprAuxAt(id));
			case KMapGet: TMapGet(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KArrayLength: TArrayLength(decodeExpr(exprArg0At(id)));
			case KStringLength: TStringLength(decodeExpr(exprArg0At(id)));
			case KStringIndexOf: TStringIndexOf(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KStringCharAt: TStringCharAt(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KStringCharCodeAt: TStringCharCodeAt(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KStringFromCharCode: TStringFromCharCode(decodeExpr(exprArg0At(id)));
			case KStringSubstring:
				var endId = exprAuxAt(id);
				TStringSubstring(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)),
					endId == TypedExprId.NONE ? null : decodeExpr(endId));
			case KArrayPush: TArrayPush(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KArrayUnshift: TArrayUnshift(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KArrayPop: TArrayPop(decodeExpr(exprArg0At(id)));
			case KArraySort: TArraySort(decodeExpr(exprArg0At(id)), decodeExpr(exprArg1At(id)));
			case KEnumDynamicBox: TEnumDynamicBox(decodeExpr(exprArg0At(id)), types[exprArg1At(id)]);
			case KEnumDynamicView: TEnumDynamicView(decodeExpr(exprArg0At(id)), types[exprArg1At(id)]);
			default:
				throw new InternalError('Unknown TypedBody expression kind ${exprKindAt(id)}');
		};
	}
}

/**
 * Reusable per-worker scratch builder that encodes `Array<TypedStatement>` into a 2-buffer `TypedBody`
 * without reallocating scratch buffers between functions.
 */
@:nullSafety(Strict)
final class TypedBodyBuilder {
	@:processWide("the pool of bodies without entries: an empty pool is replaced, never written (`TypedTypeMap`)")
	static final EMPTY_FLOATS:Array<Float> = [];
	@:processWide("the pool of bodies without entries: an empty pool is replaced, never written (`TypedTypeMap`)")
	static final EMPTY_STRINGS:Array<String> = [];
	@:processWide("the pool of bodies without entries: an empty pool is replaced, never written (`TypedTypeMap`)")
	static final EMPTY_LOCALS:Array<TypedLocal> = [];
	@:processWide("the pool of bodies without entries: an empty pool is replaced, never written (`TypedTypeMap`)")
	static final EMPTY_TYPES:Array<CompilerType> = [];
	@:processWide("the pool of bodies without entries: an empty pool is replaced, never written (`TypedTypeMap`)")
	static final EMPTY_FILES:Array<SourceFile> = [];
	static final EMPTY_PREDICATES:ReadOnlyArray<TypedBodySwitchPredicate> = [];
	static final EMPTY_BINDINGS:Array<compiler.types.TypedAst.TypedSwitchBinding> = [];

	final exprKind = new IrByteColumn();
	final exprInts = new IrColumn();
	final exprSpanFiles = new IrColumn();
	final stmtKind = new IrByteColumn();
	final stmtInts = new IrColumn();
	final stmtSpanFiles = new IrColumn();
	final intPool = new IrColumn();
	final scratchLongSpans = new IrColumn();
	public final stmtStack:Array<TypedStmtId> = [];
	public final exprStack:Array<TypedExprId> = [];
	public final lastBorrowedExprIds:Array<Int> = [];
	var borrowedSource:Null<haxe.ds.ObjectMap<TypedExpression, Bool>> = null;
	public var trackingBorrowed = false;

	// Reusable scratch pools (copied exact-sized into the resulting TypedBody to avoid intermediate array growth).
	final scratchFloats:Array<Float> = [];
	final scratchStrings:Array<String> = [];
	final scratchLocals:Array<TypedLocal> = [];
	// Only the kind is shared. Each use retains its own type, span, flow facts and borrowing identity.
	final localReads:Array<Null<TypedExpressionKind>> = [];
	final scratchTypes:Array<CompilerType> = [];
	final scratchFiles:Array<SourceFile> = [];
	static inline final SCALAR_TYPE_SLOTS = 19;

	final scalarTypeIds:Array<Int> = [for (_ in 0...SCALAR_TYPE_SLOTS) -1];
	final classTypeMap:Map<Int, Int> = [];
	var hasClassTypeMap = false;
	final stringMap:Map<String, Int> = [];
	var hasStringMap = false;

	var extraExprIds:Null<Array<Int>> = null;
	var extras:Null<Array<TypedBodyExtra>> = null;
	var catches:Null<Array<TypedBodyCatch>> = null;
	var captures:Null<Array<TypedBodyCapture>> = null;
	var switchCases:Null<Array<TypedBodySwitchCase>> = null;
	var switchExprCases:Null<Array<TypedBodySwitchExprCase>> = null;
	var switchArms:Null<Array<TypedBodySwitchArm>> = null;
	var copyLayouts:Null<Array<ValueCopyLayout>> = null;
	var paramOps:Null<Array<ParameterOperation>> = null;

	public function new() {}

	public function release():Void {
		exprKind.release();
		exprInts.release();
		exprSpanFiles.release();
		stmtKind.release();
		stmtInts.release();
		stmtSpanFiles.release();
		intPool.release();
		scratchLongSpans.release();
	}

	inline function packSpan(start:Int, end:Int):Int {
		var len = end - start;
		if (start >= 0 && start < 0x80000 && len >= 0 && len <= 0xFFF)
			return (start << 12) | len;
		var idx = scratchLongSpans.length >> 1;
		scratchLongSpans.push(start);
		scratchLongSpans.push(end);
		return ~idx;
	}

	inline function unpackSpanStart(packed:Int):Int
		return packed >= 0 ? (packed >>> 12) : scratchLongSpans[(~packed) * 2];

	inline function unpackSpanEnd(packed:Int):Int
		return packed >= 0 ? ((packed >>> 12) + (packed & 0xFFF)) : scratchLongSpans[(~packed) * 2 + 1];

	/** The arguments this builder marks borrowed by identity, as `begin` was given them. */
	public inline function borrowedArguments():Null<haxe.ds.ObjectMap<TypedExpression, Bool>>
		return borrowedSource;

	public function begin(?borrowed:haxe.ds.ObjectMap<TypedExpression, Bool>):Void {
		reset();
		stmtStack.truncate(0);
		exprStack.truncate(0);
		lastBorrowedExprIds.truncate(0);
		borrowedSource = borrowed;
		trackingBorrowed = borrowed != null;
	}

	public function abort():Void {
		stmtStack.truncate(0);
		exprStack.truncate(0);
		trackingBorrowed = false;
		detachPools();
	}

	public inline function markExprs():Int
		return exprStack.length;

	public inline function pushExpr(id:TypedExprId):Void
		exprStack.push(id);

	public inline function truncateExprs(mark:Int):Void
		exprStack.truncate(mark);

	public function commitExprs(mark:Int):Int {
		var count = exprStack.length - mark;
		if (count <= 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = exprStack[mark + i];
		exprStack.truncate(mark);
		return start;
	}

	public inline function markBorrowedExpr(id:TypedExprId):Void {
		if (trackingBorrowed)
			lastBorrowedExprIds.push(id);
	}

	public inline function markStmts():Int
		return stmtStack.length;

	public inline function pushStmt(id:TypedStmtId):Void
		stmtStack.push(id);

	public inline function truncateStmts(mark:Int):Void
		stmtStack.truncate(mark);

	public function commitStmts(mark:Int):Int {
		var count = stmtStack.length - mark;
		if (count <= 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = stmtStack[mark + i];
		stmtStack.truncate(mark);
		return start;
	}

	public inline function stmtKindAt(id:TypedStmtId):TypedStmtKind
		return stmtKind[id];

	public inline function stmtArg0At(id:TypedStmtId):Int
		return stmtInts[id * TypedBody.STMT_STRIDE + 1];

	public inline function stmtArg1At(id:TypedStmtId):Int
		return stmtInts[id * TypedBody.STMT_STRIDE + 2];

	public inline function stmtArg2At(id:TypedStmtId):Int
		return stmtInts[id * TypedBody.STMT_STRIDE + 3];

	public inline function poolAt(index:Int):Int
		return intPool[index];

	public inline function exprKindAt(id:TypedExprId):TypedExprKind
		return exprKind[id] & 0x7F;

	public inline function exprStableFlowAt(id:TypedExprId):Bool
		return (exprKind[id] & TypedBody.STABLE_FLOW_BIT) != 0;

	public inline function exprTypeAt(id:TypedExprId):CompilerType
		return scratchTypes[exprInts[id * TypedBody.EXPR_STRIDE]];

	public inline function exprSpanAt(id:TypedExprId):SourceSpan {
		var packed = exprInts[id * TypedBody.EXPR_STRIDE + 1];
		return new SourceSpan(scratchFiles[exprSpanFiles[id]], unpackSpanStart(packed), unpackSpanEnd(packed));
	}

	public inline function exprArg0At(id:TypedExprId):Int
		return exprInts[id * TypedBody.EXPR_STRIDE + 2];

	public inline function exprArg1At(id:TypedExprId):Int
		return exprInts[id * TypedBody.EXPR_STRIDE + 3];

	public inline function exprAuxAt(id:TypedExprId):Int
		return exprInts[id * TypedBody.EXPR_STRIDE + 4];

	/**
	 * The view of the operation `id` when it is code the elaboration pass makes, read as its view until then
	 * (`DecisionShape`, `ParameterOperation.GenericCall`), or -1.
	 */
	public function decisionViewAt(id:TypedExprId):Int {
		if (exprKindAt(id) != KParameterOperation || paramOps == null)
			return -1;
		return switch paramOps[exprArg0At(id)] {
			case Represented(_), GenericCall(_): intPool[exprArg1At(id)];
			default: -1;
		};
	}

	public inline function stringAt(index:Int):String
		return scratchStrings[index];

	public inline function localAt(index:Int):TypedLocal
		return scratchLocals[index];

	public inline function typeAt(index:Int):CompilerType
		return scratchTypes[index];

	public inline function floatAt(index:Int):Float
		return scratchFloats[index];

	public function exprParamOpAt(id:TypedExprId):Null<ParameterOperation> {
		if (exprKindAt(id) != KParameterOperation || paramOps == null)
			return null;
		return paramOps[exprArg0At(id)];
	}

	public function exprStorageTypeAt(id:TypedExprId):Null<CompilerType> {
		var extraId = exprExtraAt(id);
		if (extraId < 0 || extras == null)
			return null;
		var st = extras[extraId].storageType;
		return st < 0 ? null : scratchTypes[st];
	}

	public function exprExtraAt(id:TypedExprId):Int {
		var ids = extraExprIds;
		if (ids == null)
			return -1;
		var target:Int = id;
		var lo = 0, hi = ids.length - 1;
		while (lo <= hi) {
			var mid = (lo + hi) >> 1;
			var v = ids[mid];
			if (v == target)
				return mid;
			if (v < target)
				lo = mid + 1;
			else
				hi = mid - 1;
		}
		return -1;
	}

	public function exprMapKeySourceAt(id:TypedExprId):TypedExprId {
		var extraId = exprExtraAt(id);
		if (extraId < 0 || extras == null)
			return TypedExprId.NONE;
		return extras[extraId].mapKeySource;
	}

	public function decodeExpr(id:TypedExprId):TypedExpression {
		// Lightweight view over current scratch columns for rare cold-helper interop without finishDirect().
		var b = id * TypedBody.EXPR_STRIDE;
		var type = scratchTypes[exprInts[b]];
		var packed = exprInts[b + 1];
		var span = new SourceSpan(scratchFiles[exprSpanFiles[id]], unpackSpanStart(packed), unpackSpanEnd(packed));
		var stable = exprStableFlowAt(id);
		var nonNullCast = exprKindAt(id) == KCast && exprArg1At(id) != 0;
		var kind = decodeBuilderExprKind(id);
		var extraId = exprExtraAt(id);
		var result:TypedExpression;
		if (extraId < 0 || extras == null)
			result = stable || nonNullCast ? new TypedExpression(kind, type, span, stable, null, null, null, null,
				nonNullCast) : new TypedExpression(kind, type, span);
		else {
			var ex = extras[extraId];
			result = new TypedExpression(kind, type, span, stable || ex.stableFlowValue,
				ex.mapKeySource == TypedExprId.NONE ? null : decodeExpr(ex.mapKeySource),
				ex.storageType < 0 ? null : scratchTypes[ex.storageType],
				ex.semanticReference < 0 ? null : scratchStrings[ex.semanticReference], ex.parameterSource,
				nonNullCast);
		}
		var borrowed = borrowedSource;
		if (borrowed != null && lastBorrowedExprIds.length > 0
			&& TypedBody.containsSortedInt(lastBorrowedExprIds, id))
			borrowed.set(result, true);
		return result;
	}

	function decodeBuilderExprs(start:Int, count:Int):Array<TypedExpression> {
		var out:Array<TypedExpression> = [];
		for (i in 0...count)
			out.push(decodeExpr(intPool[start + i]));
		return out;
	}

	public function decodeBuilderStmts(start:Int, count:Int):Array<TypedStatement> {
		var out:Array<TypedStatement> = [];
		for (i in 0...count)
			out.push(decodeBuilderStmt(intPool[start + i]));
		return out;
	}

	public function decodeBuilderStmt(id:TypedStmtId):TypedStatement {
		var b = id * TypedBody.STMT_STRIDE;
		var packed = stmtInts[b];
		var span = new SourceSpan(scratchFiles[stmtSpanFiles[id]], unpackSpanStart(packed), unpackSpanEnd(packed));
		var a0 = stmtInts[b + 1], a1 = stmtInts[b + 2], a2 = stmtInts[b + 3];
		return switch stmtKind[id] {
			case SDeclare: TDeclare(scratchLocals[a0], scratchTypes[a1], span);
			case SVar: TVar(scratchLocals[a0], decodeExpr(a1), span);
			case SAssign: TAssign(scratchLocals[a0], decodeExpr(a1), span);
			case SCapturedAssign: TCapturedAssign(scratchStrings[a0], decodeExpr(a1), span);
			case SFieldAssign: TFieldAssign(decodeExpr(a0), scratchStrings[a1], decodeExpr(a2), span);
			case SStaticFieldAssign: TStaticFieldAssign(scratchStrings[a0], scratchStrings[a1], decodeExpr(a2), span);
			case SIndexAssign: TIndexAssign(decodeExpr(a0), decodeExpr(a1), decodeExpr(a2), span);
			case SMapAssign: TMapAssign(decodeExpr(a0), decodeExpr(a1), decodeExpr(a2), span);
			case SReturn: TReturn(decodeExpr(a0), span);
			case SReturnVoid: TReturnVoid(span);
			case SThrow: TThrow(decodeExpr(a0), span);
			case SDefer: TDefer(decodeBuilderStmts(a0, a1), span, a2 != 0);
			case STry:
				var cStart = intPool[a2], cCount = intPool[a2 + 1];
				var decodedCatches:Array<TypedCatch> = [];
				var catches = this.catches;
				if (catches != null)
					for (i in 0...cCount) {
						var c = catches[cStart + i];
						decodedCatches.push({
							local: scratchLocals[c.local],
							type: scratchTypes[c.type],
							subject: c.subject,
							statements: decodeBuilderStmts(c.stmtsStart, c.stmtsCount),
							span: new SourceSpan(scratchFiles[c.spanFile], c.spanStart, c.spanEnd)
						});
					}
				TTry(decodeBuilderStmts(a0, a1), decodedCatches, span);
			case SIf:
				var thenStart = intPool[a1], thenCount = intPool[a1 + 1];
				var elseStart = intPool[a1 + 2], elseCount = intPool[a1 + 3];
				TIf(decodeExpr(a0), decodeBuilderStmts(thenStart, thenCount), decodeBuilderStmts(elseStart, elseCount),
					span);
			case SWhile: TWhile(decodeExpr(a0), decodeBuilderStmts(a1, a2), span);
			case SDoWhile: TDoWhile(decodeBuilderStmts(a1, a2), decodeExpr(a0), span);
			case SForIn:
				var kLocal = intPool[a1], vLocal = intPool[a1 + 1];
				var bodyStart = intPool[a1 + 2], bodyCount = intPool[a1 + 3];
				TForIn(kLocal < 0 ? null : scratchLocals[kLocal], vLocal < 0 ? null : scratchLocals[vLocal],
					decodeExpr(a0), decodeBuilderStmts(bodyStart, bodyCount), span);
			case SBreak: TBreak(span);
			case SContinue: TContinue(span);
			case SSwitch:
				var cStart = intPool[a1], cCount = intPool[a1 + 1];
				var defStart = intPool[a1 + 2], defCount = intPool[a1 + 3];
				var decodedCases:Array<TypedSwitchCase> = [];
				var switchCases = this.switchCases;
				if (switchCases != null)
					for (i in 0...cCount) {
						var sc = switchCases[cStart + i];
						decodedCases.push({
							arms: decodeBuilderSwitchArms(sc.armsStart, sc.armsCount),
							statements: decodeBuilderStmts(sc.stmtsStart, sc.stmtsCount)
						});
					}
				TSwitch(decodeExpr(a0), decodedCases, decodeBuilderStmts(defStart, defCount), a2 != 0, span);
			case SIncrement: TIncrement(scratchLocals[a0], scratchTypes[a1], a2, span);
			case SCapturedIncrement: TCapturedIncrement(scratchStrings[a0], scratchTypes[a1], a2, span);
			case SExpression: TExpression(decodeExpr(a0), span);
			default: throw new InternalError('Unknown TypedBodyBuilder statement kind ${stmtKind[id]}');
		};
	}

	function decodeBuilderSwitchArms(start:Int, count:Int):Array<TypedSwitchArm> {
		var out:Array<TypedSwitchArm> = [];
		var switchArms = this.switchArms;
		if (switchArms == null)
			return out;
		for (i in 0...count) {
			var a = switchArms[start + i];
			var arrPat:Null<TypedSwitchArrayPattern> = null;
			if (a.arrayPattern != null) {
				var els:Array<TypedSwitchArrayElement> = [];
				for (el in a.arrayPattern)
					els.push({
						type: scratchTypes[el.type],
						value: el.valueExpr == TypedExprId.NONE ? null : decodeExpr(el.valueExpr),
						subjectBinding: el.subjectBinding < 0 ? null : scratchLocals[el.subjectBinding],
						isCatchAll: el.isCatchAll,
						constructorIndex: el.constructorIndex,
						bindings: el.bindings,
						predicates: decodeBuilderSwitchPredicates(el.predicates)
					});
				arrPat = {elements: els};
			}
			out.push({
				value: decodeExpr(a.valueExpr),
				subjectBinding: a.subjectBinding < 0 ? null : scratchLocals[a.subjectBinding],
				arrayPattern: arrPat,
				isCatchAll: a.isCatchAll,
				guard: a.guardExpr == TypedExprId.NONE ? null : decodeExpr(a.guardExpr),
				enumName: a.enumName < 0 ? null : scratchStrings[a.enumName],
				constructorIndex: a.constructorIndex,
				bindings: a.bindings,
				predicates: decodeBuilderSwitchPredicates(a.predicates),
				span: new SourceSpan(scratchFiles[a.spanFile], a.spanStart, a.spanEnd)
			});
		}
		return out;
	}

	function decodeBuilderSwitchPredicates(list:ReadOnlyArray<TypedBodySwitchPredicate>):Array<TypedSwitchPredicate> {
		var out:Array<TypedSwitchPredicate> = [];
		for (p in list)
			out.push({
				value: p.valueExpr == TypedExprId.NONE ? null : decodeExpr(p.valueExpr),
				arrayLength: p.arrayLength,
				type: scratchTypes[p.type],
				fieldStorageType: scratchTypes[p.fieldStorageType],
				index: p.index,
				path: p.path,
				nestedConstructorIndex: p.nestedConstructorIndex
			});
		return out;
	}

	function localRead(index:Int):TypedExpressionKind {
		while (localReads.length <= index)
			localReads.push(null);
		var kind = localReads[index];
		if (kind == null)
			localReads[index] = kind = TLocal(scratchLocals[index]);
		return kind;
	}

	function decodeBuilderExprKind(id:TypedExprId):TypedExpressionKind {
		var a0 = exprArg0At(id), a1 = exprArg1At(id), aux = exprAuxAt(id);
		return switch exprKindAt(id) {
			case KIntLiteral: TIntLiteral(a0);
			case KInt64Literal: TInt64Literal(a0, a1);
			case KFloatLiteral: TFloatLiteral(scratchFloats[a0]);
			case KStringLiteral: TStringLiteral(scratchStrings[a0]);
			case KRuntimeDataAddress:
				var raw:Array<Int> = [];
				for (i in 0...a1)
					raw.push(intPool[a0 + i]);
				TRuntimeDataAddress(raw);
			case KBoolLiteral: TBoolLiteral(a0 != 0);
			case KEnumLiteral: TEnumLiteral(scratchStrings[a0], a1);
			case KEnumConstruct:
				var args = aux < 0 ? [] : decodeBuilderExprs(intPool[aux], intPool[aux + 1]);
				TEnumConstruct(scratchStrings[a0], a1, args);
			case KEnumIndex: TEnumIndex(decodeExpr(a0));
			case KEnumField: TEnumField(decodeExpr(a0), a1, aux);
			case KNullLiteral: TNullLiteral;
			case KUnreachable: TUnreachable;
			case KVoidLiteral: TVoidLiteral;
			case KNullableWrap: TNullableWrap(decodeExpr(a0));
			case KCopy:
				var copyLayouts = this.copyLayouts;
				if (copyLayouts == null)
					throw new InternalError("Missing copyLayouts in TypedBodyBuilder");
				TCopy(decodeExpr(a0), copyLayouts[a1]);
			case KIntToFloat: TIntToFloat(decodeExpr(a0));
			case KIntToInt64: TIntToInt64(decodeExpr(a0));
			case KFloatToInt: TFloatToInt(decodeExpr(a0));
			case KToDynamic: TToDynamic(decodeExpr(a0));
			case KTypeTest:
				var testKind = aux == 0 ? TypeTestKind.Instance : TypeTestKind.Exact;
				TTypeTest(decodeExpr(a0), scratchTypes[a1], testKind);
			case KLocal: localRead(a0);
			case KCaptured: TCaptured(scratchStrings[a0]);
			case KClassRef: TClassRef(scratchStrings[a0]);
			case KStaticField: TStaticField(scratchStrings[a0], scratchStrings[a1]);
			case KFunctionRef: TFunctionRef(scratchStrings[a0]);
			case KMethodRef:
				var dyn:Null<Bool> = switch aux {
					case 0: null;
					case 1: false;
					default: true;
				};
				TMethodRef(decodeExpr(a0), scratchStrings[a1], dyn);
			case KLambda:
				var decodedCaptures:Array<TypedCapture> = [];
				var captures = this.captures;
				if (aux >= 0 && captures != null) {
					var cStart = intPool[aux], cCount = intPool[aux + 1];
					for (i in 0...cCount) {
						var cap = captures[cStart + i];
						var source = switch cap.sourceKind {
							case TypedBodyCapture.SRC_LOCAL: CaptureLocal(scratchLocals[cap.sourceArg0]);
							case TypedBodyCapture.SRC_RECEIVER: CaptureReceiver;
							case TypedBodyCapture.SRC_CELL_LOCAL: CaptureCellLocal(scratchLocals[cap.sourceArg0],
								scratchStrings[cap.sourceArg1]);
							case TypedBodyCapture.SRC_ENV_FIELD: CaptureEnvironmentField(scratchStrings[cap.sourceArg0]);
							case TypedBodyCapture.SRC_CELL_ENV_FIELD:
								CaptureCellEnvironmentField(scratchStrings[cap.sourceArg0],
									scratchStrings[cap.sourceArg1]);
							default: CaptureExpression(decodeExpr(cap.sourceArg0));
						};
						decodedCaptures.push({
							field: scratchStrings[cap.field],
							local: scratchLocals[cap.local],
							type: scratchTypes[cap.type],
							storageType: scratchTypes[cap.storageType],
							source: source
						});
					}
				}
				TLambda(scratchStrings[a0], a1 < 0 ? null : scratchStrings[a1], decodedCaptures);
			case KAdd: TAdd(decodeExpr(a0), decodeExpr(a1));
			case KSub: TSub(decodeExpr(a0), decodeExpr(a1));
			case KMul: TMul(decodeExpr(a0), decodeExpr(a1));
			case KDiv: TDiv(decodeExpr(a0), decodeExpr(a1));
			case KMod: TMod(decodeExpr(a0), decodeExpr(a1));
			case KBitAnd: TBitAnd(decodeExpr(a0), decodeExpr(a1));
			case KBitXor: TBitXor(decodeExpr(a0), decodeExpr(a1));
			case KBitOr: TBitOr(decodeExpr(a0), decodeExpr(a1));
			case KShiftLeft: TShiftLeft(decodeExpr(a0), decodeExpr(a1));
			case KShiftRight: TShiftRight(decodeExpr(a0), decodeExpr(a1));
			case KUnsignedShiftRight: TUnsignedShiftRight(decodeExpr(a0), decodeExpr(a1));
			case KNegate: TNegate(decodeExpr(a0));
			case KLess: TLess(decodeExpr(a0), decodeExpr(a1));
			case KLessEqual: TLessEqual(decodeExpr(a0), decodeExpr(a1));
			case KEqual: TEqual(decodeExpr(a0), decodeExpr(a1));
			case KNot: TNot(decodeExpr(a0));
			case KAnd: TAnd(decodeExpr(a0), decodeExpr(a1));
			case KOr: TOr(decodeExpr(a0), decodeExpr(a1));
			case KConditional: TConditional(decodeExpr(a0), decodeExpr(a1), decodeExpr(aux));
			case KBlockExpression: TBlockExpression(decodeBuilderStmts(a0, a1), decodeExpr(aux));
			case KThrowExpression: TThrowExpression(decodeExpr(a0));
			case KBreakExpression: TBreakExpression;
			case KContinueExpression: TContinueExpression;
			case KNoReturn: TNoReturn(decodeExpr(a0));
			case KCast: TCast(decodeExpr(a0));
			case KAbiCast: TAbiCast(decodeExpr(a0));
			case KParameterConversion:
				var conv = switch a1 {
					case 0: ParameterConversionKind.Coerce;
					case 1: ParameterConversionKind.Boundary;
					case 2: ParameterConversionKind.Cast;
					default: ParameterConversionKind.Bind;
				};
				TParameterConversion(decodeExpr(a0), conv);
			case KParameterOperation:
				if (paramOps == null)
					throw new InternalError("Missing paramOps in TypedBodyBuilder");
				TParameterOperation(paramOps[a0], decodeBuilderExprs(a1, aux));
			case KSwitchExpression:
				var decodedCases:Array<TypedSwitchExpressionCase> = [];
				var switchExprCases = this.switchExprCases;
				if (aux >= 0 && switchExprCases != null) {
					var cStart = intPool[aux], cCount = intPool[aux + 1];
					for (i in 0...cCount) {
						var sc = switchExprCases[cStart + i];
						decodedCases.push({
							arms: decodeBuilderSwitchArms(sc.armsStart, sc.armsCount),
							result: decodeExpr(sc.resultExpr)
						});
					}
				}
				TSwitchExpression(decodeExpr(a0), decodedCases, a1 == TypedExprId.NONE ? null : decodeExpr(a1));
			case KObjectLiteral:
				var fields:Array<TypedObjectField> = [];
				if (aux >= 0) {
					var fStart = intPool[aux], fCount = intPool[aux + 1];
					for (i in 0...fCount) {
						var p = fStart + i * 2;
						fields.push({name: scratchStrings[intPool[p]], value: decodeExpr(intPool[p + 1])});
					}
				}
				TObjectLiteral(scratchStrings[a0], fields, a1 != 0);
			case KArrayLiteral: TArrayLiteral(decodeBuilderExprs(a0, a1));
			case KTuple: TTuple(decodeBuilderExprs(a0, a1));
			case KMapLiteral:
				var entries:Array<TypedMapEntry> = [];
				for (i in 0...a1) {
					var p = a0 + i * 2;
					entries.push({key: decodeExpr(intPool[p]), value: decodeExpr(intPool[p + 1])});
				}
				TMapLiteral(entries);
			case KArrayComprehension:
				var kLocal = intPool[aux], vLocal = intPool[aux + 1];
				var condId:TypedExprId = intPool[aux + 2];
				TArrayComprehension(kLocal < 0 ? null : scratchLocals[kLocal],
					vLocal < 0 ? null : scratchLocals[vLocal],
					decodeExpr(a0), condId == TypedExprId.NONE ? null : decodeExpr(condId), decodeExpr(a1),
					intPool[aux + 3] != 0);
			case KMapComprehension:
				var kLocal = intPool[aux], vLocal = intPool[aux + 1];
				var condId:TypedExprId = intPool[aux + 2], valId:TypedExprId = intPool[aux + 3];
				TMapComprehension(kLocal < 0 ? null : scratchLocals[kLocal], vLocal < 0 ? null : scratchLocals[vLocal],
					decodeExpr(a0), condId == TypedExprId.NONE ? null : decodeExpr(condId), decodeExpr(a1),
					decodeExpr(valId));
			case KRange: TRange(decodeExpr(a0), decodeExpr(a1));
			case KCall: TCall(scratchStrings[a0], decodeBuilderExprs(a1, aux));
			case KCNativeCall: TCNativeCall(scratchStrings[a0], decodeBuilderExprs(a1, aux));
			case KCollectionCall:
				var args = aux < 0 ? [] : decodeBuilderExprs(intPool[aux], intPool[aux + 1]);
				TCollectionCall(decodeExpr(a0), scratchStrings[a1], args);
			case KClosureCall: TClosureCall(decodeExpr(a0), decodeBuilderExprs(a1, aux));
			case KToInterface: TToInterface(decodeExpr(a0), scratchStrings[a1]);
			case KNew:
				var args = aux < 0 ? [] : decodeBuilderExprs(intPool[aux], intPool[aux + 1]);
				TNew(scratchStrings[a0], args, a1 != 0);
			case KNewArray: TNewArray(scratchTypes[a0], decodeExpr(a1));
			case KNewMap: TNewMap(scratchTypes[a0], scratchTypes[a1]);
			case KField: TField(decodeExpr(a0), scratchStrings[a1]);
			case KMethodCall:
				var args = aux < 0 ? [] : decodeBuilderExprs(intPool[aux], intPool[aux + 1]);
				TMethodCall(decodeExpr(a0), scratchStrings[a1], args);
			case KSuperCall: TSuperCall(scratchStrings[a0], decodeBuilderExprs(a1, aux));
			case KIndex: TIndex(decodeExpr(a0), decodeExpr(a1));
			case KPostfixLocal: TPostfixLocal(scratchLocals[a0], a1);
			case KPostfixCaptured: TPostfixCaptured(scratchStrings[a0], a1);
			case KPostfixStaticField: TPostfixStaticField(scratchStrings[a0], scratchStrings[a1], aux);
			case KPostfixField: TPostfixField(decodeExpr(a0), scratchStrings[a1], aux);
			case KPostfixIndex: TPostfixIndex(decodeExpr(a0), decodeExpr(a1), aux);
			case KMapGet: TMapGet(decodeExpr(a0), decodeExpr(a1));
			case KArrayLength: TArrayLength(decodeExpr(a0));
			case KStringLength: TStringLength(decodeExpr(a0));
			case KStringIndexOf: TStringIndexOf(decodeExpr(a0), decodeExpr(a1));
			case KStringCharAt: TStringCharAt(decodeExpr(a0), decodeExpr(a1));
			case KStringCharCodeAt: TStringCharCodeAt(decodeExpr(a0), decodeExpr(a1));
			case KStringFromCharCode: TStringFromCharCode(decodeExpr(a0));
			case KStringSubstring:
				TStringSubstring(decodeExpr(a0), decodeExpr(a1), aux == TypedExprId.NONE ? null : decodeExpr(aux));
			case KArrayPush: TArrayPush(decodeExpr(a0), decodeExpr(a1));
			case KArrayUnshift: TArrayUnshift(decodeExpr(a0), decodeExpr(a1));
			case KArrayPop: TArrayPop(decodeExpr(a0));
			case KArraySort: TArraySort(decodeExpr(a0), decodeExpr(a1));
			case KEnumDynamicBox: TEnumDynamicBox(decodeExpr(a0), scratchTypes[a1]);
			case KEnumDynamicView: TEnumDynamicView(decodeExpr(a0), scratchTypes[a1]);
			default:
				throw new InternalError('Unknown TypedBodyBuilder expression kind ${exprKindAt(id)}');
		};
	}

	public var exprCount(get, never):Int;

	inline function get_exprCount():Int
		return exprKind.length;

	public inline function catchesTable():Null<Array<TypedBodyCatch>>
		return catches;

	public inline function switchCasesTable():Null<Array<TypedBodySwitchCase>>
		return switchCases;

	public inline function switchArmsTable():Null<Array<TypedBodySwitchArm>>
		return switchArms;

	public function decodeSwitchCasesForExhaustive(start:Int, count:Int):Array<TypedSwitchCase> {
		var out:Array<TypedSwitchCase> = [];
		var caseTable = switchCases;
		var armTable = switchArms;
		if (caseTable == null || armTable == null)
			return out;
		for (i in 0...count) {
			var sc = caseTable[start + i];
			var arms:Array<TypedSwitchArm> = [];
			for (j in 0...sc.armsCount) {
				var a = armTable[sc.armsStart + j];
				var valSpan = new SourceSpan(scratchFiles[a.spanFile], a.spanStart, a.spanEnd);
				var valExpr = decodeSimpleExpr(a.valueExpr, valSpan);
				var guardExpr = a.guardExpr == TypedExprId.NONE ? null : decodeSimpleExpr(a.guardExpr, valSpan);
				var preds:Array<TypedSwitchPredicate> = [];
				for (p in a.predicates)
					preds.push({
						value: p.valueExpr == TypedExprId.NONE ? null : decodeSimpleExpr(p.valueExpr, valSpan),
						arrayLength: p.arrayLength,
						type: scratchTypes[p.type],
						fieldStorageType: scratchTypes[p.fieldStorageType],
						index: p.index,
						path: p.path,
						nestedConstructorIndex: p.nestedConstructorIndex
					});
				arms.push({
					value: valExpr,
					subjectBinding: a.subjectBinding < 0 ? null : scratchLocals[a.subjectBinding],
					arrayPattern: null,
					isCatchAll: a.isCatchAll,
					guard: guardExpr,
					enumName: a.enumName < 0 ? null : scratchStrings[a.enumName],
					constructorIndex: a.constructorIndex,
					bindings: a.bindings,
					predicates: preds,
					span: valSpan
				});
			}
			out.push({arms: arms, statements: []});
		}
		return out;
	}

	function decodeSimpleExpr(id:TypedExprId, fallbackSpan:SourceSpan):TypedExpression {
		var b = id * TypedBody.EXPR_STRIDE;
		var type = scratchTypes[exprInts[b]];
		var packed = exprInts[b + 1];
		var span = new SourceSpan(scratchFiles[exprSpanFiles[id]], unpackSpanStart(packed), unpackSpanEnd(packed));
		var a0 = exprInts[b + 2], a1 = exprInts[b + 3];
		var kind:TypedExpressionKind = switch exprKindAt(id) {
			case KIntLiteral: TIntLiteral(a0);
			case KBoolLiteral: TBoolLiteral(a0 != 0);
			case KStringLiteral: TStringLiteral(scratchStrings[a0]);
			case KNullLiteral: TNullLiteral;
			case KEnumLiteral: TEnumLiteral(scratchStrings[a0], a1);
			default: TVoidLiteral;
		};
		return new TypedExpression(kind, type, span);
	}

	public function encode(statements:Array<TypedStatement>):TypedBody {
		reset();
		var rootCount = statements.length;
		var rootStart = encodeStmts(statements);
		return finishDirect(rootStart, rootCount);
	}

	public function finishForSession(rootStart:Int, rootCount:Int,
			keepsCheckedBodies:Bool):{
				statements:Array<TypedStatement>,
				body:Null<TypedBody>
			} {
		var built = finishDirect(rootStart, rootCount);
		if (keepsCheckedBodies) {
			var decoded = built.decode();
			built.release();
			return {statements: decoded, body: null};
		}
		return {statements: [], body: built};
	}

	public function finishDirect(rootStart:Int, rootCount:Int):TypedBody {
		var eCount = exprKind.length;
		var sCount = stmtKind.length;
		var packedBytes = new IrByteColumn();
		packedBytes.reserve(eCount + sCount);
		packedBytes.appendFrom(exprKind);
		packedBytes.appendFrom(stmtKind);

		var eInts = exprInts.length;
		var sInts = stmtInts.length;
		var pInts = intPool.length;
		var packedInts = new IrColumn();
		packedInts.reserve(eInts + sInts + pInts);
		packedInts.appendFrom(exprInts);
		packedInts.appendFrom(stmtInts);
		packedInts.appendFrom(intPool);

		var spanFiles:Null<IrColumn> = null;
		if (scratchFiles.length > 1) {
			spanFiles = new IrColumn();
			spanFiles.reserve(eCount + sCount);
			spanFiles.appendFrom(exprSpanFiles);
			spanFiles.appendFrom(stmtSpanFiles);
		}

		var longSpansCol:Null<IrColumn> = null;
		if (scratchLongSpans.length > 0)
			longSpansCol = scratchLongSpans.copy();

		var hasCold = extras != null || spanFiles != null || longSpansCol != null || catches != null || captures != null
			|| switchCases != null || switchExprCases != null || switchArms != null || copyLayouts != null
			|| paramOps != null;
		var coldData = hasCold ? new TypedBodyCold(extraExprIds, extras, spanFiles, longSpansCol, catches, captures,
			switchCases, switchExprCases, switchArms, copyLayouts, paramOps) : null;

		var body = new TypedBody(packedBytes, packedInts, eCount, eInts, eInts + sInts, rootStart, rootCount,
			scratchFloats.length == 0 ? EMPTY_FLOATS : scratchFloats.copy(),
			scratchStrings.length == 0 ? EMPTY_STRINGS : scratchStrings.copy(),
			scratchLocals.length == 0 ? EMPTY_LOCALS : scratchLocals.copy(),
			scratchTypes.length == 0 ? EMPTY_TYPES : scratchTypes.copy(),
			scratchFiles.length == 0 ? EMPTY_FILES : scratchFiles.copy(), coldData);

		stmtStack.truncate(0);
		detachPools();
		return body;
	}

	function detachPools():Void {
		// Detach pool references from scratch builder so it holds no pointers after returning.
		scratchFloats.truncate(0);
		scratchStrings.truncate(0);
		scratchLocals.truncate(0);
		localReads.truncate(0);
		scratchTypes.truncate(0);
		scratchFiles.truncate(0);
		if (hasClassTypeMap) {
			classTypeMap.clear();
			hasClassTypeMap = false;
		}
		if (hasStringMap) {
			stringMap.clear();
			hasStringMap = false;
		}
		extraExprIds = null;
		extras = null;
		catches = null;
		captures = null;
		switchCases = null;
		switchExprCases = null;
		switchArms = null;
		copyLayouts = null;
		paramOps = null;
		borrowedSource = null;
	}

	function reset():Void {
		exprKind.truncate(0);
		exprInts.truncate(0);
		exprSpanFiles.truncate(0);
		stmtKind.truncate(0);
		stmtInts.truncate(0);
		stmtSpanFiles.truncate(0);
		intPool.truncate(0);
		scratchLongSpans.truncate(0);

		scratchFloats.truncate(0);
		scratchStrings.truncate(0);
		scratchLocals.truncate(0);
		localReads.truncate(0);
		scratchTypes.truncate(0);
		scratchFiles.truncate(0);
		if (hasClassTypeMap) {
			classTypeMap.clear();
			hasClassTypeMap = false;
		}
		if (hasStringMap) {
			stringMap.clear();
			hasStringMap = false;
		}
		for (i in 0...SCALAR_TYPE_SLOTS)
			scalarTypeIds[i] = -1;
		extraExprIds = null;
		extras = null;
		catches = null;
		captures = null;
		switchCases = null;
		switchExprCases = null;
		switchArms = null;
		copyLayouts = null;
		paramOps = null;
		borrowedSource = null;
	}

	function internFloat(value:Float):Int {
		if (!Math.isNaN(value) && value != 0.0) {
			var len = scratchFloats.length;
			for (i in 0...len)
				if (scratchFloats[i] == value)
					return i;
		}
		var id = scratchFloats.length;
		scratchFloats.push(value);
		return id;
	}

	function internString(value:String):Int {
		if (hasStringMap) {
			var existing = stringMap.get(value);
			if (existing != null)
				return existing;
			var id = scratchStrings.length;
			scratchStrings.push(value);
			stringMap.set(value, id);
			return id;
		}
		var len = scratchStrings.length;
		for (i in 0...len)
			if (scratchStrings[i] == value)
				return i;
		var id = len;
		scratchStrings.push(value);
		if (len >= 24) {
			for (i in 0...scratchStrings.length)
				stringMap.set(scratchStrings[i], i);
			hasStringMap = true;
		}
		return id;
	}

	function internLocal(local:TypedLocal):Int {
		var len = scratchLocals.length;
		if (len > 0 && scratchLocals[len - 1] == local)
			return len - 1;
		for (i in 0...len)
			if (scratchLocals[i] == local)
				return i;
		var id = len;
		scratchLocals.push(local);
		return id;
	}

	static inline function nominalTypeKey(type:CompilerType):Int
		return switch type {
			case TInstance(kind, declId, args) if (args.length == 0):
				(declId.index << 4) | CompilerTypes.nominalOrdinal(kind);
			case TNullable(TInstance(kind, declId, args)) if (args.length == 0):
				(declId.index << 4) | 4 | CompilerTypes.nominalOrdinal(kind);
			case TArray(TInstance(kind, declId, args)) if (args.length == 0):
				(declId.index << 4) | 8 | CompilerTypes.nominalOrdinal(kind);
			case TAbstract(declId, args, _) if (args.length == 0):
				(declId.index << 4) | 12;
			case TNullable(TAbstract(declId, args, _)) if (args.length == 0):
				(declId.index << 4) | 13;
			case TArray(TAbstract(declId, args, _)) if (args.length == 0):
				(declId.index << 4) | 14;
			default: -1;
		};

	function internType(type:CompilerType):Int {
		var slot = switch type {
			case TInt: 0;
			case TFloat: 1;
			case TBool: 2;
			case TString: 3;
			case TVoid: 4;
			case TDynamic: 5;
			case TNull: 6;
			case TInt64: 7;
			case TBytes: 8;
			case TNullable(TInt): 9;
			case TNullable(TFloat): 10;
			case TNullable(TBool): 11;
			case TNullable(TString): 12;
			case TNullable(TDynamic): 13;
			case TArray(TInt): 14;
			case TArray(TFloat): 15;
			case TArray(TBool): 16;
			case TArray(TString): 17;
			case TArray(TDynamic): 18;
			default: -1;
		};
		if (slot >= 0) {
			var existing = scalarTypeIds[slot];
			if (existing >= 0)
				return existing;
			var id = scratchTypes.length;
			scratchTypes.push(CompilerTypes.canonical(type));
			scalarTypeIds[slot] = id;
			return id;
		}
		var key = nominalTypeKey(type);
		if (key >= 0) {
			if (hasClassTypeMap) {
				var existing = classTypeMap.get(key);
				if (existing != null)
					return existing;
				var id = scratchTypes.length;
				scratchTypes.push(CompilerTypes.canonical(type));
				classTypeMap.set(key, id);
				return id;
			}
			var len = scratchTypes.length;
			for (i in 0...len)
				if (nominalTypeKey(scratchTypes[i]) == key)
					return i;
			var id = len;
			scratchTypes.push(CompilerTypes.canonical(type));
			if (len >= 24) {
				for (i in 0...scratchTypes.length) {
					var existingKey = nominalTypeKey(scratchTypes[i]);
					if (existingKey >= 0)
						classTypeMap.set(existingKey, i);
				}
				hasClassTypeMap = true;
			}
			return id;
		}
		var id = scratchTypes.length;
		scratchTypes.push(CompilerTypes.canonical(type));
		return id;
	}

	inline function internFile(file:SourceFile):Int {
		var len = scratchFiles.length;
		if (len > 0 && scratchFiles[0] == file)
			return 0;
		return internFileSlow(file);
	}

	function internFileSlow(file:SourceFile):Int {
		var len = scratchFiles.length;
		for (i in 1...len)
			if (scratchFiles[i] == file)
				return i;
		var id = len;
		scratchFiles.push(file);
		return id;
	}

	function pushPool2(a:Int, b:Int):Int {
		var start = intPool.length;
		intPool.push(a);
		intPool.push(b);
		return start;
	}

	function pushPool4(a:Int, b:Int, c:Int, d:Int):Int {
		var start = intPool.length;
		intPool.push4(a, b, c, d);
		return start;
	}

	function encodeStmts(list:Array<TypedStatement>):Int {
		var count = list.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = encodeStmt(list[i]);
		return start;
	}

	function encodeExprs(list:Array<TypedExpression>):Int {
		var count = list.length;
		if (count == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + count);
		for (i in 0...count)
			intPool[start + i] = encodeExpr(list[i]);
		return start;
	}

	function emitStmt(kind:TypedStmtKind, span:SourceSpan, arg0:Int, arg1:Int, arg2:Int):TypedStmtId {
		var id = stmtKind.length;
		stmtKind.push(kind);
		stmtSpanFiles.push(internFile(span.file));
		stmtInts.push4(packSpan(span.start, span.end), arg0, arg1, arg2);
		return id;
	}

	public function emitDeclare(local:TypedLocal, type:CompilerType, span:SourceSpan):TypedStmtId
		return emitStmt(SDeclare, span, internLocal(local), internType(type), 0);

	public function emitVar(local:TypedLocal, init:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SVar, span, internLocal(local), encodeExpr(init), 0);

	public function emitAssign(local:TypedLocal, value:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SAssign, span, internLocal(local), encodeExpr(value), 0);

	public function emitCapturedAssign(name:String, value:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SCapturedAssign, span, internString(name), encodeExpr(value), 0);

	public function emitFieldAssign(object:TypedExpression, name:String, value:TypedExpression,
			span:SourceSpan):TypedStmtId
		return emitStmt(SFieldAssign, span, encodeExpr(object), internString(name), encodeExpr(value));

	public function emitStaticFieldAssign(name:String, field:String, value:TypedExpression,
			span:SourceSpan):TypedStmtId
		return emitStmt(SStaticFieldAssign, span, internString(name), internString(field), encodeExpr(value));

	public function emitIndexAssign(array:TypedExpression, index:TypedExpression, value:TypedExpression,
			span:SourceSpan):TypedStmtId
		return emitStmt(SIndexAssign, span, encodeExpr(array), encodeExpr(index), encodeExpr(value));

	public function emitMapAssign(map:TypedExpression, key:TypedExpression, value:TypedExpression,
			span:SourceSpan):TypedStmtId
		return emitStmt(SMapAssign, span, encodeExpr(map), encodeExpr(key), encodeExpr(value));

	function emitReturn(expr:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SReturn, span, encodeExpr(expr), 0, 0);

	public function emitReturnVoid(span:SourceSpan):TypedStmtId
		return emitStmt(SReturnVoid, span, 0, 0, 0);

	public function emitThrow(expr:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SThrow, span, encodeExpr(expr), 0, 0);

	public function emitDefer(bodyStart:Int, bodyCount:Int, span:SourceSpan, scopedDisposal:Bool):TypedStmtId
		return emitStmt(SDefer, span, bodyStart, bodyCount, scopedDisposal ? 1 : 0);

	public function makeCatch(local:TypedLocal, type:CompilerType, subject:compiler.types.TypedAst.TypedCatchSubject,
			stmtsStart:Int, stmtsCount:Int, span:SourceSpan):TypedBodyCatch
		return new TypedBodyCatch(internLocal(local), internType(type), subject, stmtsStart, stmtsCount,
			internFile(span.file), span.start, span.end);

	public function emitTry(tryStart:Int, tryCount:Int, built:Array<TypedBodyCatch>, span:SourceSpan):TypedStmtId {
		var catchTable = catches;
		if (catchTable == null)
			catches = catchTable = [];
		var cStart = catchTable.length;
		for (item in built)
			catchTable.push(item);
		var meta = pushPool2(cStart, built.length);
		return emitStmt(STry, span, tryStart, tryCount, meta);
	}

	function emitIf(cond:TypedExpression, thenStart:Int, thenCount:Int, elseStart:Int, elseCount:Int,
			span:SourceSpan):TypedStmtId {
		var condId = encodeExpr(cond);
		var meta = pushPool4(thenStart, thenCount, elseStart, elseCount);
		return emitStmt(SIf, span, condId, meta, 0);
	}

	public function emitWhile(cond:TypedExpression, bodyStart:Int, bodyCount:Int, span:SourceSpan):TypedStmtId {
		var condId = encodeExpr(cond);
		return emitStmt(SWhile, span, condId, bodyStart, bodyCount);
	}

	function emitDoWhile(bodyStart:Int, bodyCount:Int, cond:TypedExpression, span:SourceSpan):TypedStmtId {
		var condId = encodeExpr(cond);
		return emitStmt(SDoWhile, span, condId, bodyStart, bodyCount);
	}

	public function emitForIn(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, iterable:TypedExpression,
			bodyStart:Int, bodyCount:Int, span:SourceSpan):TypedStmtId {
		var iterId = encodeExpr(iterable);
		var kId = keyLocal == null ? -1 : internLocal(keyLocal);
		var vId = valueLocal == null ? -1 : internLocal(valueLocal);
		var meta = pushPool4(kId, vId, bodyStart, bodyCount);
		return emitStmt(SForIn, span, iterId, meta, 0);
	}

	public function emitBreak(span:SourceSpan):TypedStmtId
		return emitStmt(SBreak, span, 0, 0, 0);

	public function emitContinue(span:SourceSpan):TypedStmtId
		return emitStmt(SContinue, span, 0, 0, 0);

	public function makeSwitchCase(arms:Array<TypedSwitchArm>, stmtsStart:Int, stmtsCount:Int):TypedBodySwitchCase {
		var armsStart = encodeSwitchArms(arms);
		return new TypedBodySwitchCase(armsStart, arms.length, stmtsStart, stmtsCount);
	}

	public function makeSwitchCaseIds(arms:Array<compiler.types.typing.switches.SwitchTypingRules.SwitchArmId>,
			stmtsStart:Int, stmtsCount:Int):TypedBodySwitchCase {
		var armsStart = encodeSwitchArmIds(arms);
		return new TypedBodySwitchCase(armsStart, arms.length, stmtsStart, stmtsCount);
	}

	public function makeValueSwitchCase(valueId:TypedExprId, stmtsStart:Int, stmtsCount:Int,
			span:SourceSpan):TypedBodySwitchCase {
		var armTable = switchArms;
		if (armTable == null)
			switchArms = armTable = [];
		var start = armTable.length;
		armTable.push(new TypedBodySwitchArm(valueId, -1, null, false, TypedExprId.NONE, -1, -1, EMPTY_BINDINGS,
			EMPTY_PREDICATES, internFile(span.file), span.start, span.end));
		return new TypedBodySwitchCase(start, 1, stmtsStart, stmtsCount);
	}

	public function emitSwitch(subject:TypedExpression, builtCases:Array<TypedBodySwitchCase>, defStart:Int,
			defCount:Int, hasDefault:Bool, span:SourceSpan):TypedStmtId
		return emitSwitchId(encodeExpr(subject), builtCases, defStart, defCount, hasDefault, span);

	public function emitSwitchId(subjId:TypedExprId, builtCases:Array<TypedBodySwitchCase>, defStart:Int,
			defCount:Int, hasDefault:Bool, span:SourceSpan):TypedStmtId {
		var caseTable = switchCases;
		if (caseTable == null)
			switchCases = caseTable = [];
		var cStart = caseTable.length;
		for (item in builtCases)
			caseTable.push(item);
		var meta = pushPool4(cStart, builtCases.length, defStart, defCount);
		return emitStmt(SSwitch, span, subjId, meta, hasDefault ? 1 : 0);
	}

	public function emitIncrement(local:TypedLocal, valueType:CompilerType, delta:Int, span:SourceSpan):TypedStmtId
		return emitStmt(SIncrement, span, internLocal(local), internType(valueType), delta);

	public function emitCapturedIncrement(name:String, valueType:CompilerType, delta:Int, span:SourceSpan):TypedStmtId
		return emitStmt(SCapturedIncrement, span, internString(name), internType(valueType), delta);

	public function emitExpressionStmt(expr:TypedExpression, span:SourceSpan):TypedStmtId
		return emitStmt(SExpression, span, encodeExpr(expr), 0, 0);

	public inline function emitVarId(local:TypedLocal, initId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SVar, span, internLocal(local), initId, 0);

	public inline function emitAssignId(local:TypedLocal, valueId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SAssign, span, internLocal(local), valueId, 0);

	public inline function emitCapturedAssignId(name:String, valueId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SCapturedAssign, span, internString(name), valueId, 0);

	public inline function emitFieldAssignId(objectId:TypedExprId, name:String, valueId:TypedExprId,
			span:SourceSpan):TypedStmtId
		return emitStmt(SFieldAssign, span, objectId, internString(name), valueId);

	public inline function emitStaticFieldAssignId(name:String, field:String, valueId:TypedExprId,
			span:SourceSpan):TypedStmtId
		return emitStmt(SStaticFieldAssign, span, internString(name), internString(field), valueId);

	public inline function emitIndexAssignId(arrayId:TypedExprId, indexId:TypedExprId, valueId:TypedExprId,
			span:SourceSpan):TypedStmtId
		return emitStmt(SIndexAssign, span, arrayId, indexId, valueId);

	public inline function emitMapAssignId(mapId:TypedExprId, keyId:TypedExprId, valueId:TypedExprId,
			span:SourceSpan):TypedStmtId
		return emitStmt(SMapAssign, span, mapId, keyId, valueId);

	public inline function emitReturnId(exprId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SReturn, span, exprId, 0, 0);

	public inline function emitThrowId(exprId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SThrow, span, exprId, 0, 0);

	public function emitIfId(condId:TypedExprId, thenStart:Int, thenCount:Int, elseStart:Int, elseCount:Int,
			span:SourceSpan):TypedStmtId {
		var meta = pushPool4(thenStart, thenCount, elseStart, elseCount);
		return emitStmt(SIf, span, condId, meta, 0);
	}

	public function emitIfSingle(condId:TypedExprId, thenStmt:TypedStmtId, span:SourceSpan):TypedStmtId {
		var start = intPool.length;
		intPool.push(thenStmt);
		return emitIfId(condId, start, 1, 0, 0, span);
	}

	public function commitStmtIds(ids:Array<TypedStmtId>):Int {
		if (ids.length == 0)
			return 0;
		var start = intPool.length;
		intPool.resize(start + ids.length);
		for (i in 0...ids.length)
			intPool[start + i] = ids[i];
		return start;
	}

	public inline function emitWhileId(condId:TypedExprId, bodyStart:Int, bodyCount:Int, span:SourceSpan):TypedStmtId
		return emitStmt(SWhile, span, condId, bodyStart, bodyCount);

	public inline function emitDoWhileId(bodyStart:Int, bodyCount:Int, condId:TypedExprId,
			span:SourceSpan):TypedStmtId
		return emitStmt(SDoWhile, span, condId, bodyStart, bodyCount);

	public function emitForInId(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, iterId:TypedExprId,
			bodyStart:Int, bodyCount:Int, span:SourceSpan):TypedStmtId {
		var kId = keyLocal == null ? -1 : internLocal(keyLocal);
		var vId = valueLocal == null ? -1 : internLocal(valueLocal);
		var meta = pushPool4(kId, vId, bodyStart, bodyCount);
		return emitStmt(SForIn, span, iterId, meta, 0);
	}

	public inline function emitExpressionStmtId(exprId:TypedExprId, span:SourceSpan):TypedStmtId
		return emitStmt(SExpression, span, exprId, 0, 0);

	public function emitExprDirect(kind:TypedExprKind, type:CompilerType, span:SourceSpan, arg0:Int, arg1:Int,
			aux:Int, stable:Bool = false):TypedExprId {
		var id = exprKind.length;
		exprKind.push(stable ? (cast kind:Int) | TypedBody.STABLE_FLOW_BIT : (cast kind:Int));
		exprSpanFiles.push(internFile(span.file));
		exprInts.push5(internType(type), packSpan(span.start, span.end), arg0, arg1, aux);
		return id;
	}

	/** Copies expression `id` with a new `type` (dropping flow stability and extras, matching `new TypedExpression(e.expression, type, e.span)`). */
	public function cloneExprWithType(id:TypedExprId, type:CompilerType):TypedExprId {
		var newId = exprKind.length;
		exprKind.push(exprKind[id] & 0x7F);
		exprSpanFiles.push(exprSpanFiles[id]);
		var base = id * 5;
		exprInts.push5(internType(type), exprInts[base + 1], exprInts[base + 2], exprInts[base + 3],
			exprInts[base + 4]);
		return newId;
	}

	public inline function emitIntLiteral(value:Int, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KIntLiteral, type, span, value, 0, 0);

	public inline function emitInt64Literal(high:Int, low:Int, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KInt64Literal, type, span, high, low, 0);

	public inline function emitFloatLiteral(value:Float, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KFloatLiteral, type, span, internFloat(value), 0, 0);

	public inline function emitStringLiteral(value:String, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KStringLiteral, type, span, internString(value), 0, 0);

	public inline function emitBoolLiteral(value:Bool, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KBoolLiteral, type, span, value ? 1 : 0, 0, 0);

	public inline function emitNullLiteral(type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KNullLiteral, type, span, 0, 0, 0);

	public inline function emitVoidLiteral(type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KVoidLiteral, type, span, 0, 0, 0);

	public inline function emitUnreachable(type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KUnreachable, type, span, 0, 0, 0);

	public inline function emitLocal(local:TypedLocal, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KLocal, type, span, internLocal(local), 0, 0, stable);

	public inline function emitCaptured(name:String, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KCaptured, type, span, internString(name), 0, 0, stable);

	public inline function emitClassRef(name:String, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KClassRef, type, span, internString(name), 0, 0);

	public inline function emitStaticField(owner:String, field:String, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KStaticField, type, span, internString(owner), internString(field), 0, stable);

	public inline function emitFunctionRef(name:String, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KFunctionRef, type, span, internString(name), 0, 0);

	public inline function emitMethodRef(objId:TypedExprId, name:String, type:CompilerType, span:SourceSpan,
			dynCode:Int = 0):TypedExprId
		return emitExprDirect(KMethodRef, type, span, objId, internString(name), dynCode);

	/** Attaches extra metadata (map key source, storage type, semantic reference, or parameter source) to the most recently emitted expression `id`. */
	public function attachExprExtra(id:TypedExprId, mapKeyId:TypedExprId = -1, storage:Null<CompilerType> = null,
			semRef:Null<String> = null, paramSrc:Null<TypedParameterSource> = null):Void {
		if (mapKeyId == TypedExprId.NONE && storage == null && semRef == null && paramSrc == null)
			return;
		var storageId = storage == null ? -1 : internType(storage);
		var semRefId = semRef == null ? -1 : internString(semRef);
		var stable = (exprKind[id] & TypedBody.STABLE_FLOW_BIT) != 0;
		var extraTable = extras;
		var idTable = extraExprIds;
		var resolvedExtras:Array<TypedBodyExtra>;
		var resolvedIds:Array<Int>;
		if (extraTable == null || idTable == null) {
			resolvedExtras = [];
			resolvedIds = [];
			extras = resolvedExtras;
			extraExprIds = resolvedIds;
		} else {
			resolvedExtras = extraTable;
			resolvedIds = idTable;
		}
		resolvedIds.push(id);
		resolvedExtras.push(new TypedBodyExtra(stable, mapKeyId, storageId, semRefId, paramSrc));
	}

	public inline function emitField(objId:TypedExprId, name:String, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KField, type, span, objId, internString(name), 0, stable);

	public inline function emitEnumLiteral(name:String, index:Int, type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KEnumLiteral, type, span, internString(name), index, 0);

	public function emitEnumConstructIds(name:String, index:Int, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var meta = argsCount == 0 ? -1 : pushPool2(argsStart, argsCount);
		return emitExprDirect(KEnumConstruct, type, span, internString(name), index, meta);
	}

	public function emitCollectionCallIds(recvId:TypedExprId, op:String, argsStart:Int, argsCount:Int,
			type:CompilerType, span:SourceSpan):TypedExprId {
		var meta = argsCount == 0 ? -1 : pushPool2(argsStart, argsCount);
		return emitExprDirect(KCollectionCall, type, span, recvId, internString(op), meta);
	}

	public inline function emitArrayLength(arrId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KArrayLength, TInt, span, arrId, 0, 0);

	public inline function emitStringLength(strId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KStringLength, TInt, span, strId, 0, 0);

	public inline function emitStringFromCharCodeId(codeId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KStringFromCharCode, TString, span, codeId, 0, 0);

	public function emitRuntimeDataAddress(bytes:Array<Int>, span:SourceSpan):TypedExprId {
		var start = intPool.length;
		for (b in bytes)
			intPool.push(b);
		return emitExprDirect(KRuntimeDataAddress, TInt, span, start, bytes.length, 0);
	}

	public inline function emitBinary(kind:TypedExprKind, leftId:TypedExprId, rightId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(kind, type, span, leftId, rightId, 0);

	public inline function emitUnary(kind:TypedExprKind, valId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(kind, type, span, valId, 0, 0);

	public inline function emitConditional(condId:TypedExprId, thenId:TypedExprId, elseId:TypedExprId,
			type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KConditional, type, span, condId, thenId, elseId);

	public inline function emitBlockExpr(stmtsStart:Int, stmtsCount:Int, resultId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KBlockExpression, type, span, stmtsStart, stmtsCount, resultId);

	/** The block of the statements pushed since `stmtMark` (`markStmts`), whose value is `resultId`. */
	public function emitBlockSince(stmtMark:Int, resultId:TypedExprId, type:CompilerType, span:SourceSpan):TypedExprId {
		var count = stmtStack.length - stmtMark;
		return emitBlockExpr(commitStmts(stmtMark), count, resultId, type, span);
	}

	/** `ids` committed as a list in the pool, for an `emit*Ids` call: the list's start. */
	public function commitExprIds(ids:Array<TypedExprId>):Int {
		if (ids.length == 0)
			return 0;
		var mark = markExprs();
		for (id in ids)
			pushExpr(id);
		return commitExprs(mark);
	}

	public inline function emitCallIds(name:String, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KCall, type, span, internString(name), argsStart, argsCount);

	public function emitCall1(name:String, arg0:TypedExprId, type:CompilerType, span:SourceSpan):TypedExprId {
		var start = intPool.length;
		intPool.push(arg0);
		return emitCallIds(name, start, 1, type, span);
	}

	public function emitCall2(name:String, arg0:TypedExprId, arg1:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var start = pushPool2(arg0, arg1);
		return emitCallIds(name, start, 2, type, span);
	}

	public inline function emitCNativeCallIds(name:String, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KCNativeCall, type, span, internString(name), argsStart, argsCount);

	public function emitMethodCallIds(objId:TypedExprId, name:String, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var meta = argsCount == 0 ? -1 : pushPool2(argsStart, argsCount);
		return emitExprDirect(KMethodCall, type, span, objId, internString(name), meta);
	}

	public function emitMethodCall1(objId:TypedExprId, name:String, arg0:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var start = intPool.length;
		intPool.push(arg0);
		return emitMethodCallIds(objId, name, start, 1, type, span);
	}

	public function emitMethodCall2(objId:TypedExprId, name:String, arg0:TypedExprId, arg1:TypedExprId,
			type:CompilerType, span:SourceSpan):TypedExprId {
		var start = pushPool2(arg0, arg1);
		return emitMethodCallIds(objId, name, start, 2, type, span);
	}

	public inline function emitClosureCallIds(calleeId:TypedExprId, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KClosureCall, type, span, calleeId, argsStart, argsCount);

	public function emitClosureCall1(calleeId:TypedExprId, arg0:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var start = intPool.length;
		intPool.push(arg0);
		return emitClosureCallIds(calleeId, start, 1, type, span);
	}

	public function emitClosureCall2(calleeId:TypedExprId, arg0:TypedExprId, arg1:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var start = pushPool2(arg0, arg1);
		return emitClosureCallIds(calleeId, start, 2, type, span);
	}

	public function emitNewIds(typeName:String, hasConstructor:Bool, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var meta = argsCount == 0 ? -1 : pushPool2(argsStart, argsCount);
		return emitExprDirect(KNew, type, span, internString(typeName), hasConstructor ? 1 : 0, meta);
	}

	public inline function emitIndexIds(arrId:TypedExprId, idxId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KIndex, type, span, arrId, idxId, 0);

	public inline function emitMapGetIds(mapId:TypedExprId, keyId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KMapGet, type, span, mapId, keyId, 0);

	public inline function emitArrayLiteralIds(argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KArrayLiteral, type, span, argsStart, argsCount, 0);

	public inline function emitRangeId(startId:TypedExprId, endId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KRange, type, span, startId, endId, 0);

	public inline function emitMapLiteralIds(pairsStart:Int, pairCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KMapLiteral, type, span, pairsStart, pairCount, 0);

	public inline function emitNewArrayId(element:CompilerType, lengthId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KNewArray, type, span, internType(element), lengthId, 0);

	public inline function emitNewMapId(key:CompilerType, value:CompilerType, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KNewMap, type, span, internType(key), internType(value), 0);

	public inline function emitSuperCallIds(owner:String, argsStart:Int, argsCount:Int, span:SourceSpan):TypedExprId
		return emitExprDirect(KSuperCall, TVoid, span, internString(owner), argsStart, argsCount);

	public inline function emitPostfixLocalId(local:TypedLocal, delta:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KPostfixLocal, type, span, internLocal(local), delta, 0);

	public inline function emitPostfixCapturedId(name:String, delta:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KPostfixCaptured, type, span, internString(name), delta, 0);

	public inline function emitPostfixStaticFieldId(owner:String, name:String, delta:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KPostfixStaticField, type, span, internString(owner), internString(name), delta);

	public inline function emitPostfixFieldId(objectId:TypedExprId, name:String, delta:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KPostfixField, type, span, objectId, internString(name), delta);

	public inline function emitPostfixIndexId(arrayId:TypedExprId, indexId:TypedExprId, delta:Int,
			type:CompilerType, span:SourceSpan):TypedExprId
		return emitExprDirect(KPostfixIndex, type, span, arrayId, indexId, delta);

	public function emitObjectLiteralIds(name:String, fieldNames:Array<String>, fieldValsStart:Int,
			isDynamic:Bool, type:CompilerType, span:SourceSpan):TypedExprId {
		var count = fieldNames.length;
		var meta = -1;
		if (count > 0) {
			var start = intPool.length;
			intPool.resize(start + count * 2);
			for (i in 0...count) {
				intPool[start + i * 2] = internString(fieldNames[i]);
				intPool[start + i * 2 + 1] = intPool[fieldValsStart + i];
			}
			meta = pushPool2(start, count);
		}
		return emitExprDirect(KObjectLiteral, type, span, internString(name), isDynamic ? 1 : 0, meta);
	}

	public function emitTypeTestId(valId:TypedExprId, target:CompilerType, kind:TypeTestKind,
			span:SourceSpan):TypedExprId {
		var code = switch kind {
			case Instance: 0;
			case Exact: 1;
		};
		return emitExprDirect(KTypeTest, TBool, span, valId, internType(target), code);
	}

	public inline function setExprTypeAt(id:TypedExprId, type:CompilerType):Void
		exprInts[id * TypedBody.EXPR_STRIDE] = internType(type);

	public inline function emitCastId(valId:TypedExprId, type:CompilerType, span:SourceSpan,
			nonNull:Bool = false, stable:Bool = false):TypedExprId
		return emitExprDirect(KCast, type, span, valId, nonNull ? 1 : 0, 0, stable);

	public inline function emitAbiCastId(valId:TypedExprId, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KAbiCast, type, span, valId, 0, 0, stable);

	public inline function emitNullableWrapId(valId:TypedExprId, type:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId
		return emitExprDirect(KNullableWrap, type, span, valId, 0, 0, stable);

	public inline function emitToDynamicId(valId:TypedExprId, span:SourceSpan, ?type:CompilerType):TypedExprId
		return emitExprDirect(KToDynamic, type == null ? TDynamic : type, span, valId, 0, 0);

	public inline function emitEnumDynamicBoxId(valId:TypedExprId, enumType:CompilerType, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KEnumDynamicBox, type, span, valId, internType(enumType), 0);

	public inline function emitEnumDynamicViewId(arrayId:TypedExprId, enumType:CompilerType, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KEnumDynamicView, type, span, arrayId, internType(enumType), 0);

	public inline function emitEnumIndexId(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KEnumIndex, TInt, span, valId, 0, 0);

	public inline function emitEnumFieldId(valId:TypedExprId, constructor:Int, field:Int, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KEnumField, type, span, valId, constructor, field);

	function encodeLambdaCaptures(capList:Array<TypedCapture>):Int {
		if (capList.length == 0)
			return -1;
		var built:Array<TypedBodyCapture> = [];
		for (cap in capList) {
			var srcKind = 0, srcArg0 = 0, srcArg1 = 0;
			switch cap.source {
				case CaptureLocal(local):
					srcKind = TypedBodyCapture.SRC_LOCAL;
					srcArg0 = internLocal(local);
				case CaptureReceiver:
					srcKind = TypedBodyCapture.SRC_RECEIVER;
				case CaptureCellLocal(local, cellClass):
					srcKind = TypedBodyCapture.SRC_CELL_LOCAL;
					srcArg0 = internLocal(local);
					srcArg1 = internString(cellClass);
				case CaptureEnvironmentField(fieldName):
					srcKind = TypedBodyCapture.SRC_ENV_FIELD;
					srcArg0 = internString(fieldName);
				case CaptureCellEnvironmentField(fieldName, cellClass):
					srcKind = TypedBodyCapture.SRC_CELL_ENV_FIELD;
					srcArg0 = internString(fieldName);
					srcArg1 = internString(cellClass);
				case CaptureExpression(capExpr):
					srcKind = TypedBodyCapture.SRC_EXPRESSION;
					srcArg0 = encodeExpr(capExpr);
			}
			built.push(new TypedBodyCapture(internString(cap.field), internLocal(cap.local),
				internType(cap.type), internType(cap.storageType), srcKind, srcArg0, srcArg1));
		}
		var capTable = captures;
		if (capTable == null)
			captures = capTable = [];
		var cStart = capTable.length;
		for (item in built)
			capTable.push(item);
		return pushPool2(cStart, built.length);
	}

	public function emitLambda(name:String, environment:Null<String>, capList:Array<TypedCapture>,
			type:CompilerType, span:SourceSpan, stable:Bool = false):TypedExprId {
		var meta = encodeLambdaCaptures(capList);
		return emitExprDirect(KLambda, type, span, internString(name),
			environment == null ? -1 : internString(environment), meta, stable);
	}

	public function emitLambdaCaptureExprId(name:String, environment:String, field:String, local:TypedLocal,
			capType:CompilerType, storageType:CompilerType, capExprId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var capTable = captures;
		if (capTable == null)
			captures = capTable = [];
		var cStart = capTable.length;
		capTable.push(new TypedBodyCapture(internString(field), internLocal(local), internType(capType),
			internType(storageType), TypedBodyCapture.SRC_EXPRESSION, capExprId, 0));
		var meta = pushPool2(cStart, 1);
		return emitExprDirect(KLambda, type, span, internString(name), internString(environment), meta);
	}

	public inline function emitToInterfaceId(valId:TypedExprId, name:String, type:CompilerType,
			span:SourceSpan):TypedExprId
		return emitExprDirect(KToInterface, type, span, valId, internString(name), 0);

	public inline function emitIntToFloatId(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KIntToFloat, TFloat, span, valId, 0, 0);

	public inline function emitIntToInt64Id(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KIntToInt64, TInt64, span, valId, 0, 0);

	public inline function emitFloatToIntId(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KFloatToInt, TInt, span, valId, 0, 0);

	public inline function emitThrowExprId(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KThrowExpression, TNever, span, valId, 0, 0);

	public inline function emitNoReturnId(valId:TypedExprId, span:SourceSpan):TypedExprId
		return emitExprDirect(KNoReturn, TNever, span, valId, 0, 0);

	public inline function emitBreakExprId(span:SourceSpan):TypedExprId
		return emitExprDirect(KBreakExpression, TNever, span, 0, 0, 0);

	public inline function emitContinueExprId(span:SourceSpan):TypedExprId
		return emitExprDirect(KContinueExpression, TNever, span, 0, 0, 0);

	public function emitCopyId(valId:TypedExprId, layout:ValueCopyLayout, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var layouts = copyLayouts;
		if (layouts == null)
			copyLayouts = layouts = [];
		var idx = layouts.length;
		layouts.push(layout);
		return emitExprDirect(KCopy, type, span, valId, idx, 0);
	}

	public function emitParameterConversionId(valId:TypedExprId, conv:ParameterConversionKind, type:CompilerType,
			span:SourceSpan, stable:Bool = false):TypedExprId {
		var kindCode = switch conv {
			case Coerce: 0;
			case Boundary: 1;
			case Cast: 2;
			case Bind: 3;
		};
		return emitExprDirect(KParameterConversion, type, span, valId, kindCode, 0, stable);
	}

	public function emitParameterOperationIds(op:ParameterOperation, argsStart:Int, argsCount:Int, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var ops = paramOps;
		if (ops == null)
			paramOps = ops = [];
		var opId = ops.length;
		ops.push(op);
		return emitExprDirect(KParameterOperation, type, span, opId, argsStart, argsCount);
	}

	public function emitTupleIds(elements:Array<TypedExprId>, span:SourceSpan):TypedExprId {
		var start = commitExprIds(elements);
		return emitExprDirect(KTuple, TVoid, span, start, elements.length, 0);
	}

	public function emitSwitchExprCase(arms:Array<TypedSwitchArm>, resultId:TypedExprId):TypedBodySwitchExprCase {
		var armsStart = encodeSwitchArms(arms);
		return new TypedBodySwitchExprCase(armsStart, arms.length, resultId);
	}

	public function emitSwitchExprCaseIds(arms:Array<compiler.types.typing.switches.SwitchTypingRules.SwitchArmId>,
			resultId:TypedExprId):TypedBodySwitchExprCase {
		var armsStart = encodeSwitchArmIds(arms);
		return new TypedBodySwitchExprCase(armsStart, arms.length, resultId);
	}

	public function emitSwitchExprId(subjId:TypedExprId, builtCases:Array<TypedBodySwitchExprCase>,
			defId:TypedExprId, type:CompilerType, span:SourceSpan):TypedExprId {
		var meta = -1;
		if (builtCases.length > 0) {
			var caseTable = switchExprCases;
			if (caseTable == null)
				switchExprCases = caseTable = [];
			var cStart = caseTable.length;
			for (item in builtCases)
				caseTable.push(item);
			meta = pushPool2(cStart, builtCases.length);
		}
		return emitExprDirect(KSwitchExpression, type, span, subjId, defId, meta);
	}

	public function emitArrayComprehensionId(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>,
			iterId:TypedExprId, condId:TypedExprId, valId:TypedExprId, flattened:Bool, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var kId = keyLocal == null ? -1 : internLocal(keyLocal);
		var vId = valueLocal == null ? -1 : internLocal(valueLocal);
		var meta = pushPool4(kId, vId, condId, flattened ? 1 : 0);
		return emitExprDirect(KArrayComprehension, type, span, iterId, valId, meta);
	}

	public function emitMapComprehensionId(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>,
			iterId:TypedExprId, condId:TypedExprId, keyId:TypedExprId, valId:TypedExprId, type:CompilerType,
			span:SourceSpan):TypedExprId {
		var kId = keyLocal == null ? -1 : internLocal(keyLocal);
		var vId = valueLocal == null ? -1 : internLocal(valueLocal);
		var meta = pushPool4(kId, vId, condId, valId);
		return emitExprDirect(KMapComprehension, type, span, iterId, keyId, meta);
	}

	public function emitMappedSwitchExprId(switchId:TypedExprId, type:CompilerType,
			mapResult:TypedExprId->TypedExprId):TypedExprId {
		var subjId = exprArg0At(switchId);
		var defId = exprArg1At(switchId);
		var aux = exprAuxAt(switchId);
		var meta = -1;
		var caseTable = switchExprCases;
		if (aux >= 0 && caseTable != null) {
			var cStart = intPool[aux], cCount = intPool[aux + 1];
			var built:Array<TypedBodySwitchExprCase> = [];
			for (i in 0...cCount) {
				var sc = caseTable[cStart + i];
				built.push(new TypedBodySwitchExprCase(sc.armsStart, sc.armsCount, mapResult(sc.resultExpr)));
			}
			var newStart = caseTable.length;
			for (item in built)
				caseTable.push(item);
			meta = pushPool2(newStart, built.length);
		}
		var newDef = defId == TypedExprId.NONE ? TypedExprId.NONE : mapResult(defId);
		return emitExprDirect(KSwitchExpression, type, exprSpanAt(switchId), subjId, newDef, meta);
	}

	public function encodeStmt(stmt:TypedStatement):TypedStmtId {
		return switch stmt {
			case TDeclare(local, type, span):
				emitDeclare(local, type, span);
			case TVar(local, init, span):
				emitVar(local, init, span);
			case TAssign(local, value, span):
				emitAssign(local, value, span);
			case TCapturedAssign(name, value, span):
				emitCapturedAssign(name, value, span);
			case TFieldAssign(object, name, value, span):
				emitFieldAssign(object, name, value, span);
			case TStaticFieldAssign(name, field, value, span):
				emitStaticFieldAssign(name, field, value, span);
			case TIndexAssign(array, index, value, span):
				emitIndexAssign(array, index, value, span);
			case TMapAssign(map, key, value, span):
				emitMapAssign(map, key, value, span);
			case TReturn(expr, span):
				emitReturn(expr, span);
			case TReturnVoid(span):
				emitReturnVoid(span);
			case TThrow(expr, span):
				emitThrow(expr, span);
			case TDefer(body, span, scopedDisposal):
				var start = encodeStmts(body);
				emitDefer(start, body.length, span, scopedDisposal);
			case TTry(tryBranch, catchList, span):
				var tryStart = encodeStmts(tryBranch);
				var built:Array<TypedBodyCatch> = [];
				for (c in catchList) {
					var cStmtsStart = encodeStmts(c.statements);
					built.push(makeCatch(c.local, c.type, c.subject, cStmtsStart, c.statements.length, c.span));
				}
				emitTry(tryStart, tryBranch.length, built, span);
			case TIf(cond, thenBranch, elseBranch, span):
				var thenStart = encodeStmts(thenBranch);
				var elseStart = encodeStmts(elseBranch);
				emitIf(cond, thenStart, thenBranch.length, elseStart, elseBranch.length, span);
			case TWhile(cond, body, span):
				var bodyStart = encodeStmts(body);
				emitWhile(cond, bodyStart, body.length, span);
			case TDoWhile(body, cond, span):
				var bodyStart = encodeStmts(body);
				emitDoWhile(bodyStart, body.length, cond, span);
			case TForIn(keyLocal, valueLocal, iterable, body, span):
				var bodyStart = encodeStmts(body);
				emitForIn(keyLocal, valueLocal, iterable, bodyStart, body.length, span);
			case TBreak(span):
				emitBreak(span);
			case TContinue(span):
				emitContinue(span);
			case TSwitch(subject, cases, defaultBranch, hasDefault, span):
				var builtCases:Array<TypedBodySwitchCase> = [];
				for (sc in cases) {
					var stmtsStart = encodeStmts(sc.statements);
					builtCases.push(makeSwitchCase(sc.arms, stmtsStart, sc.statements.length));
				}
				var defStart = encodeStmts(defaultBranch);
				emitSwitch(subject, builtCases, defStart, defaultBranch.length, hasDefault, span);
			case TIncrement(local, valueType, delta, span):
				emitIncrement(local, valueType, delta, span);
			case TCapturedIncrement(name, valueType, delta, span):
				emitCapturedIncrement(name, valueType, delta, span);
			case TExpression(expr, span):
				emitExpressionStmt(expr, span);
		};
	}

	function encodeSwitchArmIds(arms:Array<compiler.types.typing.switches.SwitchTypingRules.SwitchArmId>):Int {
		var built:Array<TypedBodySwitchArm> = [];
		for (arm in arms) {
			var subjBinding = arm.subjectBinding == null ? -1 : internLocal(arm.subjectBinding);
			var arrPat:Null<Array<TypedBodySwitchArrayElement>> = null;
			if (arm.arrayPattern != null) {
				arrPat = [];
				for (el in arm.arrayPattern.elements) {
					arrPat.push(new TypedBodySwitchArrayElement(internType(el.type), el.valueId,
						el.subjectBinding == null ? -1 : internLocal(el.subjectBinding), el.isCatchAll,
						el.constructorIndex, el.bindings, encodeSwitchPredicates(el.predicates)));
				}
			}
			var enumNameId = arm.enumName == null ? -1 : internString(arm.enumName);
			built.push(new TypedBodySwitchArm(arm.valueId, subjBinding, arrPat, arm.isCatchAll, arm.guardId,
				enumNameId, arm.constructorIndex, arm.bindings, encodeSwitchPredicates(arm.predicates),
				internFile(arm.span.file), arm.span.start, arm.span.end));
		}
		var armTable = switchArms;
		if (armTable == null)
			switchArms = armTable = [];
		var start = armTable.length;
		for (item in built)
			armTable.push(item);
		return start;
	}

	function encodeSwitchArms(arms:Array<TypedSwitchArm>):Int {
		var built:Array<TypedBodySwitchArm> = [];
		for (arm in arms) {
			var valueId = encodeExpr(arm.value);
			var subjBinding = arm.subjectBinding == null ? -1 : internLocal(arm.subjectBinding);
			var arrPat:Null<Array<TypedBodySwitchArrayElement>> = null;
			if (arm.arrayPattern != null) {
				arrPat = [];
				for (el in arm.arrayPattern.elements) {
					arrPat.push(new TypedBodySwitchArrayElement(internType(el.type),
						el.value == null ? TypedExprId.NONE : encodeExpr(el.value),
						el.subjectBinding == null ? -1 : internLocal(el.subjectBinding), el.isCatchAll,
						el.constructorIndex, el.bindings, encodeSwitchPredicates(el.predicates)));
				}
			}
			var guardId = arm.guard == null ? TypedExprId.NONE : encodeExpr(arm.guard);
			var enumNameId = arm.enumName == null ? -1 : internString(arm.enumName);
			built.push(new TypedBodySwitchArm(valueId, subjBinding, arrPat, arm.isCatchAll, guardId, enumNameId,
				arm.constructorIndex, arm.bindings, encodeSwitchPredicates(arm.predicates),
				internFile(arm.span.file), arm.span.start, arm.span.end));
		}
		var armTable = switchArms;
		if (armTable == null)
			switchArms = armTable = [];
		var start = armTable.length;
		for (item in built)
			armTable.push(item);
		return start;
	}

	function encodeSwitchPredicates(list:Array<TypedSwitchPredicate>):ReadOnlyArray<TypedBodySwitchPredicate> {
		if (list.length == 0)
			return EMPTY_PREDICATES;
		var out:Array<TypedBodySwitchPredicate> = [];
		for (p in list) {
			out.push(new TypedBodySwitchPredicate(p.value == null ? TypedExprId.NONE : encodeExpr(p.value),
				p.arrayLength, internType(p.type), internType(p.fieldStorageType), p.index, p.path,
				p.nestedConstructorIndex));
		}
		return out;
	}

	function emitExpr(expr:TypedExpression, kind:TypedExprKind, arg0:Int, arg1:Int, aux:Int):TypedExprId {
		var stable = expr.stableFlowValue;
		var mapKey = expr.mapKeySource;
		var storage = expr.storageType;
		var semRef = expr.semanticReference;
		var paramSrc = expr.parameterSource;
		var mapKeyId:TypedExprId = mapKey == null ? TypedExprId.NONE : encodeExpr(mapKey);
		var id = exprKind.length;
		if (borrowedSource != null && borrowedSource.exists(expr))
			lastBorrowedExprIds.push(id);
		exprKind.push(stable ? (cast kind:Int) | TypedBody.STABLE_FLOW_BIT : (cast kind:Int));
		exprSpanFiles.push(internFile(expr.span.file));
		exprInts.push(internType(expr.type));
		exprInts.push(packSpan(expr.span.start, expr.span.end));
		exprInts.push(arg0);
		exprInts.push(arg1);
		exprInts.push(aux);
		if (mapKeyId != TypedExprId.NONE || storage != null || semRef != null || paramSrc != null) {
			var storageId = storage == null ? -1 : internType(storage);
			var semRefId = semRef == null ? -1 : internString(semRef);
			var extraTable = extras;
			var idTable = extraExprIds;
			var resolvedExtras:Array<TypedBodyExtra>;
			var resolvedIds:Array<Int>;
			if (extraTable == null || idTable == null) {
				resolvedExtras = [];
				resolvedIds = [];
				extras = resolvedExtras;
				extraExprIds = resolvedIds;
			} else {
				resolvedExtras = extraTable;
				resolvedIds = idTable;
			}
			resolvedIds.push(id);
			resolvedExtras.push(new TypedBodyExtra(stable, mapKeyId, storageId, semRefId, paramSrc));
		}
		return id;
	}

	public function encodeExpr(expr:TypedExpression):TypedExprId {
		return switch expr.expression {
			case TIntLiteral(value): emitExpr(expr, KIntLiteral, value, 0, 0);
			case TInt64Literal(high, low): emitExpr(expr, KInt64Literal, high, low, 0);
			case TFloatLiteral(value): emitExpr(expr, KFloatLiteral, internFloat(value), 0, 0);
			case TStringLiteral(value): emitExpr(expr, KStringLiteral, internString(value), 0, 0);
			case TRuntimeDataAddress(bytes):
				var start = intPool.length;
				for (b in bytes)
					intPool.push(b);
				emitExpr(expr, KRuntimeDataAddress, start, bytes.length, 0);
			case TBoolLiteral(value): emitExpr(expr, KBoolLiteral, value ? 1 : 0, 0, 0);
			case TEnumLiteral(name, index): emitExpr(expr, KEnumLiteral, internString(name), index, 0);
			case TEnumConstruct(name, index, args):
				var meta = args.length == 0 ? -1 : pushPool2(encodeExprs(args), args.length);
				emitExpr(expr, KEnumConstruct, internString(name), index, meta);
			case TEnumIndex(value): emitExpr(expr, KEnumIndex, encodeExpr(value), 0, 0);
			case TEnumField(value, constructor, field):
				emitExpr(expr, KEnumField, encodeExpr(value), constructor, field);
			case TNullLiteral: emitExpr(expr, KNullLiteral, 0, 0, 0);
			case TUnreachable: emitExpr(expr, KUnreachable, 0, 0, 0);
			case TVoidLiteral: emitExpr(expr, KVoidLiteral, 0, 0, 0);
			case TNullableWrap(value): emitExpr(expr, KNullableWrap, encodeExpr(value), 0, 0);
			case TCopy(value, layout):
				var valId = encodeExpr(value);
				var layouts = copyLayouts;
				if (layouts == null)
					copyLayouts = layouts = [];
				var layoutId = layouts.length;
				layouts.push(layout);
				emitExpr(expr, KCopy, valId, layoutId, 0);
			case TIntToFloat(value): emitExpr(expr, KIntToFloat, encodeExpr(value), 0, 0);
			case TIntToInt64(value): emitExpr(expr, KIntToInt64, encodeExpr(value), 0, 0);
			case TFloatToInt(value): emitExpr(expr, KFloatToInt, encodeExpr(value), 0, 0);
			case TToDynamic(value): emitExpr(expr, KToDynamic, encodeExpr(value), 0, 0);
			case TTypeTest(value, target, kind):
				var kindCode = switch kind {
					case Instance: 0;
					case Exact: 1;
				};
				emitExpr(expr, KTypeTest, encodeExpr(value), internType(target), kindCode);
			case TLocal(local): emitExpr(expr, KLocal, internLocal(local), 0, 0);
			case TCaptured(name): emitExpr(expr, KCaptured, internString(name), 0, 0);
			case TClassRef(name): emitExpr(expr, KClassRef, internString(name), 0, 0);
			case TStaticField(name, field): emitExpr(expr, KStaticField, internString(name), internString(field), 0);
			case TFunctionRef(name): emitExpr(expr, KFunctionRef, internString(name), 0, 0);
			case TMethodRef(object, functionName, dynamicImplementation):
				var dynCode = dynamicImplementation == null ? 0 : (dynamicImplementation ? 2 : 1);
				emitExpr(expr, KMethodRef, encodeExpr(object), internString(functionName), dynCode);
			case TLambda(name, environment, capList):
				var meta = encodeLambdaCaptures(capList);
				emitExpr(expr, KLambda, internString(name), environment == null ? -1 : internString(environment), meta);
			case TAdd(l, r): emitExpr(expr, KAdd, encodeExpr(l), encodeExpr(r), 0);
			case TSub(l, r): emitExpr(expr, KSub, encodeExpr(l), encodeExpr(r), 0);
			case TMul(l, r): emitExpr(expr, KMul, encodeExpr(l), encodeExpr(r), 0);
			case TDiv(l, r): emitExpr(expr, KDiv, encodeExpr(l), encodeExpr(r), 0);
			case TMod(l, r): emitExpr(expr, KMod, encodeExpr(l), encodeExpr(r), 0);
			case TBitAnd(l, r): emitExpr(expr, KBitAnd, encodeExpr(l), encodeExpr(r), 0);
			case TBitXor(l, r): emitExpr(expr, KBitXor, encodeExpr(l), encodeExpr(r), 0);
			case TBitOr(l, r): emitExpr(expr, KBitOr, encodeExpr(l), encodeExpr(r), 0);
			case TShiftLeft(l, r): emitExpr(expr, KShiftLeft, encodeExpr(l), encodeExpr(r), 0);
			case TShiftRight(l, r): emitExpr(expr, KShiftRight, encodeExpr(l), encodeExpr(r), 0);
			case TUnsignedShiftRight(l, r): emitExpr(expr, KUnsignedShiftRight, encodeExpr(l), encodeExpr(r), 0);
			case TNegate(v): emitExpr(expr, KNegate, encodeExpr(v), 0, 0);
			case TLess(l, r): emitExpr(expr, KLess, encodeExpr(l), encodeExpr(r), 0);
			case TLessEqual(l, r): emitExpr(expr, KLessEqual, encodeExpr(l), encodeExpr(r), 0);
			case TEqual(l, r): emitExpr(expr, KEqual, encodeExpr(l), encodeExpr(r), 0);
			case TNot(v): emitExpr(expr, KNot, encodeExpr(v), 0, 0);
			case TAnd(l, r): emitExpr(expr, KAnd, encodeExpr(l), encodeExpr(r), 0);
			case TOr(l, r): emitExpr(expr, KOr, encodeExpr(l), encodeExpr(r), 0);
			case TConditional(c, t, f): emitExpr(expr, KConditional, encodeExpr(c), encodeExpr(t), encodeExpr(f));
			case TBlockExpression(stmts, result):
				var start = encodeStmts(stmts);
				emitExpr(expr, KBlockExpression, start, stmts.length, encodeExpr(result));
			case TThrowExpression(v): emitExpr(expr, KThrowExpression, encodeExpr(v), 0, 0);
			case TBreakExpression: emitExpr(expr, KBreakExpression, 0, 0, 0);
			case TContinueExpression: emitExpr(expr, KContinueExpression, 0, 0, 0);
			case TNoReturn(v): emitExpr(expr, KNoReturn, encodeExpr(v), 0, 0);
			case TCast(v): emitExpr(expr, KCast, encodeExpr(v), expr.nonNullCast ? 1 : 0, 0);
			case TAbiCast(v): emitExpr(expr, KAbiCast, encodeExpr(v), 0, 0);
			case TParameterConversion(v, conv):
				var kindCode = switch conv {
					case Coerce: 0;
					case Boundary: 1;
					case Cast: 2;
					case Bind: 3;
				};
				emitExpr(expr, KParameterConversion, encodeExpr(v), kindCode, 0);
			case TParameterOperation(op, args):
				var ops = paramOps;
				if (ops == null)
					paramOps = ops = [];
				var opId = ops.length;
				ops.push(op);
				var start = encodeExprs(args);
				emitExpr(expr, KParameterOperation, opId, start, args.length);
			case TSwitchExpression(subject, cases, defaultExpr):
				var subjId = encodeExpr(subject);
				var meta = -1;
				if (cases.length > 0) {
					var builtCases:Array<TypedBodySwitchExprCase> = [];
					for (sc in cases) {
						var armsStart = encodeSwitchArms(sc.arms);
						var resId = encodeExpr(sc.result);
						builtCases.push(new TypedBodySwitchExprCase(armsStart, sc.arms.length, resId));
					}
					var caseTable = switchExprCases;
					if (caseTable == null)
						switchExprCases = caseTable = [];
					var cStart = caseTable.length;
					for (item in builtCases)
						caseTable.push(item);
					meta = pushPool2(cStart, builtCases.length);
				}
				var defId = defaultExpr == null ? TypedExprId.NONE : encodeExpr(defaultExpr);
				emitExpr(expr, KSwitchExpression, subjId, defId, meta);
			case TObjectLiteral(name, fields, isDynamic):
				var meta = -1;
				if (fields.length > 0) {
					var count = fields.length;
					var start = intPool.length;
					intPool.resize(start + count * 2);
					for (i in 0...count) {
						intPool[start + i * 2] = internString(fields[i].name);
						intPool[start + i * 2 + 1] = encodeExpr(fields[i].value);
					}
					meta = pushPool2(start, count);
				}
				emitExpr(expr, KObjectLiteral, internString(name), isDynamic ? 1 : 0, meta);
			case TArrayLiteral(values):
				var start = encodeExprs(values);
				emitExpr(expr, KArrayLiteral, start, values.length, 0);
			case TTuple(values):
				var start = encodeExprs(values);
				emitExpr(expr, KTuple, start, values.length, 0);
			case TMapLiteral(entries):
				var count = entries.length;
				var start = 0;
				if (count > 0) {
					start = intPool.length;
					intPool.resize(start + count * 2);
					for (i in 0...count) {
						intPool[start + i * 2] = encodeExpr(entries[i].key);
						intPool[start + i * 2 + 1] = encodeExpr(entries[i].value);
					}
				}
				emitExpr(expr, KMapLiteral, start, count, 0);
			case TArrayComprehension(keyLocal, valueLocal, iterable, condition, value, flattened):
				var iterId = encodeExpr(iterable);
				var kId = keyLocal == null ? -1 : internLocal(keyLocal);
				var vId = valueLocal == null ? -1 : internLocal(valueLocal);
				var condId = condition == null ? TypedExprId.NONE : encodeExpr(condition);
				var valId = encodeExpr(value);
				var meta = pushPool4(kId, vId, condId, flattened ? 1 : 0);
				emitExpr(expr, KArrayComprehension, iterId, valId, meta);
			case TMapComprehension(keyLocal, valueLocal, iterable, condition, key, value):
				var iterId = encodeExpr(iterable);
				var kId = keyLocal == null ? -1 : internLocal(keyLocal);
				var vId = valueLocal == null ? -1 : internLocal(valueLocal);
				var condId = condition == null ? TypedExprId.NONE : encodeExpr(condition);
				var keyId = encodeExpr(key);
				var valId = encodeExpr(value);
				var meta = pushPool4(kId, vId, condId, valId);
				emitExpr(expr, KMapComprehension, iterId, keyId, meta);
			case TRange(start, end): emitExpr(expr, KRange, encodeExpr(start), encodeExpr(end), 0);
			case TCall(name, args):
				var start = encodeExprs(args);
				emitExpr(expr, KCall, internString(name), start, args.length);
			case TCNativeCall(name, args):
				var start = encodeExprs(args);
				emitExpr(expr, KCNativeCall, internString(name), start, args.length);
			case TCollectionCall(receiver, operation, args):
				var recId = encodeExpr(receiver);
				var meta = args.length == 0 ? -1 : pushPool2(encodeExprs(args), args.length);
				emitExpr(expr, KCollectionCall, recId, internString(operation), meta);
			case TClosureCall(callee, args):
				var calleeId = encodeExpr(callee);
				var start = encodeExprs(args);
				emitExpr(expr, KClosureCall, calleeId, start, args.length);
			case TToInterface(value, name): emitExpr(expr, KToInterface, encodeExpr(value), internString(name), 0);
			case TNew(typeName, args, hasConstructor):
				var meta = args.length == 0 ? -1 : pushPool2(encodeExprs(args), args.length);
				emitExpr(expr, KNew, internString(typeName), hasConstructor ? 1 : 0, meta);
			case TNewArray(element, length): emitExpr(expr, KNewArray, internType(element), encodeExpr(length), 0);
			case TNewMap(key, value): emitExpr(expr, KNewMap, internType(key), internType(value), 0);
			case TField(object, name): emitExpr(expr, KField, encodeExpr(object), internString(name), 0);
			case TMethodCall(object, functionName, args):
				var objId = encodeExpr(object);
				var meta = args.length == 0 ? -1 : pushPool2(encodeExprs(args), args.length);
				emitExpr(expr, KMethodCall, objId, internString(functionName), meta);
			case TSuperCall(owner, args):
				var start = encodeExprs(args);
				emitExpr(expr, KSuperCall, internString(owner), start, args.length);
			case TIndex(array, index): emitExpr(expr, KIndex, encodeExpr(array), encodeExpr(index), 0);
			case TPostfixLocal(local, delta): emitExpr(expr, KPostfixLocal, internLocal(local), delta, 0);
			case TPostfixCaptured(name, delta): emitExpr(expr, KPostfixCaptured, internString(name), delta, 0);
			case TPostfixStaticField(owner, name, delta):
				emitExpr(expr, KPostfixStaticField, internString(owner), internString(name), delta);
			case TPostfixField(object, name, delta):
				emitExpr(expr, KPostfixField, encodeExpr(object), internString(name), delta);
			case TPostfixIndex(array, index, delta):
				emitExpr(expr, KPostfixIndex, encodeExpr(array), encodeExpr(index), delta);
			case TMapGet(map, key): emitExpr(expr, KMapGet, encodeExpr(map), encodeExpr(key), 0);
			case TArrayLength(array): emitExpr(expr, KArrayLength, encodeExpr(array), 0, 0);
			case TStringLength(value): emitExpr(expr, KStringLength, encodeExpr(value), 0, 0);
			case TStringIndexOf(value, needle): emitExpr(expr, KStringIndexOf, encodeExpr(value), encodeExpr(needle),
				0);
			case TStringCharAt(value, index): emitExpr(expr, KStringCharAt, encodeExpr(value), encodeExpr(index), 0);
			case TStringCharCodeAt(value, index):
				emitExpr(expr, KStringCharCodeAt, encodeExpr(value), encodeExpr(index), 0);
			case TStringFromCharCode(code): emitExpr(expr, KStringFromCharCode, encodeExpr(code), 0, 0);
			case TStringSubstring(value, start, end):
				emitExpr(expr, KStringSubstring, encodeExpr(value), encodeExpr(start),
					end == null ? TypedExprId.NONE : encodeExpr(end));
			case TArrayPush(array, value): emitExpr(expr, KArrayPush, encodeExpr(array), encodeExpr(value), 0);
			case TArrayUnshift(array, value): emitExpr(expr, KArrayUnshift, encodeExpr(array), encodeExpr(value), 0);
			case TArrayPop(array): emitExpr(expr, KArrayPop, encodeExpr(array), 0, 0);
			case TArraySort(array, comparator): emitExpr(expr, KArraySort, encodeExpr(array), encodeExpr(comparator),
				0);
			case TEnumDynamicBox(value, enumType):
				emitExpr(expr, KEnumDynamicBox, encodeExpr(value), internType(enumType), 0);
			case TEnumDynamicView(array, enumType):
				emitExpr(expr, KEnumDynamicView, encodeExpr(array), internType(enumType), 0);
		};
	}
}
