package compiler.types.analysis;

import compiler.core.QualifiedName;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.MutexDeferRelease;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.TypingSession;

/**
 * Finds zero-argument `<receiver>.acquire()` calls on `std.thread.Mutex` instance receivers (locals, captured locals,
 * instance fields, or static fields holding a `Mutex`) when the enclosing function or lambda body contains no matching
 * zero-argument `<receiver>.release()` call on the same receiver (including inside `defer`).
 *
 * `haxeon lint --only mutex-defer-release` reports these using inferred types so `std.thread.Semaphore.acquire()`,
 * custom classes with `acquire()`, and static `Foo.acquire()` calls never produce false positives.
 */
class MutexDeferReleases {
	static inline final MUTEX_NAME = "std.thread.Mutex";
	static final MUTEX_ID = DeclarationId.of(MUTEX_NAME);

	/** Scans `body` (already monomorph-settled) and appends any unreleased `std.thread.Mutex.acquire()` calls to `out`. */
	public static function inBody(session:TypingSession, body:TypedBody, unit:String,
			out:Array<MutexDeferRelease>):Void {
		if (!session.declarations.classes.exists(MUTEX_NAME))
			return;
		var acquires:Array<{
			key:String,
			receiver:String,
			span:compiler.core.Source.SourceSpan
		}> = [];
		var released:Map<String, Bool> = [];

		body.walk(_ -> {}, exprId -> {
			if (body.exprKindAt(exprId) != KMethodCall)
				return;
			var meta = body.exprAuxAt(exprId);
			if (meta >= 0 && body.poolAt(meta + 1) != 0)
				return;
			var method = body.strings[body.exprArg1At(exprId)];
			var isAcquire = method == "acquire" || StringTools.endsWith(method, ".acquire");
			var isRelease = method == "release" || StringTools.endsWith(method, ".release");
			if (!isAcquire && !isRelease)
				return;
			var recvId = unwrap(body, body.exprArg0At(exprId));
			if (recvId == TypedExprId.NONE)
				return;
			var typeIdx = body.exprTypeAt(recvId);
			if (typeIdx < 0 || typeIdx >= body.types.length || !isMutexType(body.types[typeIdx]))
				return;
			var recv = receiverPath(body, recvId);
			if (recv == null)
				return;
			if (isRelease)
				released.set(recv.key, true);
			else {
				var span = body.decodeExprSpan(exprId);
				if (span.generatedReason == null)
					acquires.push({
						key: recv.key,
						receiver: recv.display,
						span: span
					});
			}
		}, false);

		for (acq in acquires) {
			if (released.exists(acq.key))
				continue;
			out.push({
				span: acq.span,
				receiver: acq.receiver,
				unit: unit
			});
		}
	}

	static function isMutexType(rawType:CompilerType):Bool {
		var type = compiler.types.Monomorphs.follow(rawType);
		type = switch type {
			case TNullable(inner): compiler.types.Monomorphs.follow(inner);
			default: type;
		};
		return switch type {
			case TInstance(NominalKind.Class, id, _): id == MUTEX_ID;
			default: false;
		};
	}

	static function unwrap(body:TypedBody, rawId:TypedExprId):TypedExprId {
		var id = rawId;
		while (id != TypedExprId.NONE) {
			switch body.exprKindAt(id) {
				case KCast | KAbiCast | KNullableWrap | KToInterface | KCopy | KParameterConversion:
					id = body.exprArg0At(id);
				case KParameterOperation:
					var ops = body.cold == null ? null : body.cold.paramOps;
					if (ops != null && ops[body.exprArg0At(id)].match(Represented(_)) && body.exprAuxAt(id) == 1)
						id = body.poolAt(body.exprArg1At(id));
					else
						return id;
				default:
					return id;
			}
		}
		return id;
	}

	static function receiverPath(body:TypedBody, rawId:TypedExprId):Null<{key:String, display:String}> {
		var id = unwrap(body, rawId);
		if (id == TypedExprId.NONE)
			return null;
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				{
					key: "local:" + local.text,
					display: local.sourceName ?? local.text
				};
			case KCaptured:
				var name = body.strings[body.exprArg0At(id)];
				{key: "cap:" + name, display: name};
			case KStaticField:
				var owner = body.strings[body.exprArg0At(id)];
				var field = body.strings[body.exprArg1At(id)];
				{
					key: 'static:$owner.$field',
					display: '${QualifiedName.last(owner)}.$field'
				};
			case KField:
				var prefix = receiverPath(body, body.exprArg0At(id));
				if (prefix == null)
					return null;
				var field = body.strings[body.exprArg1At(id)];
				{
					key: '${prefix.key}.$field',
					display: '${prefix.display}.$field'
				};
			default:
				null;
		};
	}
}
