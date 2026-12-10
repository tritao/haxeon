package compiler.types;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.ir.model.IrByteColumn;
import compiler.ir.model.IrColumn;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst;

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
final class TypedBodySwitchArrayElement {
	public final type:Int;
	public final valueExpr:TypedExprId;
	public final subjectBinding:Int;
	public final isCatchAll:Bool;
	public final constructorIndex:Int;
	public final bindings:Array<TypedSwitchBinding>;
	public final predicates:Array<TypedBodySwitchPredicate>;

	public function new(type:Int, valueExpr:TypedExprId, subjectBinding:Int, isCatchAll:Bool, constructorIndex:Int,
			bindings:Array<TypedSwitchBinding>, predicates:Array<TypedBodySwitchPredicate>) {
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
final class TypedBodySwitchArm {
	public final valueExpr:TypedExprId;
	public final subjectBinding:Int;
	public final arrayPattern:Null<Array<TypedBodySwitchArrayElement>>;
	public final isCatchAll:Bool;
	public final guardExpr:TypedExprId;
	public final enumName:Int;
	public final constructorIndex:Int;
	public final bindings:Array<TypedSwitchBinding>;
	public final predicates:Array<TypedBodySwitchPredicate>;
	public final spanFile:Int;
	public final spanStart:Int;
	public final spanEnd:Int;

	public function new(valueExpr:TypedExprId, subjectBinding:Int,
			arrayPattern:Null<Array<TypedBodySwitchArrayElement>>, isCatchAll:Bool, guardExpr:TypedExprId,
			enumName:Int, constructorIndex:Int, bindings:Array<TypedSwitchBinding>,
			predicates:Array<TypedBodySwitchPredicate>, spanFile:Int, spanStart:Int, spanEnd:Int) {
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
final class TypedBodyCold {
	public final extraExprIds:Null<Array<Int>>;
	public final extras:Null<Array<TypedBodyExtra>>;
	public final spanFiles:Null<IrColumn>;
	public final catches:Null<Array<TypedBodyCatch>>;
	public final captures:Null<Array<TypedBodyCapture>>;
	public final switchCases:Null<Array<TypedBodySwitchCase>>;
	public final switchExprCases:Null<Array<TypedBodySwitchExprCase>>;
	public final switchArms:Null<Array<TypedBodySwitchArm>>;
	public final copyLayouts:Null<Array<ValueCopyLayout>>;
	public final paramOps:Null<Array<ParameterOperation>>;

	public function new(extraExprIds:Null<Array<Int>>, extras:Null<Array<TypedBodyExtra>>, spanFiles:Null<IrColumn>,
			catches:Null<Array<TypedBodyCatch>>, captures:Null<Array<TypedBodyCapture>>,
			switchCases:Null<Array<TypedBodySwitchCase>>, switchExprCases:Null<Array<TypedBodySwitchExprCase>>,
			switchArms:Null<Array<TypedBodySwitchArm>>, copyLayouts:Null<Array<ValueCopyLayout>>,
			paramOps:Null<Array<ParameterOperation>>) {
		this.extraExprIds = extraExprIds;
		this.extras = extras;
		this.spanFiles = spanFiles;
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
final class TypedBody {
	public static inline final EXPR_STRIDE = 6;
	public static inline final STMT_STRIDE = 5;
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

	public inline function exprSpanStartAt(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 1];

	public inline function exprSpanEndAt(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 2];

	public inline function exprArg0At(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 3];

	public inline function setExprArg0At(id:TypedExprId, value:Int):Void
		ints[id * EXPR_STRIDE + 3] = value;

	public inline function exprArg1At(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 4];

	public inline function exprAuxAt(id:TypedExprId):Int
		return ints[id * EXPR_STRIDE + 5];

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

	public inline function stmtSpanStartAt(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE];

	public inline function stmtSpanEndAt(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 1];

	public inline function stmtArg0At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 2];

	public inline function stmtArg1At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 3];

	public inline function stmtArg2At(id:TypedStmtId):Int
		return ints[stmtBase + id * STMT_STRIDE + 4];

	public inline function poolAt(offset:Int):Int
		return ints[poolBase + offset];

	/** Releases both pointer-free column buffers and clears pools so GC can reclaim them immediately. */
	public function release():Void {
		bytes.release();
		ints.release();
		var c = cold;
		if (c != null && c.spanFiles != null)
			c.spanFiles.release();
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
			case KCall | KFunctionRef:
				note(strings[exprArg0At(id)]);
			case KMethodCall:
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

	/** Losslessly reconstructs the full `Array<TypedStatement>` tree from this columnar body. */
	public function decode():Array<TypedStatement> {
		return decodeStmts(rootStart, rootCount);
	}

	public function decodeStmts(start:Int, count:Int):Array<TypedStatement> {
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

	public function decodeStmt(id:TypedStmtId):TypedStatement {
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

	public function decodeSwitchPredicates(list:Array<TypedBodySwitchPredicate>):Array<TypedSwitchPredicate> {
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

	public function decodeExpr(id:TypedExprId):TypedExpression {
		var kind = decodeExprKind(id);
		var type = types[exprTypeAt(id)];
		var span = decodeExprSpan(id);
		var stable = exprStableFlowAt(id);
		var extraId = exprExtraAt(id);
		if (extraId < 0)
			return stable ? new TypedExpression(kind, type, span, true) : new TypedExpression(kind, type, span);
		var coldData = cold;
		var extraTable = coldData == null ? null : coldData.extras;
		if (extraTable == null)
			return stable ? new TypedExpression(kind, type, span, true) : new TypedExpression(kind, type, span);
		var extra = extraTable[extraId];
		return new TypedExpression(kind, type, span, stable || extra.stableFlowValue,
			extra.mapKeySource == TypedExprId.NONE ? null : decodeExpr(extra.mapKeySource),
			extra.storageType < 0 ? null : types[extra.storageType],
			extra.semanticReference < 0 ? null : strings[extra.semanticReference], extra.parameterSource);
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
				var testKind = switch exprAuxAt(id) {
					case 0: TypeTestKind.Instance;
					case 1: TypeTestKind.Exact;
					default: TypeTestKind.ExactObject;
				};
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
final class TypedBodyBuilder {
	static final EMPTY_FLOATS:Array<Float> = [];
	static final EMPTY_STRINGS:Array<String> = [];
	static final EMPTY_LOCALS:Array<TypedLocal> = [];
	static final EMPTY_TYPES:Array<CompilerType> = [];
	static final EMPTY_FILES:Array<SourceFile> = [];
	static final EMPTY_PREDICATES:Array<TypedBodySwitchPredicate> = [];

	final exprKind = new IrByteColumn();
	final exprInts = new IrColumn();
	final exprSpanFiles = new IrColumn();
	final stmtKind = new IrByteColumn();
	final stmtInts = new IrColumn();
	final stmtSpanFiles = new IrColumn();
	final intPool = new IrColumn();

	// Reusable scratch pools (copied exact-sized into the resulting TypedBody to avoid intermediate array growth).
	final scratchFloats:Array<Float> = [];
	final scratchStrings:Array<String> = [];
	final scratchLocals:Array<TypedLocal> = [];
	final scratchTypes:Array<CompilerType> = [];
	final scratchFiles:Array<SourceFile> = [];
	final scalarTypeIds:Array<Int> = [-1, -1, -1, -1, -1, -1, -1];
	var classTypeMap:Null<Map<Int, Int>> = null;
	var stringMap:Null<Map<String, Int>> = null;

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
	}

	public function encode(statements:Array<TypedStatement>):TypedBody {
		reset();
		var rootCount = statements.length;
		var rootStart = encodeStmts(statements);

		var eCount = exprKind.length;
		var sCount = stmtKind.length;
		var packedBytes = new IrByteColumn();
		packedBytes.resize(eCount + sCount);
		for (i in 0...eCount)
			packedBytes[i] = exprKind[i];
		for (i in 0...sCount)
			packedBytes[eCount + i] = stmtKind[i];

		var eInts = exprInts.length;
		var sInts = stmtInts.length;
		var pInts = intPool.length;
		var packedInts = new IrColumn();
		packedInts.resize(eInts + sInts + pInts);
		for (i in 0...eInts)
			packedInts[i] = exprInts[i];
		for (i in 0...sInts)
			packedInts[eInts + i] = stmtInts[i];
		for (i in 0...pInts)
			packedInts[eInts + sInts + i] = intPool[i];

		var spanFiles:Null<IrColumn> = null;
		if (scratchFiles.length > 1) {
			spanFiles = new IrColumn();
			spanFiles.resize(eCount + sCount);
			for (i in 0...eCount)
				spanFiles[i] = exprSpanFiles[i];
			for (i in 0...sCount)
				spanFiles[eCount + i] = stmtSpanFiles[i];
		}

		var hasCold = extras != null || spanFiles != null || catches != null || captures != null
			|| switchCases != null || switchExprCases != null || switchArms != null || copyLayouts != null
			|| paramOps != null;
		var coldData = hasCold ? new TypedBodyCold(extraExprIds, extras, spanFiles, catches, captures, switchCases,
			switchExprCases, switchArms, copyLayouts, paramOps) : null;

		var body = new TypedBody(packedBytes, packedInts, eCount, eInts, eInts + sInts, rootStart, rootCount,
			scratchFloats.length == 0 ? EMPTY_FLOATS : scratchFloats.copy(),
			scratchStrings.length == 0 ? EMPTY_STRINGS : scratchStrings.copy(),
			scratchLocals.length == 0 ? EMPTY_LOCALS : scratchLocals.copy(),
			scratchTypes.length == 0 ? EMPTY_TYPES : scratchTypes.copy(),
			scratchFiles.length == 0 ? EMPTY_FILES : scratchFiles.copy(), coldData);

		// Detach pool references from scratch builder so it holds no pointers after returning.
		scratchFloats.truncate(0);
		scratchStrings.truncate(0);
		scratchLocals.truncate(0);
		scratchTypes.truncate(0);
		scratchFiles.truncate(0);
		classTypeMap = null;
		stringMap = null;
		extraExprIds = null;
		extras = null;
		catches = null;
		captures = null;
		switchCases = null;
		switchExprCases = null;
		switchArms = null;
		copyLayouts = null;
		paramOps = null;
		return body;
	}

	function reset():Void {
		exprKind.truncate(0);
		exprInts.truncate(0);
		exprSpanFiles.truncate(0);
		stmtKind.truncate(0);
		stmtInts.truncate(0);
		stmtSpanFiles.truncate(0);
		intPool.truncate(0);

		scratchFloats.truncate(0);
		scratchStrings.truncate(0);
		scratchLocals.truncate(0);
		scratchTypes.truncate(0);
		scratchFiles.truncate(0);
		classTypeMap = null;
		stringMap = null;
		for (i in 0...7)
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
		var map = stringMap;
		if (map != null) {
			var existing = map.get(value);
			if (existing != null)
				return existing;
			var id = scratchStrings.length;
			scratchStrings.push(value);
			map.set(value, id);
			return id;
		}
		var len = scratchStrings.length;
		for (i in 0...len)
			if (scratchStrings[i] == value)
				return i;
		var id = len;
		scratchStrings.push(value);
		if (len >= 24) {
			map = new Map();
			for (i in 0...scratchStrings.length)
				map.set(scratchStrings[i], i);
			stringMap = map;
		}
		return id;
	}

	function internLocal(local:TypedLocal):Int {
		var len = scratchLocals.length;
		for (i in 0...len)
			if (scratchLocals[i] == local)
				return i;
		var id = len;
		scratchLocals.push(local);
		return id;
	}

	function internType(type:CompilerType):Int {
		var slot = switch type {
			case TInt: 0;
			case TFloat: 1;
			case TBool: 2;
			case TString: 3;
			case TVoid: 4;
			case TDynamic: 5;
			case TNull: 6;
			default: -1;
		};
		if (slot >= 0) {
			var existing = scalarTypeIds[slot];
			if (existing >= 0)
				return existing;
			var id = scratchTypes.length;
			scratchTypes.push(type);
			scalarTypeIds[slot] = id;
			return id;
		}
		switch type {
			case TInstance(NominalKind.Class, declId, args) if (args.length == 0):
				var key = declId.index;
				var cmap = classTypeMap;
				if (cmap != null) {
					var existing = cmap.get(key);
					if (existing != null)
						return existing;
					var id = scratchTypes.length;
					scratchTypes.push(type);
					cmap.set(key, id);
					return id;
				}
				var len = scratchTypes.length;
				for (i in 0...len)
					switch scratchTypes[i] {
						case TInstance(NominalKind.Class, otherId, otherArgs) if (otherArgs.length == 0
							&& otherId.index == key):
							return i;
						default:
					}
				var id = len;
				scratchTypes.push(type);
				if (len >= 24) {
					cmap = new Map();
					for (i in 0...scratchTypes.length)
						switch scratchTypes[i] {
							case TInstance(NominalKind.Class, otherId, otherArgs) if (otherArgs.length == 0):
								cmap.set(otherId.index, i);
							default:
						}
					classTypeMap = cmap;
				}
				return id;
			default:
		}
		var id = scratchTypes.length;
		scratchTypes.push(type);
		return id;
	}

	function internFile(file:SourceFile):Int {
		var len = scratchFiles.length;
		for (i in 0...len)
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
		intPool.push(a);
		intPool.push(b);
		intPool.push(c);
		intPool.push(d);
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
		stmtInts.push(span.start);
		stmtInts.push(span.end);
		stmtInts.push(arg0);
		stmtInts.push(arg1);
		stmtInts.push(arg2);
		return id;
	}

	function encodeStmt(stmt:TypedStatement):TypedStmtId {
		return switch stmt {
			case TDeclare(local, type, span):
				emitStmt(SDeclare, span, internLocal(local), internType(type), 0);
			case TVar(local, init, span):
				emitStmt(SVar, span, internLocal(local), encodeExpr(init), 0);
			case TAssign(local, value, span):
				emitStmt(SAssign, span, internLocal(local), encodeExpr(value), 0);
			case TCapturedAssign(name, value, span):
				emitStmt(SCapturedAssign, span, internString(name), encodeExpr(value), 0);
			case TFieldAssign(object, name, value, span):
				emitStmt(SFieldAssign, span, encodeExpr(object), internString(name), encodeExpr(value));
			case TStaticFieldAssign(name, field, value, span):
				emitStmt(SStaticFieldAssign, span, internString(name), internString(field), encodeExpr(value));
			case TIndexAssign(array, index, value, span):
				emitStmt(SIndexAssign, span, encodeExpr(array), encodeExpr(index), encodeExpr(value));
			case TMapAssign(map, key, value, span):
				emitStmt(SMapAssign, span, encodeExpr(map), encodeExpr(key), encodeExpr(value));
			case TReturn(expr, span):
				emitStmt(SReturn, span, encodeExpr(expr), 0, 0);
			case TReturnVoid(span):
				emitStmt(SReturnVoid, span, 0, 0, 0);
			case TThrow(expr, span):
				emitStmt(SThrow, span, encodeExpr(expr), 0, 0);
			case TDefer(body, span, scopedDisposal):
				var start = encodeStmts(body);
				emitStmt(SDefer, span, start, body.length, scopedDisposal ? 1 : 0);
			case TTry(tryBranch, catchList, span):
				var tryStart = encodeStmts(tryBranch);
				var built:Array<TypedBodyCatch> = [];
				for (c in catchList) {
					var cStmtsStart = encodeStmts(c.statements);
					built.push(new TypedBodyCatch(internLocal(c.local), internType(c.type), c.subject, cStmtsStart,
						c.statements.length, internFile(c.span.file), c.span.start, c.span.end));
				}
				var catchTable = catches;
				if (catchTable == null)
					catches = catchTable = [];
				var cStart = catchTable.length;
				for (item in built)
					catchTable.push(item);
				var meta = pushPool2(cStart, built.length);
				emitStmt(STry, span, tryStart, tryBranch.length, meta);
			case TIf(cond, thenBranch, elseBranch, span):
				var condId = encodeExpr(cond);
				var thenStart = encodeStmts(thenBranch);
				var elseStart = encodeStmts(elseBranch);
				var meta = pushPool4(thenStart, thenBranch.length, elseStart, elseBranch.length);
				emitStmt(SIf, span, condId, meta, 0);
			case TWhile(cond, body, span):
				var condId = encodeExpr(cond);
				var bodyStart = encodeStmts(body);
				emitStmt(SWhile, span, condId, bodyStart, body.length);
			case TDoWhile(body, cond, span):
				var bodyStart = encodeStmts(body);
				var condId = encodeExpr(cond);
				emitStmt(SDoWhile, span, condId, bodyStart, body.length);
			case TForIn(keyLocal, valueLocal, iterable, body, span):
				var iterId = encodeExpr(iterable);
				var kId = keyLocal == null ? -1 : internLocal(keyLocal);
				var vId = valueLocal == null ? -1 : internLocal(valueLocal);
				var bodyStart = encodeStmts(body);
				var meta = pushPool4(kId, vId, bodyStart, body.length);
				emitStmt(SForIn, span, iterId, meta, 0);
			case TBreak(span):
				emitStmt(SBreak, span, 0, 0, 0);
			case TContinue(span):
				emitStmt(SContinue, span, 0, 0, 0);
			case TSwitch(subject, cases, defaultBranch, hasDefault, span):
				var subjId = encodeExpr(subject);
				var builtCases:Array<TypedBodySwitchCase> = [];
				for (sc in cases) {
					var armsStart = encodeSwitchArms(sc.arms);
					var stmtsStart = encodeStmts(sc.statements);
					builtCases.push(new TypedBodySwitchCase(armsStart, sc.arms.length, stmtsStart,
						sc.statements.length));
				}
				var caseTable = switchCases;
				if (caseTable == null)
					switchCases = caseTable = [];
				var cStart = caseTable.length;
				for (item in builtCases)
					caseTable.push(item);
				var defStart = encodeStmts(defaultBranch);
				var meta = pushPool4(cStart, builtCases.length, defStart, defaultBranch.length);
				emitStmt(SSwitch, span, subjId, meta, hasDefault ? 1 : 0);
			case TIncrement(local, valueType, delta, span):
				emitStmt(SIncrement, span, internLocal(local), internType(valueType), delta);
			case TCapturedIncrement(name, valueType, delta, span):
				emitStmt(SCapturedIncrement, span, internString(name), internType(valueType), delta);
			case TExpression(expr, span):
				emitStmt(SExpression, span, encodeExpr(expr), 0, 0);
		};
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

	function encodeSwitchPredicates(list:Array<TypedSwitchPredicate>):Array<TypedBodySwitchPredicate> {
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
		exprKind.push(stable ? (cast kind:Int) | TypedBody.STABLE_FLOW_BIT : (cast kind:Int));
		exprSpanFiles.push(internFile(expr.span.file));
		exprInts.push(internType(expr.type));
		exprInts.push(expr.span.start);
		exprInts.push(expr.span.end);
		exprInts.push(arg0);
		exprInts.push(arg1);
		exprInts.push(aux);
		if (mapKeyId != TypedExprId.NONE || storage != null || semRef != null || paramSrc != null) {
			var storageId = storage == null ? -1 : internType(storage);
			var semRefId = semRef == null ? -1 : internString(semRef);
			var extraTable = extras;
			var idTable = extraExprIds;
			if (extraTable == null || idTable == null) {
				extras = extraTable = [];
				extraExprIds = idTable = [];
			}
			idTable.push(id);
			extraTable.push(new TypedBodyExtra(stable, mapKeyId, storageId, semRefId, paramSrc));
		}
		return id;
	}

	function encodeExpr(expr:TypedExpression):TypedExprId {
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
					case ExactObject: 2;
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
				var meta = -1;
				if (capList.length > 0) {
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
					meta = pushPool2(cStart, built.length);
				}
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
			case TCast(v): emitExpr(expr, KCast, encodeExpr(v), 0, 0);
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
