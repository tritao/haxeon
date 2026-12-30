package compiler.service;

import compiler.CompilerBase;
import compiler.CompilerBase.BaseAnalysisResult as AnalysisResult;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.AstBody;
import compiler.syntax.AstPredicates;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex;
import compiler.types.Monomorphs;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedClass;
import compiler.types.typing.BodyTyper;

/** A field holding a `std.Disposable` that its class's `dispose()` never mentions. */
typedef UndisposedField = {
	/** The field's name, where it is declared. */
	final span:SourceSpan;

	final name:String;
}

/**
 * Rule `undisposed-field`: the stored instance fields of a `std.Disposable` class whose type is `Disposable` too (or a `Null`,
 * `Array` or `Map` of one) and that the class's own `dispose()` never mentions. It finds the field added to such a class
 * without a line in `dispose()`, so a class that is not `Disposable`, or that leaves `dispose()` to its base, is not judged.
 *
 * Any mention counts, a call, an argument, a loop or an assignment, so what `dispose()` does with the field is never guessed
 * at. `dispose()` mentions what the methods it names on `this` or `super` mention, and the accessors of the properties it
 * names. A name is taken for the field's whether or not a local hides it: the rule would rather miss a field than name one
 * that is disposed of. `@:borrowed` on the field says that another owner disposes of what it holds.
 *
 * It reads declarations, whose method bodies a session keeps, and not the bodies typed: a generic class has none of its own,
 * and a warm session does not type again what did not change.
 */
class UndisposedFields {
	static inline final DISPOSE = "dispose";

	/** The metadata, without its `@:`, that says a field does not own what it holds. */
	static final UNOWNED_METADATA:std.collections.ReadonlyArray<String> = [
		AstPredicates.BORROWED_METADATA,
		"unowned",
		"weak"
	];

	final declarations:DeclarationIndex;
	final relations:TypeRelations;
	final classes:Map<String, AstClass>;
	final typedClasses:Map<String, TypedClass>;

	/** The classes of the module looked into, as its current text has them, for `inModule`; empty for `find`. */
	final current:Map<String, AstClass>;

	final disposable = CompilerTypes.bareInstance(NominalKind.Interface, DeclarationId.of(StdlibNames.DISPOSABLE));

	function new(declarations:DeclarationIndex, relations:TypeRelations, typed:Array<TypedClass>,
			?current:Map<String, AstClass>) {
		this.declarations = declarations;
		this.relations = relations;
		this.current = current ?? [];
		classes = declarations.classes.withoutReads();
		typedClasses = [for (typedClass in typed) typedClass.name => typedClass];
	}

	/**
	 * Every undisposed field of the classes in `result`, `compiler`'s latest analysis. The classes are those of each module's
	 * canonical form, made from its current text: the index keeps a class an edit only moved, with the positions it had.
	 */
	public static function find(compiler:CompilerBase, result:AnalysisResult):Array<UndisposedField> {
		var semantic = compiler.state.semanticProgram, typed = compiler.state.typedDeclarations;
		if (semantic == null || typed == null
			|| !semantic.declarations.interfaces.withoutReads().exists(StdlibNames.DISPOSABLE))
			return [];
		var finder = new UndisposedFields(semantic.declarations, semantic.relations, typed.classes),
			found:Array<UndisposedField> = [];
		for (module in result.moduleNames) {
			var canonical = compiler.state.canonicalOf(module);
			if (canonical != null)
				for (declaration in canonical.classes)
					finder.inClass(declaration, found);
		}
		return found;
	}

	/**
	 * `find` in one module, whose own methods are read from its current text: an analysis that typed changed bodies alone
	 * (`AnalysisTransaction`) leaves the canonical form, and the positions in it, as they were before the edit.
	 */
	public static function inModule(compiler:CompilerBase, module:ModuleState):Array<UndisposedField> {
		var semantic = compiler.state.semanticProgram,
			typed = compiler.state.typedDeclarations,
			canonical = compiler.state.canonicalOf(module.name);
		if (semantic == null || typed == null || canonical == null || canonical.classes.length == 0
			|| !semantic.declarations.interfaces.withoutReads().exists(StdlibNames.DISPOSABLE))
			return [];
		var current:Map<String, AstClass> = [], program = module.ast ?? module.recoveredAst;
		if (program != null)
			for (declaration in program.classes)
				current.set(ModuleCanonicalizer.typePath(module.name, program.packageName, declaration.name,
					declaration.visibility), declaration);
		var own = [for (declaration in canonical.classes) declaration.name => true],
			finder = new UndisposedFields(semantic.declarations, semantic.relations,
				typed.classes.filter(declaration -> own.exists(declaration.name)), current),
			found:Array<UndisposedField> = [];
		for (declaration in canonical.classes)
			finder.inClass(declaration, found);
		return found;
	}

	/** The user-facing message for one finding. */
	public static function message(field:UndisposedField):String
		return 'field "${field.name}" implements Disposable but is not disposed in dispose(); '
			+ 'dispose it or mark it @:borrowed if not owned';

	function inClass(declaration:AstClass, found:Array<UndisposedField>):Void {
		if (declaration.isExtern == true || declaration.isAbstract == true)
			return;
		var dispose = methodOf(declaration, DISPOSE);
		if (dispose == null || dispose.isStatic || dispose.interfaceDefault != null
			|| !isDisposable(CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(declaration.name))))
			return;
		var owned = [
			for (field in declaration.fields)
				if (!field.isStatic && StructProperties.hasStorage(field) && !isUnowned(field.metadata)
				&& holdsDisposable(typeOf(declaration, field))) field
		];
		if (owned.length == 0)
			return;
		var mentioned = mentionedByDispose(declaration);
		for (field in owned)
			if (!mentioned.exists(field.name))
				found.push({span: field.nameSpan ?? field.span, name: field.name});
	}

	/** The type of `field` as declared, or the one its initializer gave it; null when the typer kept neither. */
	function typeOf(declaration:AstClass, field:AstField):Null<CompilerType> {
		var written = field.type;
		if (written == null) {
			var typed = typedClasses.get(declaration.name);
			return typed == null ? null : typed.fields.find(candidate -> candidate.name == field.name)?.type;
		}
		var owner = DeclarationId.of(declaration.name);
		return declarations.resolve(written, field.span, [
			for (parameter in declaration.typeParameters)
				parameter => CompilerTypes.typeParameter(owner, parameter)
		]);
	}

	/** Whether `type` is `Disposable`, or a `Null`, an `Array` or a `Map` of values that are. */
	function holdsDisposable(type:Null<CompilerType>):Bool {
		if (type == null)
			return false;
		var known = Monomorphs.follow(type);
		return switch known {
			case TNullable(element) | TArray(element) | TMap(_, element): holdsDisposable(element);
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _) | TTypeParameter(_, _): isDisposable(known);
			default: false;
		};
	}

	function isDisposable(type:CompilerType):Bool
		return relations.satisfiesConstraint(type, disposable);

	static function isUnowned(metadata:Array<AstMetadata>):Bool
		return metadata.any(entry -> UNOWNED_METADATA.indexOf(entry.name) >= 0);

	function methodOf(declaration:AstClass, name:String):Null<AstFunction>
		return (current.get(declaration.name) ?? declaration).methods.find(method -> method.name == name);

	/**
	 * The names `declaration`'s `dispose()` uses bare or on `this`, with those of the methods and accessors they name, as an
	 * instance of the class calls them: its own, else the nearest base's. A base's `dispose()` run through `super` so finds
	 * the class's override of a method it calls.
	 */
	function mentionedByDispose(declaration:AstClass):Map<String, Bool> {
		var mentioned:Map<String, Bool> = [], visited:Map<String, Bool> = [];
		var visit:(Null<AstClass>, String) -> Void = (_, _) -> {};
		function mention(name:String):Void {
			if (mentioned.exists(name))
				return;
			mentioned.set(name, true);
			visit(declaration, name);
			visit(declaration, "get_" + name);
			visit(declaration, "set_" + name);
		}
		visit = (from, name) -> {
			var owner = from;
			while (owner != null) {
				var method = methodOf(owner, name), base = baseOf(owner);
				if (method != null) {
					var key = owner.name + "." + name;
					if (!visited.exists(key)) {
						visited.set(key, true);
						readBody(method.body, mention, inherited -> visit(base, inherited));
					}
					return;
				}
				owner = base;
			}
		};
		mention(DISPOSE);
		return mentioned;
	}

	function baseOf(declaration:AstClass):Null<AstClass> {
		var base = declaration.base;
		return base == null ? null : classes.get(BodyTyper.inheritanceName(base));
	}

	/** Gives `mention` each name `body` uses bare or on `this`, its lambdas included, and `inherited` each it uses on `super`. */
	static function readBody(body:AstBody, mention:(String) -> Void, inherited:(String) -> Void):Void {
		function member(receiver:String, name:String):Void
			switch receiver {
				case "this": mention(name);
				case "super": inherited(name);
				default:
			}
		// A name may be a path, as a call's is: `handle.dispose`, `this.handle.dispose`, `super.dispose`.
		function path(name:String):Void {
			var parts = name.split(".");
			mention(parts[0]);
			if (parts.length > 1)
				member(parts[0], parts[1]);
		}
		function access(receiver:AstExprId, name:String):Void
			if (body.exprKindAt(receiver) == KVariable)
				member(body.strings[body.exprArg0At(receiver)], name);
		body.walk(statement -> {
			switch body.stmtKindAt(statement) {
				case SAssignment | SIncrement:
					path(body.strings[body.stmtArg0At(statement)]);
				case SFieldAssignment:
					access(body.stmtArg0At(statement), body.strings[body.stmtArg1At(statement)]);
				default:
			}
		}, expression -> {
			switch body.exprKindAt(expression) {
				case KVariable | KCall:
					path(body.strings[body.exprArg0At(expression)]);
				case KMember | KMethodCall:
					access(body.exprArg0At(expression), body.strings[body.exprArg1At(expression)]);
				default:
			}
		}, true);
	}
}
