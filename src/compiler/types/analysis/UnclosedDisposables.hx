package compiler.types.analysis;

import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.semantic.GeneratedNames;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstPredicates;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.UnclosedDisposable;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.typing.MissingMember;
import compiler.types.typing.TypingContext;
import compiler.types.typing.TypingSession;

/**
 * Finds local variables initialized from freshly constructed/owned `std.Disposable` values that are never disposed
 * (`dispose()` / `close()`, including inside `defer` or `scoped var`) and never escape (returned, stored in a field,
 * array, map, object, enum, aliased to another local, thrown, captured by a lambda, or passed as an argument to a call
 * or constructor).
 *
 * `haxeon lint --only unclosed-disposable` reports these conservatively so ownership transfer, returns, field storage,
 * borrowed locals (`var s = this.session;`), and deferred cleanup never produce false positives.
 *
 * A call is taken to give its caller what it returns, unless the method, or the property it reads, is marked `@:borrowed`,
 * there or where a base class or an interface declares it, or the local function it calls is. A cast or downcast is the same
 * handle as its operand: a borrowed one stays borrowed. A local holding a downcast of another local, or a disposable read
 * from a field of one, is a view of it: disposing of the view, or letting it escape, settles its owner too, as passing
 * `owner.field` on directly does.
 */
class UnclosedDisposables {
	static final DISPOSABLE_ID = DeclarationId.of(StdlibNames.DISPOSABLE);

	/** The names of the temporaries `Std.downcast` holds its operand in (`BuiltinFunctionCalls`). */
	static inline final DOWNCAST_TEMPORARY = "$downcast:";

	/** Scans `body` (already monomorph-settled) and appends any unclosed disposable locals to `out`. */
	public static function inBody(session:TypingSession, body:TypedBody, context:TypingContext,
			out:Array<UnclosedDisposable>):Void {
		if (!holdsFreshObject(body) || !session.declarations.interfaces.exists(StdlibNames.DISPOSABLE))
			return;
		var candidates:Array<{
			localText:String,
			sourceName:String,
			initializer:TypedExprId,
			typeName:String,
			span:compiler.core.Source.SourceSpan
		}> = [];
		var safeLocal:Map<String, Bool> = [], safeCaptured:Map<String, Bool> = [];
		var disposableType = TInstance(NominalKind.Interface, DISPOSABLE_ID, []);
		// Each local that is a view of another, with that one.
		var views:Array<{view:String, owner:String}> = [];
		var markEscaped:(TypedExprId) -> Void = _ -> {};
		var markEscapedExcept:(TypedExprId, Null<String>, Null<String>) -> Void = (_, _, _) -> {};

		function isDisposeOrClose(method:String):Bool
			return method == "dispose" || method == "close"
				|| StringTools.endsWith(method, ".dispose")
				|| StringTools.endsWith(method, ".close");

		// The local `rawId` is a view of: a downcast of it, or a disposable read from a member of it that is not `@:borrowed`.
		function viewedLocal(rawId:TypedExprId):Null<String> {
			var id = unwrap(body, rawId), viewed = false, members:Array<TypedExprId> = [];
			while (id != TypedExprId.NONE) {
				var operand = downcastOperand(body, id);
				if (operand == TypedExprId.NONE)
					switch body.exprKindAt(id) {
						case KLocal:
							var text = body.locals[body.exprArg0At(id)].text;
							return (viewed && text != "this"
								&& !Lambda.exists(members, member -> isBorrowed(session, body, member))) ? text : null;
						case KField | KMethodCall if (body.exprKindAt(id) == KField || isGetterCall(body, id)):
							if (members.length == 0
								&& disposableElement(session, body.types[body.exprTypeAt(id)], disposableType) == null)
								return null;
							members.push(id);
							operand = body.exprArg0At(id);
						default:
							return null;
					}
				viewed = true;
				id = unwrap(body, operand);
			}
			return null;
		}

		function markReceiverDisposed(rawId:TypedExprId):Void {
			var owner = viewedLocal(rawId);
			if (owner != null)
				safeLocal.set(owner, true);
			var id = unwrapView(body, rawId);
			switch body.exprKindAt(id) {
				case KLocal:
					safeLocal.set(body.locals[body.exprArg0At(id)].text, true);
				case KCaptured:
					safeCaptured.set(body.strings[body.exprArg0At(id)], true);
				default:
			}
		}

		markEscapedExcept = (rawId:TypedExprId, ignoreLocal:Null<String>, ignoreCaptured:Null<String>) -> {
			if (rawId == TypedExprId.NONE)
				return;
			var owner = viewedLocal(rawId);
			if (owner != null) {
				if (owner != ignoreLocal)
					safeLocal.set(owner, true);
				return;
			}
			var id = unwrap(body, rawId, false), operand = downcastOperand(body, id);
			if (operand != TypedExprId.NONE) {
				markEscapedExcept(operand, ignoreLocal, ignoreCaptured);
				return;
			}
			switch body.exprKindAt(id) {
				case KLocal:
					var text = body.locals[body.exprArg0At(id)].text;
					if (text != ignoreLocal)
						safeLocal.set(text, true);
				case KCaptured:
					var name = body.strings[body.exprArg0At(id)];
					if (name != ignoreCaptured)
						safeCaptured.set(name, true);
				case KConditional:
					markEscapedExcept(body.exprArg1At(id), ignoreLocal, ignoreCaptured);
					markEscapedExcept(body.exprAuxAt(id), ignoreLocal, ignoreCaptured);
				case KBlockExpression:
					markEscapedExcept(body.exprAuxAt(id), ignoreLocal, ignoreCaptured);
				case KSwitchExpression:
					var meta = body.exprAuxAt(id);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (meta >= 0 && caseTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (i in 0...cCount)
							markEscapedExcept(caseTable[cStart + i].resultExpr, ignoreLocal, ignoreCaptured);
					}
					var def = body.exprArg1At(id);
					if (def != TypedExprId.NONE)
						markEscapedExcept(def, ignoreLocal, ignoreCaptured);
				case KArrayLiteral | KTuple:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KObjectLiteral:
					var meta = body.exprAuxAt(id);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KMapLiteral:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count) {
						markEscaped(body.poolAt(start + i * 2));
						markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KEnumConstruct:
					var meta = body.exprAuxAt(id);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KThrowExpression | KNoReturn | KEnumDynamicBox | KEnumDynamicView:
					markEscaped(body.exprArg0At(id));
				case KParameterOperation:
					var start = body.exprArg1At(id), count = body.exprAuxAt(id);
					for (i in 0...count)
						markEscapedExcept(body.poolAt(start + i), ignoreLocal, ignoreCaptured);
				case KArrayPush | KArrayUnshift:
					markEscaped(body.exprArg1At(id));
				default:
			}
		};

		markEscaped = (id:TypedExprId) -> markEscapedExcept(id, null, null);

		body.walk(stmtId -> {
			switch body.stmtKindAt(stmtId) {
				case SVar:
					var local = body.locals[body.stmtArg0At(stmtId)];
					var initId:TypedExprId = body.stmtArg1At(stmtId);
					// The downcast around this temporary says what becomes of its operand.
					if (StringTools.startsWith(local.text, DOWNCAST_TEMPORARY))
						return;
					var owner = viewedLocal(initId);
					if (owner == null)
						markEscapedExcept(initId, local.text, null);
					else
						views.push({view: local.text, owner: owner});
					var sourceName = local.sourceName;
					var span = body.decodeStmtSpan(stmtId);
					if (sourceName == null || sourceName == "_" || StringTools.startsWith(sourceName, "__")
						|| StringTools.startsWith(sourceName, "$") || span.generatedReason != null
						|| (span.start == 0 && span.end == 0) || context.isBorrowedLocal(span.start))
						return;
					var elementType = disposableElement(session, body.types[body.exprTypeAt(initId)], disposableType);
					if (elementType != null && isFreshOwned(body, initId))
						candidates.push({
							localText: local.text,
							sourceName: sourceName,
							initializer: initId,
							typeName: MissingMember.haxeType(elementType),
							span: span
						});
				case SAssign:
					var local = body.locals[body.stmtArg0At(stmtId)];
					markEscapedExcept(body.stmtArg1At(stmtId), local.text, null);
				case SCapturedAssign:
					var name = body.strings[body.stmtArg0At(stmtId)];
					markEscapedExcept(body.stmtArg1At(stmtId), null, name);
				case SFieldAssign | SStaticFieldAssign | SIndexAssign | SMapAssign:
					markEscaped(body.stmtArg2At(stmtId));
				case SReturn | SThrow:
					markEscaped(body.stmtArg0At(stmtId));
				default:
			}
		}, exprId -> {
			switch body.exprKindAt(exprId) {
				case KMethodCall:
					var method = body.strings[body.exprArg1At(exprId)];
					if (isDisposeOrClose(method))
						markReceiverDisposed(body.exprArg0At(exprId));
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KMethodRef:
					var method = body.strings[body.exprArg1At(exprId)];
					if (isDisposeOrClose(method))
						markReceiverDisposed(body.exprArg0At(exprId));
				case KCollectionCall:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KCall | KCNativeCall | KSuperCall
					| KClosureCall if (downcastOperand(body, exprId) == TypedExprId.NONE):
					var start = body.exprArg1At(exprId), count = body.exprAuxAt(exprId);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KNew | KEnumConstruct:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i));
					}
				case KArrayPush | KArrayUnshift:
					markEscaped(body.exprArg1At(exprId));
				case KArrayLiteral | KTuple:
					var start = body.exprArg0At(exprId), count = body.exprArg1At(exprId);
					for (i in 0...count)
						markEscaped(body.poolAt(start + i));
				case KObjectLiteral:
					var meta = body.exprAuxAt(exprId);
					if (meta >= 0) {
						var start = body.poolAt(meta), count = body.poolAt(meta + 1);
						for (i in 0...count)
							markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KMapLiteral:
					var start = body.exprArg0At(exprId), count = body.exprArg1At(exprId);
					for (i in 0...count) {
						markEscaped(body.poolAt(start + i * 2));
						markEscaped(body.poolAt(start + i * 2 + 1));
					}
				case KArrayComprehension:
					markEscaped(body.exprArg1At(exprId));
				case KMapComprehension:
					var meta = body.exprAuxAt(exprId);
					markEscaped(body.exprArg1At(exprId));
					markEscaped(body.poolAt(meta + 3));
				case KLambda:
					var meta = body.exprAuxAt(exprId);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (i in 0...cCount) {
							var cap = capTable[cStart + i];
							if (cap.sourceKind == TypedBodyCapture.SRC_LOCAL
								|| cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL)
								safeLocal.set(body.locals[cap.local].text, true);
						}
					}
				default:
			}
		});

		var settled = false;
		while (!settled) {
			settled = true;
			for (link in views)
				if (safeLocal.exists(link.view) && !safeLocal.exists(link.owner)) {
					safeLocal.set(link.owner, true);
					settled = false;
				}
		}
		for (candidate in candidates) {
			// The callee is asked last: a base class or an interface may have to be loaded to say whether it is marked.
			if (safeLocal.exists(candidate.localText) || safeCaptured.exists(candidate.sourceName)
				|| isBorrowedLocalCall(body, context, candidate.initializer)
				|| isBorrowed(session, body, unwrapView(body, candidate.initializer)))
				continue;
			out.push({
				span: candidate.span,
				name: candidate.sourceName,
				typeName: candidate.typeName,
				unit: context.name
			});
		}
	}

	/**
	 * Whether `body` declares a local that holds a fresh class or interface value, the only kind reported. The body alone answers:
	 * asking the program for `Disposable` first would load and parse its module in every restarted build that types a function.
	 */
	static function holdsFreshObject(body:TypedBody):Bool {
		var found = false;
		body.walk(stmtId -> {
			if (found || body.stmtKindAt(stmtId) != SVar)
				return;
			var initId:TypedExprId = body.stmtArg1At(stmtId);
			found = objectType(body.types[body.exprTypeAt(initId)]) != null && isFreshOwned(body, initId);
		}, _ -> {});
		return found;
	}

	/** The class or interface type `rawType` is, or is nullable of, or null. */
	static function objectType(rawType:CompilerType):Null<CompilerType> {
		var type = compiler.types.Monomorphs.follow(rawType);
		type = switch type {
			case TNullable(element): compiler.types.Monomorphs.follow(element);
			default: type;
		};
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _): type;
			default: null;
		};
	}

	static function disposableElement(session:TypingSession, rawType:CompilerType,
			contract:CompilerType):Null<CompilerType> {
		var type = objectType(rawType);
		return type != null && session.relations.satisfiesConstraint(type, contract) ? type : null;
	}

	/** Unwraps non-escaping conversion (and optionally single-binding block) wrappers around an expression. */
	static function unwrap(body:TypedBody, rawId:TypedExprId, unwrapBlocks:Bool = true):TypedExprId {
		var id = rawId;
		while (id != TypedExprId.NONE) {
			switch body.exprKindAt(id) {
				case KCast | KAbiCast | KNullableWrap | KToInterface | KToDynamic | KCopy | KParameterConversion:
					id = body.exprArg0At(id);
				case KParameterOperation:
					var ops = body.cold == null ? null : body.cold.paramOps;
					if (ops != null && ops[body.exprArg0At(id)].match(Represented(_)) && body.exprAuxAt(id) == 1)
						id = body.poolAt(body.exprArg1At(id));
					else
						return id;
				case KBlockExpression:
					if (!unwrapBlocks || body.exprArg1At(id) != 1)
						return id;
					var stmtId:TypedStmtId = body.poolAt(body.exprArg0At(id));
					var resId:TypedExprId = body.exprAuxAt(id);
					if (body.stmtKindAt(stmtId) == SVar && body.exprKindAt(resId) == KLocal
						&& body.locals[body.exprArg0At(resId)].text == body.locals[body.stmtArg0At(stmtId)].text)
						id = body.stmtArg1At(stmtId);
					else
						return id;
				default:
					return id;
			}
		}
		return id;
	}

	/** `unwrap`, and through downcasts too: the expression that gave the handle `rawId` is. */
	static function unwrapView(body:TypedBody, rawId:TypedExprId):TypedExprId {
		var id = unwrap(body, rawId), operand = downcastOperand(body, id);
		while (operand != TypedExprId.NONE) {
			id = unwrap(body, operand);
			operand = downcastOperand(body, id);
		}
		return id;
	}

	/** What `Std.downcast`, `Class.downcast` or `TypeValue.downcast` is given, when `id` is a call of one, else `NONE`. */
	static function downcastOperand(body:TypedBody, id:TypedExprId):TypedExprId {
		if (id == TypedExprId.NONE)
			return TypedExprId.NONE;
		switch body.exprKindAt(id) {
			case KBlockExpression if (body.exprArg1At(id) == 1):
				var stmtId:TypedStmtId = body.poolAt(body.exprArg0At(id));
				if (body.stmtKindAt(stmtId) == SVar
					&& StringTools.startsWith(body.locals[body.stmtArg0At(stmtId)].text, DOWNCAST_TEMPORARY))
					return body.stmtArg1At(stmtId);
			case KCall if (body.exprAuxAt(id) > 0):
				var name = body.strings[body.exprArg0At(id)];
				if (name.indexOf(".downcast") >= 0) {
					var origin = GeneratedNames.specializationOrigin(name);
					if (origin == StdlibNames.CLASS + ".downcast" || origin == StdlibNames.TYPE_VALUE + ".downcast")
						return body.poolAt(body.exprArg1At(id) + body.exprAuxAt(id) - 1);
				}
			default:
		}
		return TypedExprId.NONE;
	}

	/** Whether the method call `id` reads a property. */
	static function isGetterCall(body:TypedBody, id:TypedExprId):Bool {
		var meta = body.exprAuxAt(id);
		return (meta < 0 || body.poolAt(meta + 1) == 0)
			&& propertyOf(QualifiedName.last(body.strings[body.exprArg1At(id)])) != null;
	}

	/** The property or interface variable the accessor `method` reads (`get_x`, or `$get_x`), or null when it is not one. */
	static function propertyOf(method:String):Null<String> {
		var name = StringTools.startsWith(method, "$") ? method.substr(1) : method;
		return StringTools.startsWith(name, "get_") ? name.substr("get_".length) : null;
	}

	/**
	 * Whether the handle `rawId` is comes from a call of a local function marked `@:borrowed`. Each block is asked before what it
	 * holds: the call of an inline one is a block of its body.
	 */
	static function isBorrowedLocalCall(body:TypedBody, context:TypingContext, rawId:TypedExprId):Bool {
		var id = rawId;
		while (id != TypedExprId.NONE) {
			id = unwrap(body, id, false);
			if (context.isBorrowedCall(body.exprSpanStartAt(id), body.exprSpanEndAt(id)))
				return true;
			var inner = downcastOperand(body, id);
			if (inner == TypedExprId.NONE)
				inner = unwrap(body, id);
			if (inner == id)
				return false;
			id = inner;
		}
		return false;
	}

	/** Whether `id`, a call or a field read, gives a handle its declaration marks `@:borrowed`. */
	static function isBorrowed(session:TypingSession, body:TypedBody, id:TypedExprId):Bool {
		if (id == TypedExprId.NONE)
			return false;
		return switch body.exprKindAt(id) {
			case KCall | KCNativeCall: isBorrowedMethod(session, body.strings[body.exprArg0At(id)]);
			case KMethodCall: isBorrowedMethod(session, body.strings[body.exprArg1At(id)]);
			case KField:
				var owner = objectType(body.types[body.exprTypeAt(body.exprArg0At(id))]);
				switch owner {
					case TInstance(_, name, _): isBorrowedMember(session,
						GeneratedNames.ownerSpecializationDeclaration(name.name)
						?? name.name, null, body.strings[body.exprArg1At(id)], []);
					default: false;
				}
			default: false;
		};
	}

	static function isBorrowedMethod(session:TypingSession, called:String):Bool {
		var name = GeneratedNames.specializationOrigin(called),
			owner = QualifiedName.parent(name),
			method = QualifiedName.last(name);
		return owner == null ? AstPredicates.marksBorrowed(session.signatureOf(name)?.metadata)
			: isBorrowedMember(session, owner, method, propertyOf(method), []);
	}

	/** Whether `owner`, or a type it extends or implements, marks its method `method` or its field `property`. */
	static function isBorrowedMember(session:TypingSession, owner:String, method:Null<String>, property:Null<String>,
			visited:Array<String>):Bool {
		if (visited.indexOf(owner) >= 0)
			return false;
		visited.push(owner);
		if (method != null && AstPredicates.marksBorrowed(session.signatureOf(owner + "." + method)?.metadata))
			return true;
		function marksField(fields:Array<AstField>):Bool
			return property != null
				&& Lambda.exists(fields,
				field -> field.name == property && AstPredicates.marksBorrowed(field.metadata));
		var bases:Array<AstType> = [];
		var classDecl = session.classDecls.get(owner);
		if (classDecl != null) {
			if (marksField(classDecl.fields))
				return true;
			bases = classDecl.interfaces;
			if (classDecl.base != null)
				bases = [classDecl.base].concat(bases);
		} else {
			var interfaceDecl = session.interfaceDecls.get(owner);
			if (interfaceDecl != null) {
				if (marksField(interfaceDecl.fields))
					return true;
				bases = interfaceDecl.bases;
			} else
				return marksField(session.declarations.abstracts.get(owner)?.fields ?? []);
		}
		for (base in bases)
			switch base {
				case NamedType(name) | AppliedType(name, _):
					if (isBorrowedMember(session, name, method, property, visited))
						return true;
				default:
			}
		return false;
	}

	/**
	 * Whether `rawId` creates/returns a fresh owned value (constructor or call) rather than borrowing an existing
	 * parameter, local, field, static field, or element.
	 */
	static function isFreshOwned(body:TypedBody, rawId:TypedExprId):Bool {
		var id = unwrapView(body, rawId);
		if (id == TypedExprId.NONE)
			return false;
		return switch body.exprKindAt(id) {
			case KNew | KCall | KClosureCall | KCNativeCall | KCollectionCall: true;
			case KMethodCall:
				// Avoid flagging fluent calls on `this` returning the receiver's own type.
				var recvId = unwrap(body, body.exprArg0At(id));
				var isFluentSelf = body.exprKindAt(recvId) == KLocal
					&& body.locals[body.exprArg0At(recvId)].text == "this"
					&& compiler.types.TypeRelations.equals(body.types[body.exprTypeAt(recvId)],
					body.types[body.exprTypeAt(id)]);
				!isFluentSelf;
			default: false;
		};
	}
}
