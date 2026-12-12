package compiler.semantic;

import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstStmtId;

/** Discovers compiler-generated lambda functions in canonical syntax trees. */
class LambdaCollector {
	/** Discovers lambdas in `body`, skipping in O(1) when columnar storage has no lambdas and avoiding decode. */
	public static function collectBody(body:AstBody, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void {
		if (body.isEmpty() || !body.hasLambdas())
			return;
		collectColumnarBlock(body, body.rootStart, body.rootCount, functionName, module, generatedByModule);
	}

	static function collectColumnarBlock(body:AstBody, start:Int, count:Int, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void {
		for (i in 0...count)
			collectColumnarStmt(body, body.poolAt(start + i), functionName, module, generatedByModule);
	}

	static function collectColumnarStmt(body:AstBody, id:AstStmtId, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void {
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				collectColumnarStmt(body, body.stmtArg1At(id), functionName, module, generatedByModule);
			case SErrorStatement | SUninitializedDeclaration | SReturnVoid | SBreak | SContinue | SIncrement:
			case SVarDeclaration | SScopedDeclaration | STemporaryDeclaration | SAssignment | STemporaryAssignment:
				collectColumnarExpr(body, body.stmtArg1At(id), functionName, module, generatedByModule);
			case SDeclaredAssignment:
				collectColumnarExpr(body, body.stmtArg2At(id), functionName, module, generatedByModule);
			case SReturn | SThrow | SExpression:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
			case STry:
				collectColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), functionName, module,
					generatedByModule);
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							collectColumnarBlock(body, c.stmtsStart, c.stmtsCount, functionName, module,
								generatedByModule);
						}
				}
			case SDefer:
				collectColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), functionName, module,
					generatedByModule);
			case SIndexAssignment:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.stmtArg1At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.stmtArg2At(id), functionName, module, generatedByModule);
			case SFieldAssignment:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.stmtArg2At(id), functionName, module, generatedByModule);
			case SIf:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					collectColumnarBlock(body, body.stmtArg1At(id), arg2, functionName, module, generatedByModule);
				} else {
					var meta = body.stmtArg1At(id);
					collectColumnarBlock(body, body.poolAt(meta), body.poolAt(meta + 1), functionName, module,
						generatedByModule);
					collectColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), functionName, module,
						generatedByModule);
				}
			case SWhile:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				collectColumnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id), functionName, module,
					generatedByModule);
			case SDoWhile:
				collectColumnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id), functionName, module,
					generatedByModule);
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
			case SForIn:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				var meta = body.stmtArg1At(id);
				collectColumnarBlock(body, body.poolAt(meta + 4), body.poolAt(meta + 5), functionName, module,
					generatedByModule);
			case SSwitch:
				collectColumnarExpr(body, body.stmtArg0At(id), functionName, module, generatedByModule);
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							collectColumnarExpr(body, body.poolAt(sc.patternsStart + j), functionName, module,
								generatedByModule);
						if (sc.guardExpr != AstExprId.NONE)
							collectColumnarExpr(body, sc.guardExpr, functionName, module, generatedByModule);
						collectColumnarBlock(body, sc.stmtsStart, sc.stmtsCount, functionName, module,
							generatedByModule);
					}
				collectColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), functionName, module,
					generatedByModule);
			default:
		}
	}

	static function collectColumnarExpr(body:AstBody, id:AstExprId, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void {
		switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
			case KLambda:
				var coldData = body.cold;
				var lamTable = coldData == null ? null : coldData.lambdas;
				if (lamTable == null)
					return;
				var lam = lamTable[body.exprArg0At(id)];
				var bodyStart = body.exprArg1At(id), bodyCount = body.exprAuxAt(id);
				if (lam.isInline == 2 && lam.generic == null) {
					var plain = true;
					for (arg in lam.arguments)
						if (arg.optional || arg.defaultValue != AstExprId.NONE) {
							plain = false;
							break;
						}
					if (plain && compiler.types.analysis.LocalInlineFunctions.expands(body.decodeExpression(id)))
						collectColumnarBlock(body, bodyStart, bodyCount, functionName, module, generatedByModule);
				}
				var lambdaName = LambdaName.of(functionName, body.strings[lam.identity]);
				var names:Map<String, Bool>;
				if (generatedByModule.exists(module))
					names = generatedByModule.get(module);
				else {
					names = [];
					generatedByModule.set(module, names);
				}
				names.set(lambdaName, true);
				collectColumnarBlock(body, bodyStart, bodyCount, lambdaName, module, generatedByModule);
			case KCall:
				var aStart = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var aCount = aux >= 0 ? aux >>> 1 : body.poolAt(~aux);
				for (i in 0...aCount)
					collectColumnarExpr(body, body.poolAt(aStart + i), functionName, module, generatedByModule);
			case KClosureCall:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					collectColumnarExpr(body, body.poolAt(aStart + i), functionName, module, generatedByModule);
			case KMethodCall:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						collectColumnarExpr(body, body.poolAt(aStart + i), functionName, module, generatedByModule);
				}
			case KMember | KNot | KPropagate | KNegate | KThrowExpression | KSpread | KCast | KCheckType | KIsType
				| KTextOf | KGenericCall | KPostfixIncrement:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
			case KCapture | KNamedArgument | KNewArray:
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KExtractor | KRange | KIndex:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
			case KConditional:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.exprAuxAt(id), functionName, module, generatedByModule);
			case KBlockExpression:
				collectColumnarBlock(body, body.exprArg0At(id), body.exprArg1At(id), functionName, module,
					generatedByModule);
				collectColumnarExpr(body, body.exprAuxAt(id), functionName, module, generatedByModule);
			case KAssignmentValue:
				collectColumnarStmt(body, body.exprArg0At(id), functionName, module, generatedByModule);
			case KSwitchExpression:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								collectColumnarExpr(body, body.poolAt(sc.patternsStart + j), functionName, module,
									generatedByModule);
							if (sc.guardExpr != AstExprId.NONE)
								collectColumnarExpr(body, sc.guardExpr, functionName, module, generatedByModule);
							collectColumnarExpr(body, sc.resultExpr, functionName, module, generatedByModule);
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				if (def != AstExprId.NONE)
					collectColumnarExpr(body, def, functionName, module, generatedByModule);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					collectColumnarExpr(body, body.poolAt(start + i * 3 + 1), functionName, module, generatedByModule);
			case KObjectInitializer:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					collectColumnarExpr(body, body.poolAt(start + i * 3 + 1), functionName, module, generatedByModule);
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					collectColumnarExpr(body, body.poolAt(start + i), functionName, module, generatedByModule);
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					var base = start + i * 3;
					collectColumnarExpr(body, body.poolAt(base), functionName, module, generatedByModule);
					collectColumnarExpr(body, body.poolAt(base + 1), functionName, module, generatedByModule);
				}
			case KArrayComprehension:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					collectColumnarExpr(body, cond, functionName, module, generatedByModule);
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
			case KMapComprehension:
				collectColumnarExpr(body, body.exprArg0At(id), functionName, module, generatedByModule);
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					collectColumnarExpr(body, cond, functionName, module, generatedByModule);
				collectColumnarExpr(body, body.exprArg1At(id), functionName, module, generatedByModule);
				collectColumnarExpr(body, body.poolAt(meta + 3), functionName, module, generatedByModule);
			case KNew:
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					collectColumnarExpr(body, body.poolAt(aStart + i), functionName, module, generatedByModule);
			default:
		}
	}
	public static function collect(statements:Array<AstStatement>, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void {
		for (statement in statements)
			switch statement {
				case AnnotatedStatement(_, inner, _):
					collect([inner], functionName, module, generatedByModule);
				case ErrorStatement(_):
				case UninitializedDeclaration(_, _, _, _):
				case VarDeclaration(_, _, expression, _, _), ScopedDeclaration(_, _, expression, _, _),
					TemporaryDeclaration(_, _, expression, _), Assignment(_, expression, _),
					TemporaryAssignment(_, expression, _), DeclaredAssignment(_, _, expression, _),
					Return(expression, _), Throw(expression, _),
					Expression(expression, _):
					collectExpression(expression, functionName, module, generatedByModule);
				case Try(tryBranch, catches, _):
					collect(tryBranch, functionName, module, generatedByModule);
					for (catchClause in catches)
						collect(catchClause.statements, functionName, module, generatedByModule);
				case Defer(body, _):
					collect(body, functionName, module, generatedByModule);
				case IndexAssignment(array, offset, expression, _):
					collectLambdaExpression(array, functionName, module, generatedByModule);
					collectLambdaExpression(offset, functionName, module, generatedByModule);
					collectLambdaExpression(expression, functionName, module, generatedByModule);
				case FieldAssignment(object, _, expression, _):
					collectLambdaExpression(object, functionName, module, generatedByModule);
					collectLambdaExpression(expression, functionName, module, generatedByModule);
				case ReturnVoid(_):
				case Break(_), Continue(_):
				case Increment(_, _, _):
				case If(predicate, yes, no, _):
					collectLambdaExpression(predicate, functionName, module, generatedByModule);
					collect(yes, functionName, module, generatedByModule);
					collect(no, functionName, module, generatedByModule);
				case While(predicate, body, _):
					collectLambdaExpression(predicate, functionName, module, generatedByModule);
					collect(body, functionName, module, generatedByModule);
				case DoWhile(body, predicate, _):
					collect(body, functionName, module, generatedByModule);
					collectLambdaExpression(predicate, functionName, module, generatedByModule);
				case ForIn(_, _, iterable, body, _, _, _):
					collectLambdaExpression(iterable, functionName, module, generatedByModule);
					collect(body, functionName, module, generatedByModule);
				case Switch(expression, cases, defaultBranch, _, _):
					collectLambdaExpression(expression, functionName, module, generatedByModule);
					for (switchCase in cases) {
						for (pattern in switchCase.patterns)
							collectLambdaExpression(pattern, functionName, module, generatedByModule);
						var guard = switchCase.guard;
						if (guard != null)
							collectLambdaExpression(guard, functionName, module, generatedByModule);
						collect(switchCase.statements, functionName, module, generatedByModule);
					}
					collect(defaultBranch, functionName, module, generatedByModule);
			}
	}

	public static function collectExpression(expression:AstExpression, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void
		switch expression {
			case AnnotatedExpression(_, inner, _):
				collectExpression(inner, functionName, module, generatedByModule);
			case Lambda(_, body, identity, _, isInline):
				// A local inline function's body is typed where it is called, except where it is called through its closure
				// (`BodyResolution.callsThroughClosure`): its lambdas are named after either function.
				if (isInline == true && compiler.types.analysis.LocalInlineFunctions.expands(expression))
					collect(body, functionName, module, generatedByModule);
				var lambdaName = LambdaName.of(functionName, identity);
				var names:Map<String, Bool>;
				if (generatedByModule.exists(module))
					names = generatedByModule.get(module);
				else {
					names = [];
					generatedByModule.set(module, names);
				}
				names.set(lambdaName, true);
				collect(body, lambdaName, module, generatedByModule);
			case Call(_, args, _):
				for (argument in args)
					collectLambdaExpression(argument, functionName, module, generatedByModule);
			case ClosureCall(callee, args, _):
				collectLambdaExpression(callee, functionName, module, generatedByModule);
				for (argument in args)
					collectLambdaExpression(argument, functionName, module, generatedByModule);
			case MethodCall(object, _, args, _):
				collectLambdaExpression(object, functionName, module, generatedByModule);
				for (argument in args)
					collectLambdaExpression(argument, functionName, module, generatedByModule);
			case Member(object, _, _):
				collectLambdaExpression(object, functionName, module, generatedByModule);
			case Add(left, right, _), Sub(left, right, _), Mul(left, right, _), Div(left, right, _),
				Mod(left, right, _), BitAnd(left, right, _),
				BitXor(left, right, _), BitOr(left, right, _), ShiftLeft(left, right, _), ShiftRight(left, right, _),
				UnsignedShiftRight(left, right, _),
				Less(left, right, _), LessEqual(left, right, _), Greater(left, right, _), GreaterEqual(left, right, _),
				Equal(left, right, _),
				NotEqual(left, right, _):
				collectLambdaExpression(left, functionName, module, generatedByModule);
				collectLambdaExpression(right, functionName, module, generatedByModule);
			case Not(value, _), Propagate(value, _):
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case Negate(value, _):
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case And(left, right, _), Or(left, right, _):
				collectLambdaExpression(left, functionName, module, generatedByModule);
				collectLambdaExpression(right, functionName, module, generatedByModule);
			case Conditional(predicate, whenTrue, whenFalse, _):
				collectLambdaExpression(predicate, functionName, module, generatedByModule);
				collectLambdaExpression(whenTrue, functionName, module, generatedByModule);
				collectLambdaExpression(whenFalse, functionName, module, generatedByModule);
			case BlockExpression(statements, value, _):
				collect(statements, functionName, module, generatedByModule);
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case AssignmentValue(store, _):
				collect([store], functionName, module, generatedByModule);
			case ThrowExpression(value, _), Capture(_, value, _), Spread(value, _), NamedArgument(_, value, _):
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case Extractor(expression, pattern, _):
				collectLambdaExpression(expression, functionName, module, generatedByModule);
				collectLambdaExpression(pattern, functionName, module, generatedByModule);
			case Cast(value, _, _), CheckType(value, _, _), IsType(value, _, _), TextOf(value, _),
				GenericCall(value, _, _):
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case SwitchExpression(subject, cases, fallback, _):
				collectLambdaExpression(subject, functionName, module, generatedByModule);
				for (switchCase in cases) {
					for (pattern in switchCase.patterns)
						collectLambdaExpression(pattern, functionName, module, generatedByModule);
					var guard = switchCase.guard;
					if (guard != null)
						collectLambdaExpression(guard, functionName, module, generatedByModule);
					collectLambdaExpression(switchCase.result, functionName, module, generatedByModule);
				}
				var fallbackExpression = fallback;
				if (fallbackExpression != null)
					collectLambdaExpression(fallbackExpression, functionName, module, generatedByModule);
			case ObjectLiteral(fields, _):
				for (field in fields)
					collectLambdaExpression(field.value, functionName, module, generatedByModule);
			case ObjectInitializer(target, fields, _):
				collectLambdaExpression(target, functionName, module, generatedByModule);
				for (field in fields)
					collectLambdaExpression(field.value, functionName, module, generatedByModule);
			case ArrayLiteral(values, _):
				for (value in values)
					collectLambdaExpression(value, functionName, module, generatedByModule);
			case MapLiteral(entries, _):
				for (mapEntry in entries) {
					collectLambdaExpression(mapEntry.key, functionName, module, generatedByModule);
					collectLambdaExpression(mapEntry.value, functionName, module, generatedByModule);
				}
			case ArrayComprehension(_, _, iterable, predicate, value, _, _, _, _):
				collectLambdaExpression(iterable, functionName, module, generatedByModule);
				if (predicate != null)
					collectLambdaExpression(predicate, functionName, module, generatedByModule);
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case MapComprehension(_, _, iterable, predicate, key, value, _, _, _):
				collectLambdaExpression(iterable, functionName, module, generatedByModule);
				if (predicate != null)
					collectLambdaExpression(predicate, functionName, module, generatedByModule);
				collectLambdaExpression(key, functionName, module, generatedByModule);
				collectLambdaExpression(value, functionName, module, generatedByModule);
			case Range(start, rangeEnd, _):
				collectLambdaExpression(start, functionName, module, generatedByModule);
				collectLambdaExpression(rangeEnd, functionName, module, generatedByModule);
			case New(_, args, _):
				for (argument in args)
					collectLambdaExpression(argument, functionName, module, generatedByModule);
			case NewArray(_, length, _):
				collectLambdaExpression(length, functionName, module, generatedByModule);
			case NewMap(_, _, _):
			case Index(array, offset, _):
				collectLambdaExpression(array, functionName, module, generatedByModule);
				collectLambdaExpression(offset, functionName, module, generatedByModule);
			case PostfixIncrement(target, _, _):
				collectLambdaExpression(target, functionName, module, generatedByModule);
			default:
		}

	static inline function collectLambdaExpression(expression:AstExpression, functionName:String, module:String,
			generatedByModule:Map<String, Map<String, Bool>>):Void
		collectExpression(expression, functionName, module, generatedByModule);
}
