package compiler.types.typing.keypaths;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.TextDigest;
import compiler.semantic.SemanticSignature;
import compiler.types.KeyPathType;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.typing.AnonymousTypeRegistry;
import compiler.types.typing.TypingSession;
import compiler.types.typing.keypaths.KeyPathTyping.KeyPathDefinition;

/** Shared descriptors own typed access functions; calling them never builds a writer. */
@:nullSafety(Strict)
class KeyPathRuntime {
	/** What separates a key path cache's root from the digest that ends its name. */
	public static inline final CACHE_SEPARATOR = ".$keypaths$";

	final session:TypingSession;
	final classes:Array<TypedClass>;
	final emitted:Map<String, Bool> = [];
	final caches:Map<String, TypedClass> = [];
	var cachesPopulated = false;
	public final newClasses:Array<TypedClass> = [];

	public function new(session:TypingSession, classes:Array<TypedClass>) {
		this.session = session;
		this.classes = classes;
	}

	function ensureCaches():Void {
		if (cachesPopulated)
			return;
		cachesPopulated = true;
		for (declaration in classes)
			if (declaration.name.indexOf(CACHE_SEPARATOR) >= 0) caches.set(declaration.name, declaration);
	}

	public function drain():Array<TypedFunction> {
		if (compiler.core.Maps.isEmpty(session.keyPaths.definitions))
			return [];
		var pending = [for (name in session.keyPaths.definitions.keys()) if (!emitted.exists(name)) name];
		if (pending.length == 0)
			return [];
		ensureCaches();
		var result:Array<TypedFunction> = [],
			b = new TypedBodyBuilder(),
			fieldNames = ["$get", "$set", "$key", "$steps", "$tail", "$display", "$writeback"];
		pending.sort(Reflect.compare);
		for (name in pending) {
			emitted.set(name, true);
			var definition = session.keyPaths.definitions.get(name);
			if (definition == null) throw new InternalError('Missing key path definition "$name"');
			var span = definition.span,
				pathType = TKeyPath(definition.root, definition.value, definition.writable),
				cacheName = cacheOwner(definition),
				fieldName = "$p$" + TextDigest.sha256(name).substr(0, 32),
				cache = caches.get(cacheName);
			new AnonymousTypeRegistry(session).register(pathType);
			if (cache == null) {
				cache = {
					name: cacheName,
					isValue: false,
					isFlat: false,
					isPortable: false,
					isNativeValue: false,
					nativeLayouts: [],
					base: null,
					interfaces: [],
					fields: [],
					methods: [],
					span: span
				};
				caches.set(cacheName, cache);
				newClasses.push(cache);
			}
			// A cache class kept from an earlier build holds the field as it was typed then; the declaration it is placed at may have moved
			// since, so the field is made again from the definition rather than kept.
			var made:TypedField = {
				name: fieldName,
				type: pathType,
				metadata: [],
				initializer: nil(pathType, span),
				inlineValue: null,
				readAccess: null,
				writeAccess: null,
				isStatic: true,
				isInline: false,
				isFinal: false,
				span: span
			};
			var fieldIndex = -1;
			for (index in 0...cache.fields.length) if (cache.fields[index].name == fieldName) fieldIndex = index;
			if (fieldIndex < 0) cache.fields.push(made) else cache.fields[fieldIndex] = made;
			var readName = name + ":read",
				writeName = name + ":write",
				steps =
					[for (entry in definition.fields) "/" + entry.declaration.name + "." + entry.field.name].join(""),
				tail = [for (entry in definition.fields) entry.field.name].join("."),
				getterType = TFunction([definition.root], definition.value, []),
				setterType = TFunction([
					definition.root,
					definition.value
				], definition.root, []);
			result.push(fn(b, name, definition, [], pathType, b -> {
				var valMark = b.markExprs();
				b.pushExpr(b.emitFunctionRef(readName, getterType, span));
				b.pushExpr(definition.writable ? b.emitFunctionRef(writeName, setterType, span)
					: nilId(b, setterType, span));
				b.pushExpr(b.emitStringLiteral(SemanticSignature.type(definition.root) + ":" + steps, TString, span));
				b.pushExpr(b.emitStringLiteral(steps, TString, span));
				b.pushExpr(b.emitStringLiteral(tail, TString, span));
				b.pushExpr(b.emitStringLiteral("\\" + SemanticSignature.display(definition.root) + "." + tail, TString,
					span));
				b.pushExpr(b.emitBoolLiteral(definition.rootWriteback, TBool, span));
				var createdId = b.emitObjectLiteralIds(KeyPathType.descriptorName(definition.root, definition.value),
					fieldNames, b.commitExprs(valMark), false, pathType, span),
					cachedId = b.emitStaticField(cacheName, fieldName, pathType, span),
					missingId = b.emitBinary(KEqual, cachedId, nilId(b, pathType, span), TBool, span);
				b.pushStmt(b.emitIfSingle(missingId, b.emitStaticFieldAssignId(cacheName, fieldName, createdId, span),
					span));
				b.pushStmt(b.emitReturnId(cachedId, span));
			}));
			var readRoot = new TypedLocal("root");
			result.push(fn(b, readName, definition, [{local: readRoot, type: definition.root}], definition.value,
				b -> {
					var valueId = b.emitLocal(readRoot, definition.root, span);
					for (entry in definition.fields) valueId = fieldId(b, valueId, entry.field.name, span);
					b.pushStmt(b.emitReturnId(valueId, span));
				}));
			if (definition.writable) {
				// The write function's own root: a local belongs to one function.
				var writeRoot = new TypedLocal("root"),
					writeValue = new TypedLocal("value");
				result.push(fn(b, writeName, definition, [
					{local: writeRoot, type: definition.root},
					{local: writeValue, type: definition.value}
				], definition.root, b -> {
					var rootId = b.emitLocal(writeRoot, definition.root, span),
						targetId = rootId;
					for (index in 0...definition.fields.length - 1) targetId = fieldId(b, targetId,
						definition.fields[index].field.name, span);
					var last = definition.fields[definition.fields.length - 1],
						physical = session.representation.resolveField(b.exprTypeAt(targetId), last.field.name,
							span).physical,
						assignedId = session.representation.boundaryCastId(b,
							b.emitLocal(writeValue, definition.value, span), physical);
					b.pushStmt(b.emitFieldAssignId(targetId, last.field.name, assignedId, span));
					b.pushStmt(b.emitReturnId(rootId, span));
				}));
			}
		}
		return result;
	}

	function fieldId(b:TypedBodyBuilder, receiverId:TypedExprId, name:String, span:SourceSpan):TypedExprId {
		var representation = session.representation.resolveField(b.exprTypeAt(receiverId), name, span);
		return session.representation.boundaryCastId(b, b.emitField(receiverId, name, representation.physical, span),
			representation.semantic);
	}

	static function cacheOwner(definition:KeyPathDefinition):String {
		var rootName = switch definition.root {
			case TInstance(_, name, _): name;
			default: throw new InternalError("Invalid key path root");
		};
		return rootName + CACHE_SEPARATOR + TextDigest.sha256(SemanticSignature.type(definition.root)).substr(0, 16);
	}

	static inline function nilId(b:TypedBodyBuilder, type:CompilerType, span:SourceSpan):TypedExprId
		return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span);

	/** A cache field's initial value: no value yet. */
	public static function nil(type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type, span);

	/** Whether `value` is a cache field's initial value (`nil`). */
	public static function isNil(value:TypedExpression):Bool
		return switch value.expression {
			case TNullableWrap(inner): switch inner.expression {
					case TNullLiteral: true;
					default: false;
				};
			default: false;
		};

	function fn(b:TypedBodyBuilder, name:String, definition:KeyPathDefinition, arguments:Array<TypedArgument>,
			result:CompilerType, emitBody:TypedBodyBuilder->Void):TypedFunction {
		b.begin();
		var rootMark = b.markStmts();
		emitBody(b);
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			finished = b.finishForSession(rootStart, rootCount, session.keepsCheckedBodies);
		return {
			name: name,
			role: ProviderFunction(definition.root,
				compiler.core.Provides.ProviderOperations.detailed(compiler.core.Provides.ProviderOperation.KeyPath,
				name)),
			origin: definition.origin,
			originKind: Helper,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: arguments,
			result: result,
			statements: finished.statements,
			body: finished.body,
			cells: [],
			cellCaptures: [],
			span: definition.span
		};
	}
}
