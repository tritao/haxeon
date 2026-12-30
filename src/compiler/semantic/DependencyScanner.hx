package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.NativeLayoutQueryKind;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

/** Collects qualified source dependencies referenced by syntax trees. */
class DependencyScanner {
	/** Scans all statements of `body`, walking columnar `AstBody` directly without decoding when columnar. */
	public static function scanBody(body:AstBody, dependencies:ScannedDependencies,
			?typeParameters:Array<String>):Void {
		if (body.isEmpty())
			return;
		scanColumnarBlock(body, body.rootStart, body.rootCount, dependencies, typeParameters);
	}

	/**
	 * What a `try` depends on, in either form of body: what a catch can see of a failed runtime check (ADR 0033). Without a
	 * catch, a failed check ends the program with or without one, so a program that only throws does not carry it.
	 */
	static function scanTryDependencies(dependencies:ScannedDependencies):Void
		dependencies.optional.set(StdlibNames.RUNTIME_ERROR, true);

	/** What an `async` function or lambda depends on for state-machine lowering (ADR 0045). */
	public static function scanAsyncDependencies(dependencies:ScannedDependencies):Void {
		dependencies.required.set(StdlibNames.FUTURE, true);
		dependencies.required.set(StdlibNames.FUTURE_STATE, true);
		dependencies.required.set(StdlibNames.ASYNC_TASK, true);
		dependencies.required.set(StdlibNames.OUTCOME, true);
		var references = dependencies.references;
		if (references != null) {
			references.types.set(StdlibNames.FUTURE, true);
			references.types.set(StdlibNames.FUTURE_STATE, true);
			references.types.set(StdlibNames.ASYNC_TASK, true);
			references.types.set(StdlibNames.OUTCOME, true);
			// AsyncLowerer synthesizes calls on AsyncTask / FutureState / Future that do not appear in the unlowered AST.
			references.methods.set("waitsFor", true);
			references.methods.set("start", true);
			references.methods.set("defers", true);
			references.methods.set("depth", true);
			references.methods.set("unwind", true);
			references.methods.set("resolved", true);
			references.methods.set("resolvedVoid", true);
			references.methods.set("failed", true);
		}
	}

	static function scanColumnarBlock(body:AstBody, start:Int, count:Int, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		for (i in 0...count)
			scanColumnarStmt(body, body.poolAt(start + i), dependencies, typeParameters);
	}

	static function scanColumnarStmt(body:AstBody, id:AstStmtId, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				scanColumnarStmt(body, body.stmtArg1At(id), dependencies, typeParameters);
			case SErrorStatement | SReturnVoid | SBreak | SContinue:
			case SUninitializedDeclaration:
				scanAnnotation(body.typeAt(body.stmtArg1At(id)), dependencies, typeParameters);
			case SScopedDeclaration:
				dependencies.required.set(StdlibNames.DISPOSABLE, true);
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0)
					scanAnnotation(body.typeAt(body.poolAt(~arg2)), dependencies, typeParameters);
				scanColumnarExpr(body, body.stmtArg1At(id), dependencies, typeParameters);
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0) {
					var parameters = lambdaTypeParameters(body, initId, typeParameters);
					scanAnnotation(body.typeAt(body.poolAt(~arg2)), dependencies, parameters);
				}
				scanColumnarExpr(body, initId, dependencies, typeParameters);
			case STemporaryDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var typeId = body.stmtArg2At(id);
				if (typeId >= 0) {
					var parameters = lambdaTypeParameters(body, initId, typeParameters);
					scanAnnotation(body.typeAt(typeId), dependencies, parameters);
				}
				scanColumnarExpr(body, initId, dependencies, typeParameters);
			case SAssignment:
				scanWritten(body.strings[body.stmtArg0At(id)], dependencies);
				scanColumnarExpr(body, body.stmtArg1At(id), dependencies, typeParameters);
			case STemporaryAssignment:
				scanColumnarExpr(body, body.stmtArg1At(id), dependencies, typeParameters);
			case SDeclaredAssignment:
				scanColumnarExpr(body, body.stmtArg2At(id), dependencies, typeParameters);
			case SReturn | SExpression:
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
			case SThrow:
				dependencies.optional.set(StdlibNames.EXCEPTION, true);
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
			case SDefer:
				scanColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), dependencies, typeParameters);
			case STry:
				scanTryDependencies(dependencies);
				scanColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), dependencies, typeParameters);
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							var cType = body.typeAt(c.type);
							scanAnnotation(cType, dependencies, typeParameters);
							if (!cType.match(NamedType("Dynamic")))
								dependencies.optional.set(StdlibNames.EXCEPTION, true);
							scanColumnarBlock(body, c.stmtsStart, c.stmtsCount, dependencies, typeParameters);
						}
				}
			case SIndexAssignment:
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.stmtArg1At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.stmtArg2At(id), dependencies, typeParameters);
			case SFieldAssignment:
				scanColumnarOwner(body, body.stmtArg0At(id), body.strings[body.stmtArg1At(id)], dependencies,
					typeParameters);
				scanColumnarExpr(body, body.stmtArg2At(id), dependencies, typeParameters);
			case SIncrement:
				scanWritten(body.strings[body.stmtArg0At(id)], dependencies);
			case SIf:
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					scanColumnarBlock(body, body.stmtArg1At(id), arg2, dependencies, typeParameters);
				} else {
					var meta = body.stmtArg1At(id);
					scanColumnarBlock(body, body.poolAt(meta), body.poolAt(meta + 1), dependencies, typeParameters);
					scanColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), dependencies, typeParameters);
				}
			case SWhile:
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
				scanColumnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id), dependencies, typeParameters);
			case SDoWhile:
				scanColumnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
			case SForIn:
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
				var meta = body.stmtArg1At(id);
				scanColumnarBlock(body, body.poolAt(meta + 4), body.poolAt(meta + 5), dependencies, typeParameters);
			case SSwitch:
				if (body.stmtArg2At(id) == 0)
					dependencies.optional.set(StdlibNames.UNMATCHED_VALUE, true);
				scanColumnarExpr(body, body.stmtArg0At(id), dependencies, typeParameters);
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							scanColumnarPattern(body, body.poolAt(sc.patternsStart + j), dependencies, typeParameters);
						if (sc.guardExpr != AstExprId.NONE)
							scanColumnarExpr(body, sc.guardExpr, dependencies, typeParameters);
						scanColumnarBlock(body, sc.stmtsStart, sc.stmtsCount, dependencies, typeParameters);
					}
				scanColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), dependencies, typeParameters);
			default:
		}
	}

	static function lambdaTypeParameters(body:AstBody, initId:AstExprId,
			typeParameters:Null<Array<String>>):Null<Array<String>> {
		if (body.exprKindAt(initId) != AstExprKind.KLambda)
			return typeParameters;
		var coldData = body.cold;
		var lamTable = coldData == null ? null : coldData.lambdas;
		if (lamTable == null)
			return typeParameters;
		var generic = lamTable[body.exprArg0At(initId)].generic;
		if (generic == null)
			return typeParameters;
		return typeParameters == null ? generic.parameters : typeParameters.concat(generic.parameters);
	}

	/** Scans a case pattern (`ScannedDependencies.inPattern`). */
	static function scanColumnarPattern(body:AstBody, id:AstExprId, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		var inPattern = dependencies.inPattern;
		dependencies.inPattern = true;
		scanColumnarExpr(body, id, dependencies, typeParameters);
		dependencies.inPattern = inPattern;
	}

	static function scanColumnarExpr(body:AstBody, id:AstExprId, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange | KIndex:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KExtractor:
				var inPattern = dependencies.inPattern;
				dependencies.inPattern = false;
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				dependencies.inPattern = inPattern;
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KNot | KPropagate | KAwait | KNegate | KSpread | KTextOf | KPostfixIncrement:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
			case KThrowExpression:
				dependencies.optional.set(StdlibNames.EXCEPTION, true);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
			case KCapture | KNamedArgument:
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KConditional:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprAuxAt(id), dependencies, typeParameters);
			case KBlockExpression:
				scanColumnarBlock(body, body.exprArg0At(id), body.exprArg1At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprAuxAt(id), dependencies, typeParameters);
			case KAssignmentValue:
				scanColumnarStmt(body, body.exprArg0At(id), dependencies, typeParameters);
			case KCast:
				var typeId = body.exprArg1At(id);
				if (typeId >= 0)
					scanAnnotation(body.typeAt(typeId), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
			case KCheckType | KIsType | KSafeCast:
				scanAnnotation(body.typeAt(body.exprArg1At(id)), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
			case KGenericCall:
				var tStart = body.exprArg1At(id), tCount = body.exprAuxAt(id);
				for (i in 0...tCount)
					scanAnnotation(body.typeAt(body.poolAt(tStart + i)), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
			case KSwitchExpression:
				var def:AstExprId = body.exprArg1At(id);
				if (def == AstExprId.NONE)
					dependencies.optional.set(StdlibNames.UNMATCHED_VALUE, true);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								scanColumnarPattern(body, body.poolAt(sc.patternsStart + j), dependencies,
									typeParameters);
							if (sc.guardExpr != AstExprId.NONE)
								scanColumnarExpr(body, sc.guardExpr, dependencies, typeParameters);
							scanColumnarExpr(body, sc.resultExpr, dependencies, typeParameters);
						}
				}
				if (def != AstExprId.NONE)
					scanColumnarExpr(body, def, dependencies, typeParameters);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					scanColumnarExpr(body, body.poolAt(start + i * 3 + 1), dependencies, typeParameters);
			case KObjectInitializer | KRecordUpdate:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					scanColumnarExpr(body, body.poolAt(start + i * 3 + 1), dependencies, typeParameters);
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					scanColumnarExpr(body, body.poolAt(start + i), dependencies, typeParameters);
			case KMapLiteral:
				dependencies.companionOwners.set("Map", true);
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					var base = start + i * 3;
					scanColumnarExpr(body, body.poolAt(base), dependencies, typeParameters);
					scanColumnarExpr(body, body.poolAt(base + 1), dependencies, typeParameters);
				}
			case KArrayComprehension:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					scanColumnarExpr(body, cond, dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KMapComprehension:
				dependencies.companionOwners.set("Map", true);
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					scanColumnarExpr(body, cond, dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
				scanColumnarExpr(body, body.poolAt(meta + 3), dependencies, typeParameters);
			case KMember:
				var member = body.strings[body.exprArg1At(id)];
				scanEnumValueTool(member, dependencies);
				scanColumnarOwner(body, body.exprArg0At(id), member, dependencies, typeParameters);
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				var builtin = compiler.runtime.BuiltinMethods.staticOfPath(name);
				if (builtin != null) {
					builtinStatic(builtin, dependencies);
				} else {
					referenced(name, dependencies);
					scanQualifiedDependency(name, dependencies);
					if (!name.contains(".") && isTypeName(name))
						scanTypeValue(name, dependencies, typeParameters);
				}
			case KMethodCall:
				var name = body.strings[body.exprArg1At(id)];
				var references = dependencies.references;
				if (references != null)
					references.methods.set(name, true);
				scanLibraryMethod(name, dependencies);
				scanColumnarOwner(body, body.exprArg0At(id), name, dependencies, typeParameters);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						scanColumnarExpr(body, body.poolAt(aStart + i), dependencies, typeParameters);
				}
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				var receiver = compiler.runtime.BuiltinMethods.staticReceiverOf(name),
					builtin = receiver == null ? compiler.runtime.BuiltinMethods.staticOfPath(name) : null;
				if (receiver != null) {
					builtinStatic(receiver, dependencies);
					scanLibraryMethod(QualifiedName.last(name), dependencies);
				} else if (builtin != null) {
					builtinStatic(builtin, dependencies);
				} else {
					for (module in compiler.runtime.BuiltinMethods.modulesGivingLastOf(name))
						dependencies.optional.set(module, true);
					var dot = name.findLast(".");
					if (dot != null && dot != name.startIndex())
						scanEnumValueTool(name.slice(name.indexAfter(dot)), dependencies);
					else if (dot == null && !dependencies.inPattern && isTypeName(name))
						scanTypeValue(name, dependencies, typeParameters);
					referenced(name, dependencies);
					addQualifiedOwner(name, dependencies.required);
				}
				var aStart = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var aCount = aux >= 0 ? aux >>> 1 : body.poolAt(~aux);
				for (i in 0...aCount)
					scanColumnarExpr(body, body.poolAt(aStart + i), dependencies, typeParameters);
			case KClosureCall:
				scanColumnarExpr(body, body.exprArg0At(id), dependencies, typeParameters);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					scanColumnarExpr(body, body.poolAt(aStart + i), dependencies, typeParameters);
			case KNew:
				var typeName = body.strings[body.exprArg0At(id)];
				dependencies.required.set(typeName, true);
				mentionedIn(dependencies).set(typeName, true);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					scanColumnarExpr(body, body.poolAt(aStart + i), dependencies, typeParameters);
			case KNewGeneric:
				var typeName = body.strings[body.exprArg0At(id)];
				dependencies.required.set(typeName, true);
				mentionedIn(dependencies).set(typeName, true);
				var meta = body.exprArg1At(id);
				var tStart = body.poolAt(meta), tCount = body.poolAt(meta + 1);
				for (i in 0...tCount)
					scanAnnotation(body.typeAt(body.poolAt(tStart + i)), dependencies, typeParameters);
				var aStart = body.poolAt(meta + 2), aCount = body.poolAt(meta + 3);
				for (i in 0...aCount)
					scanColumnarExpr(body, body.poolAt(aStart + i), dependencies, typeParameters);
			case KNewArray:
				scanAnnotation(body.typeAt(body.exprArg0At(id)), dependencies, typeParameters);
				scanColumnarExpr(body, body.exprArg1At(id), dependencies, typeParameters);
			case KNativeLayoutQuery:
				scanLayoutQuery(AstBody.decodeNativeLayoutQueryKind(body.exprArg0At(id)), dependencies);
				scanAnnotation(body.typeAt(body.exprArg1At(id)), dependencies, typeParameters);
			case KKeyPathLiteral:
				var root = body.typeAt(body.exprArg0At(id));
				switch root {
					case NamedType(name):
						var candidate = name;
						while (!candidate.isEmpty()) {
							dependencies.optional.set(candidate, true);
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default:
						scanType(root, dependencies.required, dependencies.companionOwners, typeParameters,
							mentionedIn(dependencies));
				}
			case KNewMap:
				var key = body.typeAt(body.exprArg0At(id));
				var value = body.typeAt(body.exprArg1At(id));
				if (mayUseObjectMap(key, null))
					dependencies.companionOwners.set("Map", true);
				scanAnnotation(key, dependencies, typeParameters);
				scanAnnotation(value, dependencies, typeParameters);
			case KLambda:
				var coldData = body.cold;
				var lamTable = coldData == null ? null : coldData.lambdas;
				if (lamTable != null) {
					var lam = lamTable[body.exprArg0At(id)];
					if (AstBody.decodeOptBool(lam.isAsync) == true)
						scanAsyncDependencies(dependencies);
					var generic = lam.generic;
					if (generic != null) {
						typeParameters = typeParameters == null
							? generic.parameters : typeParameters.concat(generic.parameters);
						for (constraint in generic.constraints)
							scanAnnotation(constraint.type, dependencies, typeParameters);
					}
					for (argument in lam.arguments)
						scanAnnotation(body.typeAt(argument.type), dependencies, typeParameters);
				}
				scanColumnarBlock(body, body.exprArg1At(id), body.exprAuxAt(id), dependencies, typeParameters);
			case KQuantityLiteral:
				var references = dependencies.references;
				if (references != null)
					references.methods.set("$unit:" + body.strings[body.exprArg1At(id)], true);
			default:
		}
	}

	static function scanColumnarOwner(body:AstBody, objectId:AstExprId, member:String,
			dependencies:ScannedDependencies, typeParameters:Null<Array<String>>):Void {
		if (body.exprKindAt(objectId) == AstExprKind.KVariable) {
			var owner = body.strings[body.exprArg0At(objectId)];
			var builtin = compiler.runtime.BuiltinMethods.staticOfPath(owner)
				?? compiler.runtime.BuiltinMethods.staticOf(owner, member);
			if (builtin != null) {
				builtinStatic(builtin, dependencies);
			} else if ((owner.contains(".") && !owner.startsWith(".")) || isTypeName(owner)) {
				referenced(owner + "." + member, dependencies);
				scanQualifiedDependency(owner, dependencies);
			} else {
				scanColumnarExpr(body, objectId, dependencies, typeParameters);
			}
		} else {
			scanColumnarExpr(body, objectId, dependencies, typeParameters);
		}
	}
	public static function scanStatement(s:AstStatement, dependencies:ScannedDependencies,
			?typeParameters:Array<String>):Void
		switch s {
			case AnnotatedStatement(_, inner, _):
				scanStatement(inner, dependencies, typeParameters);
			case ErrorStatement(_):
			case UninitializedDeclaration(_, type, _, _):
				scanAnnotation(type, dependencies, typeParameters);
			case ScopedDeclaration(_, type, e, _, _):
				dependencies.required.set(StdlibNames.DISPOSABLE, true);
				if (type != null)
					scanAnnotation(type, dependencies, typeParameters);
				scanExpression(e, dependencies, typeParameters);
			case VarDeclaration(_, type, e, _, _), TemporaryDeclaration(_, type, e, _):
				// A type written only in the annotation still has to be loaded.
				if (type != null) {
					var parameters = switch e {
						case Lambda(_, _, _, _, _, _, generic) if (generic != null):
							typeParameters == null ? generic.parameters : typeParameters.concat(generic.parameters);
						default: typeParameters;
					};
					scanAnnotation(type, dependencies, parameters);
				}
				scanExpression(e, dependencies, typeParameters);
			case Assignment(name, e, _):
				scanWritten(name, dependencies);
				scanExpression(e, dependencies, typeParameters);
			case TemporaryAssignment(_, e, _), DeclaredAssignment(_, _, e, _), Return(e, _):
				scanExpression(e, dependencies, typeParameters);
			case Throw(e, _):
				dependencies.optional.set(StdlibNames.EXCEPTION, true);
				scanExpression(e, dependencies, typeParameters);
			case Defer(body, _):
				for (statement in body)
					scanStatement(statement, dependencies, typeParameters);
			case Try(tryBranch, catches, _):
				scanTryDependencies(dependencies);
				for (x in tryBranch)
					scanStatement(x, dependencies, typeParameters);
				for (catchClause in catches) {
					scanAnnotation(catchClause.type, dependencies, typeParameters);
					// A typed catch tests what haxe.Exception's catch helpers make of the thrown value (TypedCatchSubject),
					// when the standard library has them.
					if (!catchClause.type.match(NamedType("Dynamic")))
						dependencies.optional.set(StdlibNames.EXCEPTION, true);
					for (x in catchClause.statements)
						scanStatement(x, dependencies, typeParameters);
				}
			case IndexAssignment(array, offset, e, _):
				scanExpression(array, dependencies, typeParameters);
				scanExpression(offset, dependencies, typeParameters);
				scanExpression(e, dependencies, typeParameters);
			case FieldAssignment(object, member, e, _):
				scanOwner(object, member, dependencies, typeParameters);
				scanExpression(e, dependencies, typeParameters);
			case ReturnVoid(_):
			case Break(_), Continue(_):
			case Increment(name, _, _):
				scanWritten(name, dependencies);
			case If(c, y, n, _):
				scanExpression(c, dependencies, typeParameters);
				for (x in y)
					scanStatement(x, dependencies, typeParameters);
				for (x in n)
					scanStatement(x, dependencies, typeParameters);
			case While(c, b, _):
				scanExpression(c, dependencies, typeParameters);
				for (x in b)
					scanStatement(x, dependencies, typeParameters);
			case DoWhile(b, c, _):
				for (x in b)
					scanStatement(x, dependencies, typeParameters);
				scanExpression(c, dependencies, typeParameters);
			case ForIn(_, _, iterable, b, _, _, _):
				scanExpression(iterable, dependencies, typeParameters);
				for (x in b)
					scanStatement(x, dependencies, typeParameters);
			case Switch(expression, cases, defaultBranch, hasDefault, _):
				// A switch without a default may cover a closed set, whose implicit default throws an UnmatchedValue.
				if (!hasDefault)
					dependencies.optional.set(StdlibNames.UNMATCHED_VALUE, true);
				scanExpression(expression, dependencies, typeParameters);
				for (switchCase in cases) {
					for (pattern in switchCase.patterns)
						scanPattern(pattern, dependencies, typeParameters);
					var guard = switchCase.guard;
					if (guard != null)
						scanExpression(guard, dependencies, typeParameters);
					for (x in switchCase.statements)
						scanStatement(x, dependencies, typeParameters);
				}
				for (x in defaultBranch)
					scanStatement(x, dependencies, typeParameters);
			case Expression(e, _):
				scanExpression(e, dependencies, typeParameters);
		}

	/** Scans a case pattern (`ScannedDependencies.inPattern`). */
	static function scanPattern(pattern:AstExpression, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		var inPattern = dependencies.inPattern;
		dependencies.inPattern = true;
		scanExpression(pattern, dependencies, typeParameters);
		dependencies.inPattern = inPattern;
	}

	public static function scanExpression(e:AstExpression, dependencies:ScannedDependencies,
			?typeParameters:Array<String>):Void
		switch e {
			case AnnotatedExpression(_, inner, _):
				scanExpression(inner, dependencies, typeParameters);
			case Add(a, b, _):
				scanExpression(a, dependencies, typeParameters);
				scanExpression(b, dependencies, typeParameters);
			case Sub(a, b, _), Mul(a, b, _), Div(a, b, _), Mod(a, b, _), BitAnd(a, b, _), BitXor(a, b, _),
				BitOr(a, b, _), ShiftLeft(a, b, _),
				ShiftRight(a, b, _), UnsignedShiftRight(a, b, _), Less(a, b, _), LessEqual(a, b, _), Greater(a, b, _),
				GreaterEqual(a, b, _), Equal(a, b, _),
				NotEqual(a, b, _):
				scanExpression(a, dependencies, typeParameters);
				scanExpression(b, dependencies, typeParameters);
			case Not(value, _), Propagate(value, _), Await(value, _):
				scanExpression(value, dependencies, typeParameters);
			case Negate(value, _):
				scanExpression(value, dependencies, typeParameters);
			case And(left, right, _), Or(left, right, _):
				scanExpression(left, dependencies, typeParameters);
				scanExpression(right, dependencies, typeParameters);
			case Conditional(predicate, whenTrue, whenFalse, _):
				scanExpression(predicate, dependencies, typeParameters);
				scanExpression(whenTrue, dependencies, typeParameters);
				scanExpression(whenFalse, dependencies, typeParameters);
			case BlockExpression(statements, value, _):
				for (statement in statements)
					scanStatement(statement, dependencies, typeParameters);
				scanExpression(value, dependencies, typeParameters);
			case AssignmentValue(store, _):
				scanStatement(store, dependencies, typeParameters);
			case ThrowExpression(value, _):
				dependencies.optional.set(StdlibNames.EXCEPTION, true);
				scanExpression(value, dependencies, typeParameters);
			case Capture(_, value, _), Spread(value, _), NamedArgument(_, value, _):
				scanExpression(value, dependencies, typeParameters);
			case Extractor(expression, pattern, _):
				var inPattern = dependencies.inPattern;
				dependencies.inPattern = false;
				scanExpression(expression, dependencies, typeParameters);
				dependencies.inPattern = inPattern;
				scanExpression(pattern, dependencies, typeParameters);
			case Cast(value, type, _):
				if (type != null)
					scanAnnotation(type, dependencies, typeParameters);
				scanExpression(value, dependencies, typeParameters);
			case TextOf(value, _):
				scanExpression(value, dependencies, typeParameters);
			case CheckType(value, type, _), IsType(value, type, _), SafeCast(value, type, _):
				scanAnnotation(type, dependencies, typeParameters);
				scanExpression(value, dependencies, typeParameters);
			case GenericCall(written, typeArguments, _):
				for (type in typeArguments)
					scanAnnotation(type, dependencies, typeParameters);
				scanExpression(written, dependencies, typeParameters);
			case SwitchExpression(subject, cases, fallback, _):
				if (fallback == null)
					dependencies.optional.set(StdlibNames.UNMATCHED_VALUE, true);
				scanExpression(subject, dependencies, typeParameters);
				for (switchCase in cases) {
					for (pattern in switchCase.patterns)
						scanPattern(pattern, dependencies, typeParameters);
					var guard = switchCase.guard;
					if (guard != null)
						scanExpression(guard, dependencies, typeParameters);
					scanExpression(switchCase.result, dependencies, typeParameters);
				}
				var fallbackExpression = fallback;
				if (fallbackExpression != null)
					scanExpression(fallbackExpression, dependencies, typeParameters);
			case ObjectLiteral(fields, _):
				for (field in fields)
					scanExpression(field.value, dependencies, typeParameters);
			case ObjectInitializer(target, fields, _):
				scanExpression(target, dependencies, typeParameters);
				for (field in fields)
					scanExpression(field.value, dependencies, typeParameters);
			case ArrayLiteral(values, _):
				for (value in values)
					scanExpression(value, dependencies, typeParameters);
			case MapLiteral(entries, _):
				dependencies.companionOwners.set("Map", true);
				for (mapEntry in entries) {
					scanExpression(mapEntry.key, dependencies, typeParameters);
					scanExpression(mapEntry.value, dependencies, typeParameters);
				}
			case ArrayComprehension(_, _, iterable, predicate, value, _, _, _, _):
				scanExpression(iterable, dependencies, typeParameters);
				if (predicate != null)
					scanExpression(predicate, dependencies, typeParameters);
				scanExpression(value, dependencies, typeParameters);
			case MapComprehension(_, _, iterable, predicate, key, value, _, _, _):
				dependencies.companionOwners.set("Map", true);
				scanExpression(iterable, dependencies, typeParameters);
				if (predicate != null)
					scanExpression(predicate, dependencies, typeParameters);
				scanExpression(key, dependencies, typeParameters);
				scanExpression(value, dependencies, typeParameters);
			case Range(start, rangeEnd, _):
				scanExpression(start, dependencies, typeParameters);
				scanExpression(rangeEnd, dependencies, typeParameters);
			case Index(array, offset, _):
				scanExpression(array, dependencies, typeParameters);
				scanExpression(offset, dependencies, typeParameters);
			case PostfixIncrement(target, _, _):
				scanExpression(target, dependencies, typeParameters);
			case QuantityLiteral(_, suffix, _):
				var references = dependencies.references;
				if (references != null)
					references.methods.set("$unit:" + suffix, true);
			case Member(object, member, _):
				scanEnumValueTool(member, dependencies);
				scanOwner(object, member, dependencies, typeParameters);
			case Variable(name, _):
				var builtin = compiler.runtime.BuiltinMethods.staticOfPath(name);
				if (builtin != null) {
					builtinStatic(builtin, dependencies);
				} else {
					referenced(name, dependencies);
					scanQualifiedDependency(name, dependencies);
					// A type named as a value (`Std.isOfType(x, Lonely)`, `var c = Lonely`) may be named nowhere else.
					if (!name.contains(".") && isTypeName(name))
						scanTypeValue(name, dependencies, typeParameters);
				}
			case MethodCall(object, name, args, _):
				var references = dependencies.references;
				if (references != null)
					references.methods.set(name, true);
				scanLibraryMethod(name, dependencies);
				scanOwner(object, name, dependencies, typeParameters);
				for (a in args)
					scanExpression(a, dependencies, typeParameters);
			case Call(name, args, _):
				// A built-in type's static called (`Int.parse(text)`), or a method of one (`Int.MIN.abs()`), which the canonical
				// program calls on the value.
				var receiver = compiler.runtime.BuiltinMethods.staticReceiverOf(name),
					builtin = receiver == null ? compiler.runtime.BuiltinMethods.staticOfPath(name) : null;
				if (receiver != null) {
					builtinStatic(receiver, dependencies);
					scanLibraryMethod(QualifiedName.last(name), dependencies);
				} else if (builtin != null) {
					builtinStatic(builtin, dependencies);
				} else {
					for (module in compiler.runtime.BuiltinMethods.modulesGivingLastOf(name))
						dependencies.optional.set(module, true);
					var dot = name.findLast(".");
					if (dot != null && dot != name.startIndex())
						scanEnumValueTool(name.slice(name.indexAfter(dot)), dependencies);
					else if (dot == null && !dependencies.inPattern && isTypeName(name))
						scanTypeValue(name, dependencies, typeParameters);
					referenced(name, dependencies);
					addQualifiedOwner(name, dependencies.required);
				}
				for (a in args)
					scanExpression(a, dependencies, typeParameters);
			case ClosureCall(callee, args, _):
				scanExpression(callee, dependencies, typeParameters);
				for (a in args)
					scanExpression(a, dependencies, typeParameters);
			case New(typeName, args, _), NewGeneric(typeName, _, args, _):
				dependencies.required.set(typeName, true);
				mentionedIn(dependencies).set(typeName, true);
				switch e {
					case NewGeneric(_, typeArguments, _, _):
						for (type in typeArguments)
							scanAnnotation(type, dependencies, typeParameters);
					default:
				}
				for (a in args)
					scanExpression(a, dependencies, typeParameters);
			case NewArray(element, length, _):
				scanAnnotation(element, dependencies, typeParameters);
				scanExpression(length, dependencies, typeParameters);
			// A type position, as an annotation is: `sizeof<CLong>()` names a native scalar, no module.
			case NativeLayoutQuery(kind, type, _, _):
				scanLayoutQuery(kind, dependencies);
				scanAnnotation(type, dependencies, typeParameters);
			case KeyPathLiteral(root, _, _):
				// The parser cannot yet distinguish a qualified root from its field suffix.
				// Load existing source prefixes; the typer diagnoses an unresolved root.
				switch root {
					case NamedType(name):
						var candidate = name;
						while (!candidate.isEmpty()) {
							dependencies.optional.set(candidate, true);
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default: scanType(root, dependencies.required, dependencies.companionOwners, typeParameters,
						mentionedIn(dependencies));
				}
			case NewMap(key, value, _):
				if (mayUseObjectMap(key, null))
					dependencies.companionOwners.set("Map", true);
				scanAnnotation(key, dependencies, typeParameters);
				scanAnnotation(value, dependencies, typeParameters);
			case Lambda(arguments, statements, _, _, _, _, generic, isAsync):
				if (isAsync == true)
					scanAsyncDependencies(dependencies);
				if (generic != null) {
					typeParameters = typeParameters == null
						? generic.parameters : typeParameters.concat(generic.parameters);
					for (constraint in generic.constraints)
						scanAnnotation(constraint.type, dependencies, typeParameters);
				}
				// Local functions and anonymous functions are lambdas; modules referenced only inside their bodies are dependencies
				// too. An argument's type is an annotation, as a variable's is: a module when one has its name (`Dynamic` is none).
				for (argument in arguments)
					if (argument.type != null)
						scanAnnotation(argument.type, dependencies, typeParameters);
				for (statement in statements)
					scanStatement(statement, dependencies, typeParameters);
			default:
		}

	/**
	 * The object of `object.member`: a qualified name there is a type whose static `member` is read or called (`File.read`),
	 * which is a reference to the member, not a use of the type as a value.
	 */
	static function scanOwner(object:AstExpression, member:String, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void
		switch object {
			case Variable(owner, _):
				// A built-in type's static whose member is read (`Int.MIN.abs()`), or the static itself (`Int.MAX`).
				var builtin = compiler.runtime.BuiltinMethods.staticOfPath(owner)
					?? compiler.runtime.BuiltinMethods.staticOf(owner, member);
				if (builtin != null) {
					builtinStatic(builtin, dependencies);
				} else if ((owner.contains(".") && !owner.startsWith(".")) || isTypeName(owner)) {
					referenced(owner + "." + member, dependencies);
					scanQualifiedDependency(owner, dependencies);
				} else {
					scanExpression(object, dependencies, typeParameters);
				}
			default:
				scanExpression(object, dependencies, typeParameters);
		}

	/**
	 * A built-in type's static (`Int.MAX`), named by its module's member `path`: the module, which the canonical program names
	 * in its place (`BuiltinMethods.staticOf`), and no module of the type's name.
	 */
	static function builtinStatic(path:String, dependencies:ScannedDependencies):Void {
		dependencies.required.set(compiler.core.QualifiedName.parentOrEmpty(path), true);
		referenced(path, dependencies);
		// The stdlib may implement it in Haxe (`runtime.StringCodes.fromCharCode`).
		if (path == StdlibNames.STRING_FROM_CHAR_CODE)
			dependencies.optional.set(StdlibNames.STRING_CODES, true);
	}

	/** `typeInfo<T>()` calls the module that makes descriptors; the other queries are constants. */
	static inline function scanLayoutQuery(kind:NativeLayoutQueryKind, dependencies:ScannedDependencies):Void
		if (kind == TypeInfo)
			dependencies.optional.set(StdlibNames.TYPE_INFO, true);

	static inline function isTypeName(name:String):Bool {
		var first = name.isEmpty() ? -1 : name.codePointAt(name.startIndex());
		return first >= 65 && first <= 90;
	}

	/**
	 * A call that may be a built-in type's method the stdlib writes in Haxe loads that module when the build has it
	 * (`BuiltinMethods`): the names are common ones (`find`, `count`), which a program's own types declare too, so a build
	 * without the standard library does not miss it.
	 */
	static function scanLibraryMethod(methodName:String, dependencies:ScannedDependencies):Void {
		for (module in compiler.runtime.BuiltinMethods.modulesGiving(methodName))
			dependencies.optional.set(module, true);
		scanEnumValueTool(methodName, dependencies);
	}

	/** A call or read of a name every enum value has as an extension (`haxe.EnumValueTools`) loads them when the build has them. */
	static function scanEnumValueTool(name:String, dependencies:ScannedDependencies):Void
		if (StdlibNames.ENUM_VALUE_TOOL_NAMES.indexOf(name) >= 0)
			dependencies.optional.set(StdlibNames.ENUM_TOOLS, true);

	/**
	 * A name written to: a type's static (`Counter.total = 1`) needs the type's module, as reading it does. It is taken when there
	 * is one, as the name may be a local's, which typing tells.
	 */
	static function scanWritten(name:String, dependencies:ScannedDependencies):Void {
		referenced(name, dependencies);
		addQualifiedOwner(name, dependencies.optional);
	}

	static function scanQualifiedDependency(name:String, dependencies:ScannedDependencies):Void {
		addQualifiedOwner(name, dependencies.required);
	}

	/** Like `scanType`, for names that count as dependencies only when they name a source module. */
	static function scanAnnotation(type:AstType, dependencies:ScannedDependencies, ?typeParameters:Array<String>):Void {
		scanType(type, dependencies.optional, dependencies.companionOwners, typeParameters, mentionedIn(dependencies));
	}

	/** Where a type written in a body is recorded: with the body's references when the scan is asked for them. */
	static inline function mentionedIn(dependencies:ScannedDependencies):Map<String, Bool> {
		var references = dependencies.references;
		return references == null ? dependencies.writtenTypes : references.types;
	}

	/** A name read as a value that may be a type's (`var c = Lonely`), which is written nowhere a type alone can stand. */
	static function scanTypeValue(name:String, dependencies:ScannedDependencies,
			typeParameters:Null<Array<String>>):Void {
		var references = dependencies.references;
		scanType(NamedType(name), dependencies.optional, dependencies.companionOwners, typeParameters,
			references == null ? null : references.types);
	}

	/** Records a qualified name a body calls or reads, when its references are asked for. */
	static inline function referenced(name:String, dependencies:ScannedDependencies):Void {
		var references = dependencies.references;
		if (references != null)
			references.names.set(name, true);
	}

	/** Records the types `type` names in `names`, and in `mentioned` too when a body's references are asked for. */
	public static function scanType(type:AstType, names:Null<Map<String, Bool>>,
			companionOwners:Null<Map<String, Bool>>,
			?typeParameters:Array<String>, ?mentioned:Map<String, Bool>):Void
		switch type {
			case NamedType(name):
				if (typeParameters == null || typeParameters.indexOf(name) < 0) {
					if (names != null)
						names.set(name, true);
					if (mentioned != null)
						mentioned.set(name, true);
				}
			case NativeAbstractType(declaration, _):
				if (typeParameters == null || typeParameters.indexOf(declaration) < 0) {
					if (names != null)
						names.set(declaration, true);
					if (mentioned != null)
						mentioned.set(declaration, true);
				}
			case AppliedType(name, arguments):
				if (name == "KeyValueIterable" && companionOwners != null)
					companionOwners.set(name, true);
				if (name != "KeyPath" && name != "WritableKeyPath"
					&& (typeParameters == null || typeParameters.indexOf(name) < 0)) {
					if (names != null)
						names.set(name, true);
					if (mentioned != null)
						mentioned.set(name, true);
				}
				for (argument in arguments)
					scanType(argument, names, companionOwners, typeParameters, mentioned);
			case ArrayType(element) | NullableType(element):
				scanType(element, names, companionOwners, typeParameters, mentioned);
			case MapType(key, value):
				if (companionOwners != null && mayUseObjectMap(key, typeParameters))
					companionOwners.set("Map", true);
				scanType(key, names, companionOwners, typeParameters, mentioned);
				scanType(value, names, companionOwners, typeParameters, mentioned);
			case FunctionType(arguments, result, _):
				for (argument in arguments)
					scanType(argument, names, companionOwners, typeParameters, mentioned);
				scanType(result, names, companionOwners, typeParameters, mentioned);
			case AnonymousType(fields):
				for (field in fields) {
					if (field.name == "keyValueIterator" && companionOwners != null)
						companionOwners.set("KeyValueIterable", true);
					scanType(field.type, names, companionOwners, typeParameters, mentioned);
				}
			case _:
		}

	/**
	 * Only a nominal reference key or a structure, which compares by identity, can select ObjectMap. Generic constructors scan
	 * without excluding their parameters.
	 */
	public static function mayUseObjectMap(key:AstType, ?parameters:Array<String>):Bool
		return switch key {
			case NamedType(name), AppliedType(name, _):
				name != "Int" && name != "String" && (parameters == null || parameters.indexOf(name) < 0);
			case AnonymousType(_): true;
			default: false;
		};

	static function addQualifiedOwner(name:String, modules:Map<String, Bool>):Void {
		var bytes = name.utf8Bytes(), length = bytes.length, segmentStart = 0, hasSeparator = false;
		for (cursor in 0...length)
			if (bytes.get(cursor) == 46) {
				hasSeparator = true;
				break;
			}
		if (!hasSeparator)
			return;
		for (cursor in 0...length + 1)
			if (cursor == length || bytes.get(cursor) == 46) {
				if (cursor > segmentStart) {
					var first = bytes.get(segmentStart);
					if (first >= 65 && first <= 90) {
						modules.set(cursor == length ? name : name.slice(name.startIndex(), bytes.textIndex(cursor)),
							true);
						return;
					}
				}
				segmentStart = cursor + 1;
			}
	}
}
