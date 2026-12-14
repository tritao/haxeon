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
import compiler.types.TypedAst.TypedStatement;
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
		var result:Array<TypedFunction> = [];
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
				], definition.root, []),
				values:Array<compiler.types.TypedAst.TypedObjectField> = [
					{
						name: "$get",
						value: new TypedExpression(TFunctionRef(readName), getterType, span)
					},
					{
						name: "$set",
						value: definition.writable ? new TypedExpression(TFunctionRef(writeName), setterType,
							span) : nil(setterType, span)
					},
					{
						name: "$key",
						value: string(SemanticSignature.type(definition.root) + ":" + steps, span)
					},
					{
						name: "$steps",
						value: string(steps, span)
					}, {
						name: "$tail",
						value: string(tail, span)
					},
					{
						name: "$display",
						value: string("\\" + SemanticSignature.display(definition.root) + "." + tail, span)
					},
					{
						name: "$writeback",
						value: new TypedExpression(TBoolLiteral(definition.rootWriteback), TBool, span)
					}
				],
				created =
					new TypedExpression(TObjectLiteral(KeyPathType.descriptorName(definition.root, definition.value),
					[for (entry in values) {
						name: entry.name, value: entry.value
					}], false), pathType, span),
				cached = new TypedExpression(TStaticField(cacheName, fieldName), pathType, span),
				missing = new TypedExpression(TEqual(cached, nil(pathType, span)), TBool, span);
			result.push(fn(name, definition, [], pathType, [
				TIf(missing, [TStaticFieldAssign(cacheName, fieldName, created, span)], [], span),
				TReturn(cached, span)
			]));
			var readRoot = new TypedLocal("root"),
				value = new TypedExpression(TLocal(readRoot), definition.root, span);
			for (entry in definition.fields) value = field(value, entry.field.name, span);
			result.push(fn(readName, definition, [{local: readRoot, type: definition.root}], definition.value,
				[TReturn(value, span)]));
			if (definition.writable) {
				// The write function's own root: a local belongs to one function.
				var writeRoot = new TypedLocal("root"),
					writeValue = new TypedLocal("value"),
					root = new TypedExpression(TLocal(writeRoot), definition.root, span),
					target = root;
				for (index in 0...definition.fields.length - 1) target = field(target,
					definition.fields[index].field.name, span);
				var last = definition.fields[definition.fields.length - 1],
					physical = session.representation.resolveField(target.type, last.field.name, span).physical,
					assigned = session.representation.boundaryCast(new TypedExpression(TLocal(writeValue),
						definition.value, span), physical);
				result.push(fn(writeName, definition, [
					{local: writeRoot, type: definition.root},
					{local: writeValue, type: definition.value}
				], definition.root,
					[
						TFieldAssign(target, last.field.name, assigned, span),
						TReturn(root, span)
					]));
			}
		}
		return result;
	}

	function field(receiver:TypedExpression, name:String, span:SourceSpan):TypedExpression {
		var representation = session.representation.resolveField(receiver.type, name, span);
		return session.representation.boundaryCast(new TypedExpression(TField(receiver, name), representation.physical,
			span), representation.semantic);
	}

	static function cacheOwner(definition:KeyPathDefinition):String {
		var rootName = switch definition.root {
			case TInstance(_, name, _): name;
			default: throw new InternalError("Invalid key path root");
		};
		return rootName + CACHE_SEPARATOR + TextDigest.sha256(SemanticSignature.type(definition.root)).substr(0, 16);
	}

	static function string(value:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TStringLiteral(value), TString, span);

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

	static function fn(name:String, definition:KeyPathDefinition, arguments:Array<TypedArgument>,
			result:CompilerType,
			statements:Array<TypedStatement>):TypedFunction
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
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: definition.span
		};
}
