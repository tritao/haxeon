package compiler.semantic;

import compiler.backend.BackendTarget;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;

/** A declaration `@:only` left out of a build for another target, kept for the errors that name it. */
typedef LeftOutDeclaration = {
	/** The type, qualified: the declaration itself, or the type `member` belongs to (the module, for a module-level one). */
	final type:String;

	final member:Null<String>;

	/** Whether it is a module-level function or variable, which the module's code names bare, not a type's member. */
	final moduleLevel:Bool;

	/** The targets it is on, as written. */
	final targets:Array<String>;

	final span:SourceSpan;
}

/**
 * `@:only(TARGET, ...)` (ADR 0021): a declaration that exists on the targets it names. On any other target it is taken out of
 * the module as `#if` would take it out, before anything reads it, and remembered (`LeftOutDeclaration`) for errors.
 */
class TargetOnly {
	static inline final METADATA = "only";

	/** The names a target goes by, as `#if` tests for it. */
	public static final TARGET_NAMES = ["hl", "hlc", "wasm", "wasm32", "wasm64", "wasmgc"];

	/** The message for a use of `declaration`. */
	public static function unavailable(declaration:LeftOutDeclaration):String {
		var targets = declaration.targets.length == 1 ? declaration.targets[0] : declaration.targets.slice(0,
			declaration.targets.length - 1).join(", ")
			+ " and "
			+ declaration.targets[declaration.targets.length - 1];
		return '${declaration.type}${declaration.member == null ? "" : "." + declaration.member} is only available on $targets';
	}

	/** Whether `program` marks any declaration `@:only`: its parse then depends on the target. */
	public static function uses(program:AstProgram):Bool {
		for (declaration in program.classes)
			if (marked(declaration.metadata) || Lambda.exists(declaration.fields, field -> marked(field.metadata))
				|| Lambda.exists(declaration.methods, method -> marked(method.metadata)))
				return true;
		for (declaration in program.interfaces)
			if (marked(declaration.documentationMetadata)
				|| Lambda.exists(declaration.fields, field -> marked(field.metadata))
				|| Lambda.exists(declaration.methods, method -> marked(method.metadata)))
				return true;
		for (declaration in program.abstracts)
			if (marked(declaration.metadata) || Lambda.exists(declaration.fields, field -> marked(field.metadata))
				|| Lambda.exists(declaration.methods, method -> marked(method.metadata)))
				return true;
		for (declaration in program.enums)
			if (marked(declaration.metadata))
				return true;
		for (declaration in program.aliases)
			if (marked(declaration.metadata))
				return true;
		return Lambda.exists(program.functions, fn -> marked(fn.metadata))
			|| (program.fields != null && Lambda.exists(program.fields, field -> marked(field.metadata)));
	}

	/**
	 * `program`, the module `moduleName`, with what `@:only` keeps off `target` taken out, and what it took out (`leftOut`).
	 * A malformed `@:only` is an error on every target.
	 */
	public static function fold(program:AstProgram, moduleName:String, target:BackendTarget,
			leftOut:Array<LeftOutDeclaration>):AstProgram {
		if (!uses(program))
			return program;
		var packageName = program.packageName;
		function typePath(name:String, visibility:compiler.syntax.Ast.AstVisibility):String
			return ModuleCanonicalizer.typePath(moduleName, packageName, name, visibility);
		function keep(metadata:Null<Array<AstMetadata>>, type:String, member:Null<String>, span:SourceSpan,
				moduleLevel:Bool):Bool {
			var targets = targetsOf(metadata);
			if (targets == null)
				return true;
			var resolvedTargets:Array<String> = targets;
			if (includes(resolvedTargets, target))
				return true;
			leftOut.push({
				type: type,
				member: member,
				moduleLevel: moduleLevel,
				targets: resolvedTargets,
				span: span
			});
			return false;
		}
		function methods(list:Array<AstFunction>, type:String, moduleLevel:Bool):Array<AstFunction>
			return [
				for (method in list)
					if (keep(method.metadata, type, method.name, method.span, moduleLevel)) method
			];
		function fields(list:Array<AstField>, type:String, moduleLevel:Bool):Array<AstField>
			return [for (field in list) if (keep(field.metadata, type, field.name, field.span, moduleLevel)) field];
		return {packageName: packageName,
			imports: program.imports,
			usings: program.usings,
			aliases: [
				for (declaration in program.aliases)
					if (keep(declaration.metadata, typePath(declaration.name, declaration.visibility), null,
					declaration.span, false))
					declaration
			],
			enums: [
				for (declaration in program.enums)
					if (keep(declaration.metadata, typePath(declaration.name, declaration.visibility), null,
					declaration.span, false))
					declaration
			],
			abstracts: [for (declaration in program.abstracts) {
				var type = typePath(declaration.name, declaration.visibility);
				if (keep(declaration.metadata, type, null, declaration.span, false)) {
					var keptFields = fields(declaration.fields, type, false),
						keptMethods = methods(declaration.methods, type, false);
					if (keptFields.length == declaration.fields.length
						&& keptMethods.length == declaration.methods.length)
						declaration;
					else
						abstractWithMembers(declaration, keptFields, keptMethods);
				}
			}],
				dimensions: program.dimensions == null ? null : [
					for (declaration in program.dimensions)
						if (keep(declaration.metadata, typePath(declaration.name, declaration.visibility), null,
						declaration.span, false))
						declaration
				],
				interfaces: [for (declaration in program.interfaces) {
			var type = typePath(declaration.name, declaration.visibility);
			if (keep(declaration.documentationMetadata, type, null, declaration.span, false)) {
				var keptFields = fields(declaration.fields, type, false),
					keptMethods = methods(declaration.methods, type, false);
				if (keptFields.length == declaration.fields.length && keptMethods.length == declaration.methods.length)
					declaration;
				else
					interfaceWithMembers(declaration, keptFields, keptMethods);
			}
		}],
			classes: [for (declaration in program.classes) {
			var type = typePath(declaration.name, declaration.visibility);
			if (keep(declaration.metadata, type, null, declaration.span, false)) {
				var keptFields = fields(declaration.fields, type, false),
					keptMethods = methods(declaration.methods, type, false);
				if (keptFields.length == declaration.fields.length && keptMethods.length == declaration.methods.length)
					declaration;
				else
					classWithMembers(declaration, keptFields, keptMethods);
			}
		}],
			functions: methods(program.functions, moduleName, true),
			fields: program.fields == null ? null : fields(program.fields, moduleName, true)};
	}

	/** The targets `@:only` names in `metadata`, or null when it has none. */
	static function targetsOf(metadata:Null<Array<AstMetadata>>):Null<Array<String>> {
		if (metadata == null)
			return null;
		for (entry in metadata)
			if (entry.name == METADATA) {
				if (entry.arguments.length == 0)
					fail('@:only names the targets a declaration is on: ${TARGET_NAMES.join(", ")}', entry.span);
				var names = [];
				for (argument in entry.arguments)
					switch argument {
						case Variable(name, span):
							if (TARGET_NAMES.indexOf(name) < 0)
								fail('Unknown target "$name" in @:only; the targets are ${TARGET_NAMES.join(", ")}',
									span);
							if (names.indexOf(name) >= 0)
								fail('@:only names "$name" twice', span);
							names.push(name);
						default:
							fail('@:only takes target names (${TARGET_NAMES.join(", ")}), not an expression',
								entry.span);
					}
				return names;
			}
		return null;
	}

	static function marked(metadata:Null<Array<AstMetadata>>):Bool
		return metadata != null && Lambda.exists(metadata, entry -> entry.name == METADATA);

	/** Whether a declaration on the targets `names` is on `target`. */
	static function includes(names:Array<String>, target:BackendTarget):Bool {
		for (name in names)
			if (switch name {
				case "hl": target == HashLink || target == HashLinkC;
				case "hlc": target == HashLinkC;
				case "wasm": target == Wasm32 || target == Wasm64 || target == WasmGc;
				case "wasm32": target == Wasm32;
				case "wasm64": target == Wasm64;
				case "wasmgc": target == WasmGc;
				default: false;
			})
				return true;
		return false;
	}

	static function classWithMembers(declaration:AstClass, fields:Array<AstField>, methods:Array<AstFunction>):AstClass
		return {
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			isStruct: declaration.isStruct,
			isExtern: declaration.isExtern,
			isAbstract: declaration.isAbstract,
			isFinal: declaration.isFinal,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			metadata: declaration.metadata,
			base: declaration.base,
			interfaces: declaration.interfaces,
			fields: fields,
			methods: methods,
			span: declaration.span
		};

	static function abstractWithMembers(declaration:AstAbstract, fields:Array<AstField>,
			methods:Array<AstFunction>):AstAbstract
		return {
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			isExtern: declaration.isExtern,
			metadata: declaration.metadata,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			conformances: declaration.conformances,
			underlying: declaration.underlying,
			fromTypes: declaration.fromTypes,
			toTypes: declaration.toTypes,
			fields: fields,
			methods: methods,
			values: declaration.values,
			isRawEnum: declaration.isRawEnum,
			units: declaration.units,
			dimension: declaration.dimension,
			span: declaration.span
		};

	static function interfaceWithMembers(declaration:AstInterface, fields:Array<AstField>,
			methods:Array<AstFunction>):AstInterface
		return {
			documentationMetadata: declaration.documentationMetadata,
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			bases: declaration.bases,
			fields: fields,
			methods: methods,
			span: declaration.span
		};

	static function fail(message:String, span:SourceSpan):Dynamic
		throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER, message, span));
}
