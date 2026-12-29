package compiler.service;

import compiler.Compiler;
import compiler.Compiler.AnalysisResult;
import compiler.compilation.ModuleFunctionEdges;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.modules.ModuleState;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstType;
import compiler.types.DeclarationIndex;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;

/** A typed static declaration that holds mutable state without explaining why it may be shared. */
typedef TypedSharedMutableStatic = {
	/** The static field's name span (or declaration span), where it is reported. */
	final span:SourceSpan;

	/** The static's source name. */
	final name:String;

	/** `var` or `final`, as declared. */
	final kind:String;

	/** Short explanation of why a `static final` value is mutable; null for a `static var`. */
	final reason:Null<String>;
}

/**
 * Type-aware companion to `SharedMutableStatics` for rule `shared-mutable-static`.
 *
 * Inspects typed `static var` (and module-level `var`) declarations with storage as well as `static final` (and
 * module-level `final`) declarations whose resolved type (or concrete initializer type when declared as an interface,
 * superclass, or `Dynamic`/`Any`) transitively holds mutable state (`var` fields, mutable containers, mutable buffers,
 * reactive signals, native handles, or synchronization primitives), unless annotated with `@:processWide("reason")`,
 * `@:threadScoped("reason")`, `@:noWarning`, or `inline`. A write-once wrapper (`std.thread.Once<T>`) is mutable only when
 * `T` is.
 */
class TypedSharedMutableStatics {
	/** Maximum type traversal depth as a safety bound against non-regular polymorphic recursion. */
	static inline final MAX_DEPTH = 32;

	/** Known mutable classes whose mutability may be backed by native/extern storage rather than Haxe `var` fields. */
	static final MUTABLE_CLASSES:haxe.ds.ReadOnlyArray<String> = [
		"Array",
		"Map",
		"List",
		"StringBuf",
		"haxe.ds.List",
		"haxe.ds.StringMap",
		"haxe.ds.IntMap",
		"haxe.ds.ObjectMap",
		"haxe.ds.EnumValueMap",
		"haxe.ds.HashMap",
		"haxe.ds.BalancedTree",
		"haxe.ds.GenericStack",
		"haxe.ds.Vector",
		"haxe.io.Bytes",
		"haxe.io.BytesBuffer",
		"sys.thread.Mutex",
		"sys.thread.Lock",
		"sys.thread.Tls",
		"sys.thread.Deque",
		"std.bytes.Bytes",
		"std.bytes.BytesBuffer",
		"std.text.StringBuilder",
		"std.collections.HashMap",
		"std.collections.SortedMap",
		"std.collections.Set",
		"std.collections.Deque",
		"std.collections.SmallArray",
		"std.collections.PriorityQueue",
		"std.collections.RingBuffer",
		"std.reactive.Signal",
		"std.reactive.Derived",
		"std.reactive.Effect",
		"std.events.EventEmitter",
		"std.random.Random",
		"std.thread.Mutex",
		"std.thread.Condition",
		"std.thread.Semaphore",
		"std.thread.AtomicInt",
		"std.thread.AtomicBool",
		"std.thread.ThreadLocal",
		"std.thread.Channel",
		"std.thread.Guarded",
		"std.thread.Monitor",
		"runtime.ObjectMap"
	];

	/**
	 * Classes that store a value at most once and never replace it, so that what they hold is as shareable as the value: their
	 * mutability depends only on their type arguments, not on the lock, flag, and slot they write it with.
	 */
	static final WRITE_ONCE_WRAPPER_CLASSES:haxe.ds.ReadOnlyArray<String> = [StdlibNames.THREAD_ONCE];

	/** Known mutable abstracts whose underlying representation may be opaque or extern. */
	static final MUTABLE_ABSTRACTS:haxe.ds.ReadOnlyArray<String> = [
		"Map",
		"haxe.ds.Map",
		"haxe.ds.Vector",
		"StringBuf",
		"std.collections.Span",
		"std.bytes.Bytes",
		"haxe.io.Bytes",
		"runtime.NativeHandle",
		"runtime.memory.RawPtr",
		"runtime.memory.NativeSpan"
	];

	/** Read-only wrapper abstracts whose mutability depends only on their type arguments, not their underlying container. */
	static final READONLY_CONTAINER_ABSTRACTS:haxe.ds.ReadOnlyArray<String> = [
		"std.collections.ReadonlyArray",
		"haxe.ds.ReadOnlyArray",
		"ReadOnlyArray",
		"ReadonlyArray",
		"std.collections.ReadonlyMap",
		"haxe.ds.ReadOnlyMap",
		"ReadOnlyMap",
		"ReadonlyMap",
		"std.collections.ReadonlySpan",
		"ReadonlySpan"
	];

	/** Abstracts that are always immutable regardless of their representation type. */
	static final IMMUTABLE_ABSTRACTS:haxe.ds.ReadOnlyArray<String> = [
		"std.Any",
		"Any",
		"std.Class",
		"Class",
		"std.TypeValue",
		"std.bytes.BytesView",
		"std.text.StringSpan",
		"std.text.TextIndex",
		"runtime.ClassOf",
		"runtime.EnumOf"
	];

	final classesByName:Map<String, TypedClass> = [];
	final enumsByName:Map<String, TypedEnum> = [];
	final astClasses:Null<Map<String, AstClass>>;
	final astEnums:Null<Map<String, AstEnum>>;
	final astAbstracts:Null<Map<String, AstAbstract>>;
	final declarations:Null<DeclarationIndex>;

	/** Cached mutability for unparameterized nominal types proven without hitting an active cycle. */
	final classMemo:Map<String, Null<String>> = [];

	final enumMemo:Map<String, Null<String>> = [];

	/** Active recursion stack keys and anonymous field arrays for cycle detection. */
	final visiting:Map<String, Bool> = [];

	final visitingAnonymous:Array<Array<AnonymousField>> = [];

	/** Set to true whenever the current DFS branch hits a node in `visiting` or `visitingAnonymous`. */
	var hitCycle = false;

	function new(classes:Array<TypedClass>, enums:Array<TypedEnum>, declarations:Null<DeclarationIndex>) {
		for (cls in classes)
			classesByName.set(cls.name, cls);
		for (enm in enums)
			enumsByName.set(enm.name, enm);
		this.declarations = declarations;
		this.astClasses = declarations == null ? null : declarations.classes.withoutReads();
		this.astEnums = declarations == null ? null : declarations.enums.withoutReads();
		this.astAbstracts = declarations == null ? null : declarations.abstracts.withoutReads();
	}

	/**
	 * Finds every typed static declaration in `compiler`'s latest analysis that holds mutable state without a
	 * `@:processWide("reason")` or `@:threadScoped("reason")` annotation.
	 */
	public static function find(compiler:Compiler, result:AnalysisResult):Array<TypedSharedMutableStatic>
		return among(compiler, null);

	/** `find` in one module, for positions that may be in its text before the edit the last analysis typed. */
	public static function inModule(compiler:Compiler, module:ModuleState):Array<TypedSharedMutableStatic>
		return among(compiler, module.source.physicalPath);

	/** The statics declared in the file at `path`, or in every file. */
	static function among(compiler:Compiler, path:Null<String>):Array<TypedSharedMutableStatic> {
		var typedDeclarations = compiler.state.typedDeclarations,
			lastProgram = compiler.state.lastTypedProgram;
		var classes = typedDeclarations != null
			? typedDeclarations.classes : (lastProgram != null ? lastProgram.classes : null);
		var enums = typedDeclarations != null
			? typedDeclarations.enums : (lastProgram != null ? lastProgram.enums : []);
		if (classes == null)
			return [];
		var semantic = compiler.state.semanticProgram,
			declarations = semantic == null ? null : semantic.declarations;
		var analyzer = new TypedSharedMutableStatics(classes, enums, declarations);
		var findings:Array<TypedSharedMutableStatic> = [];
		var fileDisabled:Map<String, Bool> = [];
		for (cls in classes) {
			if (cls.specializationOrigin != null || ModuleFunctionEdges.generatedTypeName(cls.name))
				continue;
			var fileKey = cls.span.file.physicalPath;
			if (path == null ? cls.span.file.isStandardLibrarySource : fileKey != path)
				continue;
			var disabled = fileDisabled.get(fileKey);
			if (disabled == null) {
				disabled = isRuleDisabledInSource(cls.span.file.text);
				fileDisabled.set(fileKey, disabled);
			}
			if (disabled)
				continue;
			var astClass = analyzer.astClasses == null ? null : analyzer.astClasses.get(cls.name);
			var astFields:Null<Map<String, AstField>> = null;
			if (astClass != null) {
				astFields = [];
				for (af in astClass.fields)
					astFields.set(af.name, af);
			}
			for (field in cls.fields) {
				if (!field.isStatic || field.isInline)
					continue;
				if (StringTools.startsWith(field.name, "$") || field.name == "__meta__" || field.name == "__type__")
					continue;
				var astField = astFields == null ? null : astFields.get(field.name);
				if (astFields != null && astField == null)
					continue;
				var meta = astField != null ? astField.metadata : field.metadata;
				if (isExempt(meta))
					continue;
				var span = astField != null && astField.nameSpan != null ? astField.nameSpan : field.span;
				var isVar = hasMeta(meta, "isVar");
				if (!field.isFinal) {
					if (hasStorage(field.readAccess, field.writeAccess, isVar))
						findings.push({
							span: span,
							name: field.name,
							kind: "var",
							reason: null
						});
					continue;
				}
				if (!hasStorage(field.readAccess, field.writeAccess, isVar))
					continue;
				var resolvedType = analyzer.declaredOrTypedFieldType(field, astField, null);
				var reason = analyzer.checkTopLevelType(resolvedType);
				var init = field.initializer;
				if (reason == null && init != null && isPolymorphicTargetType(resolvedType)) {
					var initType = concreteInitializerType(init);
					if (initType != null)
						reason = analyzer.checkTopLevelType(initType);
				}
				if (reason != null)
					findings.push({
						span: span,
						name: field.name,
						kind: "final",
						reason: reason
					});
			}
		}
		return findings;
	}

	/** Formats the user-facing lint diagnostic message for one finding. */
	public static function message(item:TypedSharedMutableStatic):String {
		if (item.kind == "final" && item.reason != null)
			return 'static final ${item.name} holds mutable state (${item.reason}) and can keep state from one job '
				+ 'for the next: move it into an object the job owns, or say why it may be shared with '
				+ '@:processWide("reason") or @:threadScoped("reason")';
		return 'static ${item.kind} ${item.name} can keep state from one job '
			+ 'for the next: move it into an object the job owns, or say why it may be shared with '
			+ '@:processWide("reason") or @:threadScoped("reason")';
	}

	function checkTopLevelType(type:CompilerType):Null<String> {
		hitCycle = false;
		return mutableReason(type, 0);
	}

	function mutableReason(type:CompilerType, depth:Int):Null<String> {
		if (depth > MAX_DEPTH)
			return null;
		return switch type {
			case TInt | TInt64 | TBool | TFloat | TString | TNever | TRange | TVoid | TNull | TNativeScalar(_)
				| TQuantity(_) | TKeyPath(_, _, _) | TFunction(_, _, _) | TTypeParameter(_, _) | TDynamic:
				null;
			case TMonomorph(cell):
				cell.bound != null ? mutableReason(cell.bound, depth + 1) : null;
			case TNullable(element):
				mutableReason(element, depth + 1);
			case TArray(_):
				"Array";
			case TMap(_, _):
				"Map";
			case TBytes | THlBytes:
				"Bytes";
			case TIterator(_):
				"Iterator";
			case TNativeAbstract(name):
				'native handle "$name"';
			case TAbstract(declaration, arguments, representation):
				abstractMutableReason(declaration.name, arguments, representation, depth);
			case TAnonymous(name, fields):
				anonymousMutableReason(name, fields, depth);
			case TInstance(kind, declaration, arguments):
				switch kind {
					case Interface: null;
					case Enum: enumMutableReason(declaration.name, arguments, depth);
					case Class | NativeValue: classMutableReason(declaration.name, arguments, depth);
				};
		};
	}

	function abstractMutableReason(name:String, arguments:Array<CompilerType>, representation:CompilerType,
			depth:Int):Null<String> {
		if (IMMUTABLE_ABSTRACTS.indexOf(name) >= 0)
			return null;
		if (MUTABLE_ABSTRACTS.indexOf(name) >= 0)
			return QualifiedName.last(name);
		var shortName = QualifiedName.last(name);
		if (READONLY_CONTAINER_ABSTRACTS.indexOf(name) >= 0 || READONLY_CONTAINER_ABSTRACTS.indexOf(shortName) >= 0
			|| StringTools.startsWith(shortName, "ReadOnly") || StringTools.startsWith(shortName, "Readonly"))
			return argumentsMutableReason(arguments, depth);
		var key = "abstract:" + name;
		if (visiting.exists(key)) {
			hitCycle = true;
			return null;
		}
		visiting.set(key, true);
		var rep = representation;
		if (arguments.length > 0 && astAbstracts != null) {
			var astAbs = astAbstracts.get(name);
			if (astAbs != null && astAbs.typeParameters.length == arguments.length) {
				var subst:Map<String, CompilerType> = [];
				for (i in 0...arguments.length)
					subst.set(astAbs.typeParameters[i], arguments[i]);
				rep = substituteType(rep, subst);
			}
		}
		var result = mutableReason(rep, depth + 1);
		visiting.remove(key);
		return result;
	}

	/** Why a type that is only as mutable as its type arguments is mutable: the first argument that is. */
	function argumentsMutableReason(arguments:Array<CompilerType>, depth:Int):Null<String> {
		for (argument in arguments) {
			var reason = mutableReason(argument, depth + 1);
			if (reason != null)
				return reason;
		}
		return null;
	}

	function anonymousMutableReason(name:String, fields:Array<AnonymousField>, depth:Int):Null<String> {
		for (active in visitingAnonymous)
			if (active == fields) {
				hitCycle = true;
				return null;
			}
		visitingAnonymous.push(fields);
		var found:Null<String> = null;
		for (field in fields) {
			if (!field.isFinal) {
				found = 'mutable field "${field.name}"';
				break;
			}
			var fieldReason = mutableReason(field.type, depth + 1);
			if (fieldReason != null) {
				found = fieldReason;
				break;
			}
		}
		visitingAnonymous.pop();
		return found;
	}

	function enumMutableReason(name:String, arguments:Array<CompilerType>, depth:Int):Null<String> {
		var canMemo = arguments.length == 0;
		if (canMemo && enumMemo.exists(name))
			return enumMemo.get(name);
		var key = "enum:" + name;
		if (visiting.exists(key)) {
			hitCycle = true;
			return null;
		}
		visiting.set(key, true);
		var prevHitCycle = hitCycle;
		hitCycle = false;
		var found:Null<String> = null;
		var astEnum = astEnums == null ? null : astEnums.get(name);
		var typedEnum = enumsByName.get(name);
		var subst:Null<Map<String, CompilerType>> = null;
		if (astEnum != null && astEnum.typeParameters.length > 0 && astEnum.typeParameters.length == arguments.length) {
			subst = [];
			for (i in 0...arguments.length)
				subst.set(astEnum.typeParameters[i], arguments[i]);
		}
		if (astEnum != null && declarations != null) {
			for (enumCase in astEnum.cases) {
				for (param in enumCase.params) {
					var paramType = tryResolve(param.type, param.span, subst);
					if (paramType != null) {
						var reason = mutableReason(paramType, depth + 1);
						if (reason != null) {
							found = reason;
							break;
						}
					}
				}
				if (found != null)
					break;
			}
		} else if (typedEnum != null) {
			for (enumCase in typedEnum.cases) {
				for (paramType in enumCase.params) {
					var resolved = subst == null ? paramType : substituteType(paramType, subst);
					var reason = mutableReason(resolved, depth + 1);
					if (reason != null) {
						found = reason;
						break;
					}
				}
				if (found != null)
					break;
			}
		}
		var cycleInSubtree = hitCycle;
		hitCycle = prevHitCycle || cycleInSubtree;
		visiting.remove(key);
		if (canMemo && (found != null || !cycleInSubtree))
			enumMemo.set(name, found);
		return found;
	}

	function classMutableReason(name:String, arguments:Array<CompilerType>, depth:Int):Null<String> {
		if (MUTABLE_CLASSES.indexOf(name) >= 0)
			return QualifiedName.last(name);
		if (WRITE_ONCE_WRAPPER_CLASSES.indexOf(name) >= 0)
			return argumentsMutableReason(arguments, depth);
		var canMemo = arguments.length == 0;
		if (canMemo && classMemo.exists(name))
			return classMemo.get(name);
		var key = "class:" + name;
		if (visiting.exists(key)) {
			hitCycle = true;
			return null;
		}
		var cls = classesByName.get(name);
		var astClass = astClasses == null ? null : astClasses.get(name);
		if (cls == null && astClass == null)
			return null;
		visiting.set(key, true);
		var prevHitCycle = hitCycle;
		hitCycle = false;
		var found:Null<String> = null;

		var typeParams = astClass != null
			? astClass.typeParameters : (cls != null && cls.genericParameters != null ? cls.genericParameters : []);
		var subst:Null<Map<String, CompilerType>> = null;
		if (typeParams.length > 0 && typeParams.length == arguments.length) {
			subst = [];
			for (i in 0...arguments.length)
				subst.set(typeParams[i], arguments[i]);
		}

		var astFields:Null<Map<String, AstField>> = null;
		if (astClass != null) {
			astFields = [];
			for (af in astClass.fields)
				astFields.set(af.name, af);
		}

		// Inspect own instance fields.
		if (cls != null) {
			for (field in cls.fields) {
				if (field.isStatic || field.isInline)
					continue;
				if (StringTools.startsWith(field.name, "$"))
					continue;
				var astField = astFields == null ? null : astFields.get(field.name);
				if (astFields != null && astField == null)
					continue;
				var meta = astField != null ? astField.metadata : field.metadata;
				var isVar = hasMeta(meta, "isVar");
				if (!hasStorage(field.readAccess, field.writeAccess, isVar))
					continue;
				if (!field.isFinal) {
					found = 'mutable field "${field.name}" on ${QualifiedName.last(name)}';
					break;
				}
				var fieldType = declaredOrTypedFieldType(field, astField, subst);
				var reason = mutableReason(fieldType, depth + 1);
				if (reason != null) {
					found = reason;
					break;
				}
			}
		} else if (astClass != null) {
			for (astField in astClass.fields) {
				if (astField.isStatic || astField.isInline)
					continue;
				if (StringTools.startsWith(astField.name, "$"))
					continue;
				var isVar = hasMeta(astField.metadata, "isVar");
				if (!hasStorage(astField.readAccess, astField.writeAccess, isVar))
					continue;
				if (!astField.isFinal) {
					found = 'mutable field "${astField.name}" on ${QualifiedName.last(name)}';
					break;
				}
				if (astField.type != null) {
					var fieldType = tryResolve(astField.type, astField.span, subst);
					if (fieldType != null) {
						var reason = mutableReason(fieldType, depth + 1);
						if (reason != null) {
							found = reason;
							break;
						}
					}
				}
			}
		}

		// Inspect superclass chain.
		if (found == null) {
			var baseType:Null<CompilerType> = null;
			if (astClass != null && astClass.base != null)
				baseType = tryResolve(astClass.base, astClass.span, subst);
			if (baseType != null)
				found = mutableReason(baseType, depth + 1);
			else if (cls != null) {
				var baseName = cls.base;
				if (baseName != null) {
					var baseArgs:Array<CompilerType> = [];
					if (cls.erasedStorage != null && cls.erasedStorage.baseArguments.length > 0)
						baseArgs = subst == null ? cls.erasedStorage.baseArguments : [
							for (arg in cls.erasedStorage.baseArguments)
								substituteType(arg, subst)
						];
					found = classMutableReason(baseName, baseArgs, depth + 1);
				}
			}
		}

		var cycleInSubtree = hitCycle;
		hitCycle = prevHitCycle || cycleInSubtree;
		visiting.remove(key);
		if (canMemo && (found != null || !cycleInSubtree))
			classMemo.set(name, found);
		return found;
	}

	function declaredOrTypedFieldType(field:TypedField, astField:Null<AstField>,
			subst:Null<Map<String, CompilerType>>):CompilerType {
		if (astField != null && declarations != null) {
			var written = astField.type;
			// A generic class's typed fields have its type parameters erased, which the initializer still names.
			if (written == null && subst != null)
				written = constructedType(astField.initializer);
			if (written != null) {
				var resolved = tryResolve(written, astField.span, subst);
				if (resolved != null)
					return resolved;
			}
		}
		return subst == null ? field.type : substituteType(field.type, subst);
	}

	/** The type `new Type<T>()` or `Type<T>()` writes, or null for any other initializer. */
	static function constructedType(initializer:Null<AstExpression>):Null<AstType> {
		if (initializer == null)
			return null;
		return switch initializer {
			case NewGeneric(name, typeArguments, _, _), GenericCall(Call(name, _, _, _), typeArguments, _):
				AppliedType(name, typeArguments);
			default: null;
		};
	}

	function tryResolve(type:AstType, span:SourceSpan,
			subst:Null<Map<String, CompilerType>>):Null<CompilerType> {
		var index = declarations;
		if (index == null)
			return null;
		return try index.resolve(type, span, subst) catch (_:haxe.Exception) null;
	}

	static function substituteType(type:CompilerType, subst:Map<String, CompilerType>, depth:Int = 0):CompilerType {
		if (depth > MAX_DEPTH)
			return type;
		return switch type {
			case TTypeParameter(_, paramName):
				var replacement = subst.get(paramName);
				replacement != null ? replacement : type;
			case TNullable(element):
				TNullable(substituteType(element, subst, depth + 1));
			case TArray(element):
				TArray(substituteType(element, subst, depth + 1));
			case TIterator(element):
				TIterator(substituteType(element, subst, depth + 1));
			case TMap(key, value):
				TMap(substituteType(key, subst, depth + 1), substituteType(value, subst, depth + 1));
			case TAbstract(decl, args, rep):
				TAbstract(decl, [for (a in args) substituteType(a, subst, depth + 1)],
					substituteType(rep, subst, depth + 1));
			case TInstance(kind, decl, args):
				TInstance(kind, decl, [for (a in args) substituteType(a, subst, depth + 1)]);
			case TMonomorph(cell):
				cell.bound != null ? substituteType(cell.bound, subst, depth + 1) : type;
			default:
				type;
		};
	}

	/**
	 * Whether a static final's declared type can hide a concrete mutable subclass or implementation (interface, base class,
	 * `Dynamic`, or `Any`), warranting inspection of its initializer expression's concrete type.
	 */
	static function isPolymorphicTargetType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isPolymorphicTargetType(inner);
			case TInstance(Interface | Class, _, _) | TDynamic: true;
			case TAbstract(decl, _, _): decl.name == "std.Any" || decl.name == "Any";
			default: false;
		};

	/** Extracts the concrete runtime type of a field initializer expression by unwrapping upcasts/wraps. */
	static function concreteInitializerType(body:TypedBody):Null<CompilerType> {
		if (body.rootCount <= 0)
			return null;
		var id:TypedExprId = TypedBody.initializerExpr(body);
		var steps = 0;
		while (steps++ < 16) {
			var kind = body.exprKindAt(id);
			switch kind {
				case KToInterface | KToDynamic | KCast | KAbiCast | KNullableWrap | KCopy:
					id = body.exprArg0At(id);
				default:
					return body.types[body.exprTypeAt(id)];
			}
		}
		return body.types[body.exprTypeAt(id)];
	}

	static function hasStorage(readAccess:Null<AstFieldAccess>, writeAccess:Null<AstFieldAccess>, isVar:Bool):Bool {
		if (isVar)
			return true;
		if (readAccess == null && writeAccess == null)
			return true;
		return readAccess == DefaultAccess || readAccess == NullAccess || writeAccess == DefaultAccess
			|| writeAccess == NullAccess;
	}

	static function hasMeta(metadata:Null<Array<AstMetadata>>, name:String):Bool {
		if (metadata == null)
			return false;
		for (entry in metadata)
			if (entry.name == name)
				return true;
		return false;
	}

	static function isExempt(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata == null)
			return false;
		for (entry in metadata) {
			if (entry.name == "processWide" || entry.name == "threadScoped") {
				if (entry.arguments.length == 1)
					switch entry.arguments[0] {
						case StringLiteral(reason, _) if (!reason.isEmpty()):
							return true;
						default:
					}
			} else if (entry.name == "noWarning") {
				if (entry.arguments.length == 0)
					return true;
				for (arg in entry.arguments)
					switch arg {
						case StringLiteral("shared-mutable-static", _):
							return true;
						default:
					}
			}
		}
		return false;
	}

	/** Whether `source` suppresses `shared-mutable-static` via a `// @lint:off shared-mutable-static` comment. */
	public static function isRuleDisabledInSource(source:String):Bool {
		if (!source.contains("@lint:off"))
			return false;
		for (line in source.split("\n")) {
			var trimmed = StringTools.trim(line);
			if (StringTools.startsWith(trimmed, "//")) {
				var text = StringTools.trim(trimmed.removePrefix("//"));
				if (StringTools.startsWith(text, "@lint:off ")) {
					var rule = StringTools.trim(text.removePrefix("@lint:off ")), bytes = rule.utf8Bytes(), end = 0;
					// Space, a control from tab to carriage return, or the colon before the reason ends the rule's name.
					while (end < bytes.length) {
						var code = bytes.get(end);
						if (code == " ".code || (code >= 9 && code <= 13) || code == ":".code)
							break;
						end++;
					}
					var name = rule.slice(rule.startIndex(), bytes.textIndex(end));
					if (name == "shared-mutable-static")
						return true;
				}
			}
		}
		return false;
	}
}
