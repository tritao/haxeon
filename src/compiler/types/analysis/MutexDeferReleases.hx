package compiler.types.analysis;

import compiler.core.QualifiedName;
import compiler.syntax.AstBody;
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
 * Intentional lock-acquisition helpers that hand ownership of the lock to a caller/sibling helper are skipped when the
 * enclosing method is named `acquire`, `lock`, `tryAcquire`, or `enter`, or when it uses a paired prefix
 * (`acquire*`/`tryAcquire*`, `lock*`, `enter*`) and the enclosing class declares a matching `release*`/`unlock*`/`exit*`
 * sibling that calls `<field>.release()` on the same mutex field.
 *
 * `haxeon lint --only mutex-defer-release` reports these using inferred types so `std.thread.Semaphore.acquire()`,
 * custom classes with `acquire()`, and static `Foo.acquire()` calls never produce false positives.
 */
class MutexDeferReleases {
	static inline final MUTEX_NAME = "std.thread.Mutex";
	static final MUTEX_ID = DeclarationId.of(MUTEX_NAME);

	/** Scans `body` (already monomorph-settled) and appends any unreleased `std.thread.Mutex.acquire()` calls to `out`. */
	public static function inBody(session:TypingSession, body:TypedBody, unit:String,
			out:Array<MutexDeferRelease>, ?owner:String, ?fnName:String, isStatic:Bool = false):Void {
		if (!mentionsMutex(body))
			return;
		var acquires:Array<{
			key:String,
			display:String,
			field:Null<String>,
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
						display: recv.display,
						field: recv.field,
						span: span
					});
			}
		}, false);

		for (acq in acquires) {
			if (released.exists(acq.key))
				continue;
			if (isAcquireHandoff(session, owner, isStatic, fnName, acq.field))
				continue;
			out.push({
				span: acq.span,
				receiver: acq.display,
				unit: unit
			});
		}
	}

	static function isAcquireHandoff(session:TypingSession, owner:Null<String>, isStatic:Bool, fnName:Null<String>,
			field:Null<String>):Bool {
		if (fnName == null)
			return false;
		var lower = fnName.toLowerCase();
		if (lower == "acquire" || lower == "lock" || lower == "tryacquire" || lower == "enter")
			return true;
		if (owner == null || field == null)
			return false;
		var pair = pairedReleaseNames(fnName);
		if (pair == null)
			return false;
		var cls = session.declarations.classes.get(owner);
		if (cls == null)
			return false;
		for (method in cls.methods) {
			if (method.isStatic != isStatic || method.name == fnName)
				continue;
			var methodLower = method.name.toLowerCase();
			if (methodLower != pair.paired && methodLower != pair.base)
				continue;
			if (bodyReleasesField(method.body, owner, field, isStatic))
				return true;
		}
		return false;
	}

	static function pairedReleaseNames(fnName:String):Null<{paired:String, base:String}> {
		var suffix = suffixAfterVerb(fnName, "tryAcquire");
		if (suffix != null)
			return {paired: ("release" + suffix).toLowerCase(), base: "release"};
		suffix = suffixAfterVerb(fnName, "acquire");
		if (suffix != null)
			return {paired: ("release" + suffix).toLowerCase(), base: "release"};
		suffix = suffixAfterVerb(fnName, "lock");
		if (suffix != null)
			return {paired: ("unlock" + suffix).toLowerCase(), base: "unlock"};
		suffix = suffixAfterVerb(fnName, "enter");
		if (suffix != null)
			return {paired: ("exit" + suffix).toLowerCase(), base: "exit"};
		return null;
	}

	static function suffixAfterVerb(fnName:String, verb:String):Null<String> {
		if (fnName.length <= verb.length)
			return null;
		if (fnName.substr(0, verb.length).toLowerCase() != verb.toLowerCase())
			return null;
		var next = fnName.charCodeAt(verb.length);
		if (next == null)
			return null;
		var isBoundary = (next >= "A".code && next <= "Z".code) || next == "_".code;
		return isBoundary ? fnName.substr(verb.length) : null;
	}

	static function bodyReleasesField(astBody:AstBody, owner:String, field:String, isStatic:Bool):Bool {
		var found = false;
		var ownerLeaf = QualifiedName.last(owner);
		var bareRelease = field + ".release";
		var thisRelease = "this." + bareRelease;
		var staticLeafRelease = ownerLeaf + "." + bareRelease;
		var staticFullRelease = owner + "." + bareRelease;
		function matchesReceiver(recvName:String):Bool {
			return recvName == field
				|| (!isStatic && recvName == "this." + field)
				|| (isStatic && (recvName == ownerLeaf + "." + field || recvName == owner + "." + field));
		}
		astBody.walk(_ -> {}, exprId -> {
			if (found)
				return;
			switch astBody.exprKindAt(exprId) {
				case KCall:
					var aux = astBody.exprAuxAt(exprId);
					var count = aux >= 0 ? (aux >>> 1) : astBody.poolAt(~aux);
					if (count != 0)
						return;
					var callee = astBody.strings[astBody.exprArg0At(exprId)];
					if (callee == bareRelease
						|| (!isStatic && callee == thisRelease)
						|| (isStatic && (callee == staticLeafRelease || callee == staticFullRelease)))
						found = true;
				case KMethodCall:
					var meta = astBody.exprAuxAt(exprId);
					if (meta >= 0 && astBody.poolAt(meta + 1) != 0)
						return;
					if (astBody.strings[astBody.exprArg1At(exprId)] != "release")
						return;
					var recvId = astBody.exprArg0At(exprId);
					while (recvId != AstExprId.NONE && astBody.exprKindAt(recvId) == KAnnotatedExpression)
						recvId = astBody.exprArg1At(recvId);
					if (recvId == AstExprId.NONE)
						return;
					switch astBody.exprKindAt(recvId) {
						case KVariable:
							if (matchesReceiver(astBody.strings[astBody.exprArg0At(recvId)]))
								found = true;
						case KMember:
							if (astBody.strings[astBody.exprArg1At(recvId)] != field)
								return;
							var baseId = astBody.exprArg0At(recvId);
							while (baseId != AstExprId.NONE && astBody.exprKindAt(baseId) == KAnnotatedExpression)
								baseId = astBody.exprArg1At(baseId);
							if (baseId != AstExprId.NONE && astBody.exprKindAt(baseId) == KVariable) {
								var baseName = astBody.strings[astBody.exprArg0At(baseId)];
								if ((!isStatic && baseName == "this")
									|| (isStatic && (baseName == ownerLeaf || baseName == owner)))
									found = true;
							}
						default:
					}
				default:
			}
		}, false);
		return found;
	}

	/**
	 * Whether any type `body` mentions is a `Mutex`. The body alone answers: asking the program for the class would load and parse
	 * its module in every restarted build that types a function, and make each body read it.
	 */
	static function mentionsMutex(body:TypedBody):Bool {
		for (type in body.types)
			if (isMutexType(type))
				return true;
		return false;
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

	static function receiverPath(body:TypedBody, rawId:TypedExprId):Null<{
		key:String,
		display:String,
		field:Null<String>
	}> {
		var id = unwrap(body, rawId);
		if (id == TypedExprId.NONE)
			return null;
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				{
					key: "local:" + local.text,
					display: local.sourceName ?? local.text,
					field: null
				};
			case KCaptured:
				var name = body.strings[body.exprArg0At(id)];
				{
					key: "cap:" + name, display: name, field: null
				};
			case KStaticField:
				var owner = body.strings[body.exprArg0At(id)];
				var field = body.strings[body.exprArg1At(id)];
				{
					key: 'static:$owner.$field',
					display: '${QualifiedName.last(owner)}.$field',
					field: field
				};
			case KField:
				var prefix = receiverPath(body, body.exprArg0At(id));
				if (prefix == null)
					return null;
				var field = body.strings[body.exprArg1At(id)];
				{
					key: '${prefix.key}.$field',
					display: '${prefix.display}.$field',
					field: prefix.key == "local:this" ? field : null
				};
			default:
				null;
		};
	}
}
