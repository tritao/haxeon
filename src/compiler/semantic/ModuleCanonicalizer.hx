package compiler.semantic;

import compiler.syntax.Ast.AstTypeConstraint;
import compiler.core.Source.SourceSpan;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;

/** Canonicalizes module-relative syntax into compiler-wide declaration names. */
class ModuleCanonicalizer {
	public static function canonicalFunction(fn:AstFunction, module:String, entry:String, moduleLocals:LocalScope,
			?explicitName:String,
			?moduleAliases:AliasTable):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases;
		var name = explicitName != null ? explicitName : module == entry
			&& fn.name == "main" ? "main" : module + "." + fn.name,
			typeParameters = fn.typeParameters,
			functionAliases = aliases == null || typeParameters == null
				|| typeParameters.length == 0 ? aliases : copyAliases(aliases);
		if (functionAliases != null && typeParameters != null)
			for (parameter in typeParameters)
				functionAliases.set(parameter, parameter);
		var typeConstraints:Null<Array<AstTypeConstraint>> = fn.typeConstraints == null
			? null : [for (constraint in fn.typeConstraints)
			{
				parameter: constraint.parameter,
				type: canonicalType(constraint.type, functionAliases, fn.typeParameters),
				span: constraint.span
			}],
			arguments:Array<AstArgument> = [for (argument in fn.arguments)
				{
					name: argument.name,
					type: canonicalType(argument.type, functionAliases, fn.typeParameters),
					span: argument.span,
					optional: argument.optional,
					defaultValueSpan: argument.defaultValueSpan,
					nameSpan: argument.nameSpan,
					defaultValue: canonicalOptionalExpression(argument.defaultValue, module, entry, locals,
						functionAliases),
					metadata: argument.metadata,
					local: argument.local,
					escapesByDefault: argument.escapesByDefault
				}],
			result = canonicalType(fn.result, functionAliases, fn.typeParameters),
			statements = canonicalBlock(fn.body.statements, module, entry, locals, functionAliases,
				[for (argument in fn.arguments) argument.name]);
		return AstFunctions.withSignature(fn, name, typeConstraints, arguments, result, statements);
	}

	/**
		A block's statements in order. A local binds its name from its
		declaration to the end of the block, and `bound` names (parameters,
		loop or catch variables) bind for the whole block: a bound name shadows
		any module declaration or import of the same name, so it is left for the
		typer to resolve by scope.
	**/
	public static function canonicalBlock(statements:Array<AstStatement>, module:String, entry:String,
			locals:LocalScope, ?aliases:AliasTable,
			?bound:Array<Null<String>>):Array<AstStatement>
		return canonicalScope(statements, null, module, entry, locals, aliases, bound).statements;

	/** A block and its value expression, which sees the block's locals. */
	static function canonicalScope(statements:Array<AstStatement>, value:Null<AstExpression>, module:String,
			entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, bound:Null<Array<Null<String>>>):{
				statements:Array<AstStatement>,
				value:Null<AstExpression>
			} {
		var scope = bound == null ? locals : bindNames(locals, bound),
			owned = scope != locals,
			result:Array<AstStatement> = [];
		for (statement in statements) {
			var declared = switch statement {
				case VarDeclaration(name, _, _, _, _) | ScopedDeclaration(name, _, _, _,
					_) | UninitializedDeclaration(name,
					_, _, _): name;
				case _: null;
			}
			// A local function sees itself; any other initializer sees what was in scope before it.
			var recursive = switch statement {
				case VarDeclaration(_, _, Lambda(_, _, _, _), _, _): true;
				case _: false;
			}
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = bindNames(scope, []);
					owned = true;
				}
				scope.set(declared, false);
			}
			result.push(canonicalStatement(statement, module, entry, scope, aliases));
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = bindNames(scope, []);
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		return {
			statements: result,
			value: value == null ? null : canonicalExpression(value, module, entry, scope, aliases)
		};
	}

	/** `locals` with `names` bound: each maps to false, neither qualified as a module declaration nor resolved as an import. */
	static function bindNames(locals:LocalScope, names:Array<Null<String>>):LocalScope
		return locals.bind(names);

	/** A scope for a function's or method's own type parameters, which shadow program types without changing the module's table. */
	static inline function copyAliases(aliases:AliasTable):AliasTable
		return aliases.child();

	static function combinedTypeParameters(owner:Array<String>, member:Null<Array<String>>):Array<String> {
		if (member == null || member.length == 0)
			return owner;
		if (owner.length == 0)
			return member;
		var result = owner.copy();
		for (parameter in member)
			result.push(parameter);
		return result;
	}

	public static function canonicalName(module:String, entry:String, local:String):String
		return module == entry && local == "main" ? "main" : local.indexOf(".") >= 0 ? local : module + "." + local;

	public static function qualifiedTypeName(packageName:Null<String>, name:String):String
		return packageName == null || packageName.length == 0 ? name : packageName + "." + name;

	/**
	 * The path of a type the module `moduleName` declares: its package and name, or for a private type the module's own path
	 * `pack._Mod.Name`, as Haxe names it. A private type belongs to its module, so each module of a package may declare one of
	 * a name, and no other module reaches it through the package.
	 */
	public static function typePath(moduleName:String, packageName:Null<String>, name:String,
			visibility:compiler.syntax.Ast.AstVisibility):String
		return visibility == compiler.syntax.Ast.AstVisibility.Private
			? qualifiedTypeName(packageName, "_" + compiler.core.QualifiedName.last(moduleName) + "." + name)
			: qualifiedTypeName(packageName, name);

	/**
	 * `path`, a type path or a path through one, as source spells it: a private type's `pack._Mod.Name` is `pack.Name` there, since
	 * no source names the module part. Access metadata (`@:allow`, `@:access`) names types so, as in Haxe.
	 */
	public static function sourceSpelling(path:String):String {
		var parts = path.split(".");
		for (index in 0...parts.length - 1) {
			var part = parts[index];
			if (part.length > 1 && part.charCodeAt(0) == "_".code && isUpperCase(part.charCodeAt(1))) {
				parts.splice(index, 1);
				return parts.join(".");
			}
			if (part.length == 0 || isUpperCase(part.charCodeAt(0)))
				return path;
		}
		return path;
	}

	static inline function isUpperCase(code:Int):Bool
		return code >= "A".code && code <= "Z".code;

	/** `typePath` of the type named `name` that `program`, the module `moduleName`, declares; its package path if none. */
	public static function declaredTypePath(moduleName:String, program:compiler.syntax.Ast.AstProgram,
			name:String):String {
		for (decl in program.classes)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.interfaces)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.enums)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.abstracts)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.aliases)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		return qualifiedTypeName(program.packageName, name);
	}

	public static function sourceDeclarationPath(moduleName:String, declarationName:String):String {
		var primaryName = compiler.core.QualifiedName.last(moduleName);
		return primaryName == declarationName ? moduleName : moduleName + "." + declarationName;
	}

	public static function addDeclaredTypeAliases(aliases:AliasTable, program:compiler.syntax.Ast.AstProgram,
			moduleName:String):Void {
		var packageName = program.packageName;
		for (alias in program.aliases)
			addDeclaredTypeAlias(aliases, moduleName, packageName, alias.name, alias.visibility);
		for (enumDecl in program.enums)
			addDeclaredTypeAlias(aliases, moduleName, packageName, enumDecl.name, enumDecl.visibility);
		for (abstractDecl in program.abstracts)
			addDeclaredTypeAlias(aliases, moduleName, packageName, abstractDecl.name, abstractDecl.visibility);
		for (interfaceDecl in program.interfaces)
			addDeclaredTypeAlias(aliases, moduleName, packageName, interfaceDecl.name, interfaceDecl.visibility);
		for (classDecl in program.classes)
			addDeclaredTypeAlias(aliases, moduleName, packageName, classDecl.name, classDecl.visibility);
	}

	/**
	 * A type the module declares, by its simple name and by its path as source spells it (`pkg.Widget`, `sourceSpelling`). The
	 * path names no module, so elsewhere it is unknown (`ProgramNameIndex.dottedSourceAliases`); in its own module it names the
	 * module's own declaration, as in Haxe.
	 */
	static function addDeclaredTypeAlias(aliases:AliasTable, moduleName:String, packageName:Null<String>, name:String,
			visibility:compiler.syntax.Ast.AstVisibility):Void {
		var path = typePath(moduleName, packageName, name, visibility);
		aliases.set(name, path);
		if (packageName != null && packageName.length > 0)
			aliases.set(qualifiedTypeName(packageName, name), path);
	}

	public static function canonicalAlias(alias:compiler.syntax.Ast.AstTypeAlias, aliases:AliasTable,
			packageName:Null<String>, module:String):compiler.syntax.Ast.AstTypeAlias
		return {
			name: typePath(module, packageName, alias.name, alias.visibility),
			nameSpan: alias.nameSpan,
			metadata: alias.metadata,
			typeParameters: alias.typeParameters,
			typeConstraints: canonicalConstraints(alias.typeConstraints, aliases, alias.typeParameters),
			type: canonicalType(alias.type, aliases, alias.typeParameters),
			visibility: alias.visibility,
			span: alias.span
		};

	public static function canonicalEnum(enumDecl:compiler.syntax.Ast.AstEnum, aliases:AliasTable,
			packageName:Null<String>, module:String,
			entry:String, locals:LocalScope):compiler.syntax.Ast.AstEnum {
		var enumAliases = aliases.child();
		for (parameter in enumDecl.typeParameters) enumAliases.set(parameter, parameter);
		return {
			name: typePath(module, packageName, enumDecl.name, enumDecl.visibility),
			nameSpan: enumDecl.nameSpan,
			typeParameters: enumDecl.typeParameters,
			typeConstraints: canonicalConstraints(enumDecl.typeConstraints, aliases, enumDecl.typeParameters),
			conformances: enumDecl.conformances == null
				? [] : [for (type in enumDecl.conformances) canonicalType(type, aliases, enumDecl.typeParameters)],
			methods: enumDecl.methods == null ? [] : [for (method in enumDecl.methods) canonicalFunction(method, module,
				entry, locals, method.name, enumAliases)],
			fields: enumDecl.fields,
			constants: enumDecl.constants == null ? null : [for (constant in enumDecl.constants)
				{
					name: constant.name,
					visibility: constant.visibility,
					metadata: constant.metadata,
					type: canonicalType(constant.type, aliases, enumDecl.typeParameters),
					defaultValue: canonicalOptionalExpression(constant.defaultValue, module, entry, locals,
						enumAliases),
					span: constant.span
				}],
			metadata: enumDecl.metadata,
			visibility: enumDecl.visibility,
			cases: [for (caseDecl in enumDecl.cases)
				{
					name: caseDecl.name,
					metadata: caseDecl.metadata,
					params: [for (param in caseDecl.params)
						{
							name: param.name,
							type: canonicalType(param.type, aliases, enumDecl.typeParameters),
							optional: param.optional,
							span: param.span
						}],
					constants: caseDecl.constants == null ? null : [for (value in caseDecl.constants)
						{
							name: value.name,
							value: canonicalExpression(value.value, module, entry, locals, enumAliases),
							span: value.span
						}],
					span: caseDecl.span
				}],
			span: enumDecl.span
		};
	}

	public static function canonicalMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>, module:String,
			entry:String, locals:LocalScope,
			aliases:AliasTable):Array<compiler.syntax.Ast.AstMetadata>
		return [for (annotation in metadata)
			{
				name: resolveTypeName(annotation.name, aliases),
				// Access grants name a source path and `@:forward` names fields, not imported expression aliases.
				arguments: annotation.name == "access" || annotation.name == "allow"
					|| annotation.name == "forward" ? annotation.arguments : [
						for (argument in annotation.arguments)
							canonicalExpression(argument, module, entry, locals, aliases)
					],
				span: annotation.span
			}];

	public static function canonicalAbstract(decl:compiler.syntax.Ast.AstAbstract, aliases:AliasTable,
			packageName:Null<String>, module:String, entry:String,
			locals:LocalScope):compiler.syntax.Ast.AstAbstract
		return {
			name: typePath(module, packageName, decl.name, decl.visibility),
			nameSpan: decl.nameSpan,
			isExtern: decl.isExtern,
			visibility: decl.visibility,
			metadata: decl.metadata == null ? null : canonicalMetadata(decl.metadata, module, entry, locals, aliases),
			typeParameters: decl.typeParameters,
			typeConstraints: canonicalConstraints(decl.typeConstraints, aliases, decl.typeParameters),
			conformances: decl.conformances == null
				? null : [for (type in decl.conformances) canonicalType(type, aliases, decl.typeParameters)],
			underlying: canonicalType(decl.underlying, aliases, decl.typeParameters),
			fromTypes: [for (type in decl.fromTypes) canonicalType(type, aliases, decl.typeParameters)],
			toTypes: [for (type in decl.toTypes) canonicalType(type, aliases, decl.typeParameters)],
			fields: [
				for (field in decl.fields)
					canonicalField(field, decl.typeParameters, module, entry, locals, aliases)
			],
			methods: [
				for (method in decl.methods)
					canonicalAbstractMethod(method, decl.typeParameters, module, entry, locals, method.name, aliases)
			],
			values: decl.values == null ? null : [for (value in decl.values)
				{
					name: value.name,
					visibility: value.visibility,
					metadata: canonicalMetadata(value.metadata, module, entry, locals, aliases),
					value: canonicalExpression(value.value, module, entry, locals, aliases),
					span: value.span
				}],
			isRawEnum: decl.isRawEnum,
			span: decl.span
		};

	/**
	 * An abstract's or an interface's variable or property with its type and metadata resolved in the module
	 * (`AbstractProperties`, `InterfaceProperties` check what it may be).
	 */
	static function canonicalField(field:compiler.syntax.Ast.AstField, ownerTypeParameters:Array<String>,
			module:String, entry:String, locals:LocalScope, aliases:AliasTable):compiler.syntax.Ast.AstField
		return {
			name: field.name,
			nameSpan: field.nameSpan,
			visibility: field.visibility,
			metadata: canonicalMetadata(field.metadata, module, entry, locals, aliases),
			type: field.type == null ? null : canonicalType(field.type, aliases, ownerTypeParameters),
			initializer: canonicalOptionalExpression(field.initializer, module, entry, locals, aliases),
			readAccess: field.readAccess,
			writeAccess: field.writeAccess,
			isStatic: field.isStatic,
			isInline: field.isInline,
			isFinal: field.isFinal,
			span: field.span,
			declarationSpan: field.declarationSpan
		};

	static function canonicalAbstractMethod(method:AstFunction, ownerTypeParameters:Array<String>, module:String,
			entry:String,
			moduleLocals:LocalScope, name:String, moduleAliases:AliasTable):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases;
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters),
			methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
		if (parameters.length > 0)
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
		var typeConstraints:Null<Array<AstTypeConstraint>> = method.typeConstraints == null
			? null : [for (constraint in method.typeConstraints)
			{
				parameter: constraint.parameter,
				type: canonicalType(constraint.type, methodAliases, parameters),
				span: constraint.span
			}],
			arguments:Array<AstArgument> = [for (argument in method.arguments)
				{
					name: argument.name,
					type: canonicalType(argument.type, methodAliases, parameters),
					span: argument.span,
					optional: argument.optional,
					defaultValueSpan: argument.defaultValueSpan,
					nameSpan: argument.nameSpan,
					defaultValue: canonicalOptionalExpression(argument.defaultValue, module, entry, locals,
						methodAliases),
					metadata: argument.metadata,
					local: argument.local,
					escapesByDefault: argument.escapesByDefault
				}],
			result = canonicalType(method.result, methodAliases, parameters),
			statements = canonicalBlock(method.body.statements, module, entry, locals, methodAliases,
				[for (argument in method.arguments) argument.name]);
		return AstFunctions.withSignature(method, name, typeConstraints, arguments, result, statements);
	}

	/** `interfaceDecl` with canonical names, and with the accessors its variables and properties imply (`InterfaceFieldAccessors`). */
	public static function canonicalInterface(interfaceDecl:compiler.syntax.Ast.AstInterface, aliases:AliasTable,
			packageName:Null<String>, module:String, entry:String,
			locals:LocalScope):compiler.syntax.Ast.AstInterface {
		var canonical:compiler.syntax.Ast.AstInterface = {
			name: typePath(module, packageName, interfaceDecl.name, interfaceDecl.visibility),
			nameSpan: interfaceDecl.nameSpan,
			typeParameters: interfaceDecl.typeParameters,
			typeConstraints: canonicalConstraints(interfaceDecl.typeConstraints, aliases, interfaceDecl.typeParameters),
			documentationMetadata: interfaceDecl.documentationMetadata,
			visibility: interfaceDecl.visibility,
			bases: [
				for (base in interfaceDecl.bases)
					canonicalType(base, aliases, interfaceDecl.typeParameters)
			],
			fields: [
				for (field in interfaceDecl.fields)
					canonicalField(field, interfaceDecl.typeParameters, module, entry, locals, aliases)
			],
			methods: [
				for (method in interfaceDecl.methods)
					canonicalInterfaceMethod(method, interfaceDecl.typeParameters, aliases, module, entry, locals)
			],
			span: interfaceDecl.span
		};
		var implied = InterfaceFieldAccessors.implied(canonical);
		return implied.length == 0 ? canonical : {
			name: canonical.name,
			nameSpan: canonical.nameSpan,
			typeParameters: canonical.typeParameters,
			typeConstraints: canonical.typeConstraints,
			bases: canonical.bases,
			documentationMetadata: canonical.documentationMetadata,
			visibility: canonical.visibility,
			fields: canonical.fields,
			methods: canonical.methods.concat(implied),
			span: canonical.span
		};
	}

	static function canonicalInterfaceMethod(method:AstFunction, ownerTypeParameters:Array<String>,
			aliases:AliasTable, module:String, entry:String, locals:LocalScope):AstFunction {
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters);
		var typeConstraints:Null<Array<AstTypeConstraint>> = method.typeConstraints == null
			? null : [for (constraint in method.typeConstraints)
			{
				parameter: constraint.parameter,
				type: canonicalType(constraint.type, aliases, parameters),
				span: constraint.span
			}],
			arguments:Array<AstArgument> = [for (argument in method.arguments)
				{
					name: argument.name,
					type: canonicalType(argument.type, aliases, parameters),
					span: argument.span,
					optional: argument.optional,
					defaultValueSpan: argument.defaultValueSpan,
					nameSpan: argument.nameSpan,
					defaultValue: canonicalOptionalExpression(argument.defaultValue, module, entry, locals, aliases),
					metadata: argument.metadata,
					local: argument.local,
					escapesByDefault: argument.escapesByDefault
				}];
		// A default's body (`InterfaceDefaults`) is canonicalized as a method's is, with the type parameters in scope.
		var statements:Array<AstStatement> = [];
		if (method.isDefault == true) {
			var methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
			statements = canonicalBlock(method.body.statements, module, entry, locals, methodAliases,
				[for (argument in method.arguments) argument.name]);
		}
		return AstFunctions.copy(method, method.name, false, method.metadata, method.typeParameters, typeConstraints,
			arguments,
			canonicalType(method.result, aliases, parameters), new AstBody(statements), method.span);
	}

	public static function canonicalConstraints(constraints:Null<Array<AstTypeConstraint>>,
			aliases:AliasTable,
			typeParameters:Array<String>):Null<Array<AstTypeConstraint>>
		return constraints == null ? null : [for (constraint in constraints)
			{
				parameter: constraint.parameter,
				type: canonicalType(constraint.type, aliases, typeParameters),
				span: constraint.span
			}];

	public static function astTypeName(type:compiler.syntax.Ast.AstType):String
		return switch type {
			case ErrorType(_): "_";
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType: "_";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name): name;
			case AppliedType(name,
				arguments): '$name<${[for (argument in arguments) astTypeName(argument)].join(",")}>';
			case ArrayType(element): 'Array<${astTypeName(element)}>';
			case MapType(key, value): 'Map<${astTypeName(key)},${astTypeName(value)}>';
			case NullableType(element): 'Null<${astTypeName(element)}>';
			case FunctionType(arguments, result, _): '(' + [for (argument in arguments) astTypeName(argument)].join(',')
				+ ')->' + astTypeName(result);
			case AnonymousType(fields): '{' + [
				for (field in fields)
					(field.optional ? "?" : "") + field.name + ":" + astTypeName(field.type)
			].join(',') + '}';
		};

	/**
	 * The qualified name of the imported type or member that `path` starts with, or null. A path that starts with a name
	 * declared in this module is left alone: that is how a local declaration shadows an import. Reads, member chains and
	 * assignment targets all qualify a dotted path this way, so they must agree.
	 */
	static function importedReference(path:String, locals:LocalScope, aliases:Null<AliasTable>):Null<String>
		return locals.exists(compiler.core.QualifiedName.first(path)) ? null : resolveOptionalExpressionAlias(path,
			aliases);

	/**
	 * An assignment target is a name, not an expression, so `Cache.entries = x` reaches here as the dotted string
	 * "Cache.entries" and its receiver must be qualified like any other reference to an imported class. A bare name is
	 * a local, a field of `this`, a static of the enclosing class, or a module-level variable of this module (qualified as
	 * reads are), and is never an import.
	 */
	static function canonicalAssignmentTarget(name:String, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, span:SourceSpan):String {
		if (name.indexOf(".") < 0)
			return locals.get(name) == true ? stored(module + "." + name, aliases) : name;
		var imported = importedReference(name, locals, aliases);
		return imported == null ? stored(moduleMemberPath(name, module, entry, locals),
			aliases) : storedImport(name, imported, aliases, span);
	}

	/**
	 * `name` qualified by `module` when it starts with a module-level name of it (`seen`, `seen.length`, `seen.push`), else
	 * `name`. The entry module's `main` stays bare, as the entry point is named.
	 */
	static function moduleMemberPath(name:String, module:String, entry:String, locals:LocalScope):String {
		if (locals.get(compiler.core.QualifiedName.first(name)) != true)
			return name;
		return module == entry && name == "main" ? "main" : module + "." + name;
	}

	/** `path` with a module-level variable it names given where that variable is stored (AliasTable.moduleFieldPath). */
	static inline function stored(path:String, aliases:Null<AliasTable>):String
		return aliases == null ? path : aliases.moduleFieldPath(path);

	/**
	 * `imported`, the qualified form of `written`, named where a module-level variable it names is stored, except that a path
	 * through an imported type names that type's own static when it has one, as in Haxe: with `import pack.Store`,
	 * `Store.count` is class Store's static even when module pack.Store also has a variable `count`, which only the full path
	 * `pack.Store.count` names. A module's variable or function reached through the module's name is recorded at `span` for the
	 * lint rule `module-namespace` (AliasTable.ModuleNamespaceUse).
	 */
	static function storedImport(written:String, imported:String, aliases:Null<AliasTable>, span:SourceSpan):String {
		var member = importedMember(written, imported);
		if (aliases != null && member != null) {
			if (aliases.isTypeStatic(member.qualified))
				return imported;
			if (aliases.isModuleMember(member.qualified))
				aliases.noteNamespaceUse({written: member.written, member: member.qualified, span: span});
		}
		return stored(imported, aliases);
	}

	/**
	 * The member a path through an imported name names (`Store.count.length` => `Store.count`, qualified `pack.Store.count`), or
	 * null for a path written in full (the alias table returns it unchanged) or with nothing after the imported name.
	 */
	static function importedMember(written:String, imported:String):Null<{written:String, qualified:String}> {
		var dot = written.indexOf(".");
		if (dot <= 0 || imported == written)
			return null;
		var next = written.indexOf(".", dot + 1), tail = next < 0 ? "" : written.substr(next);
		return StringTools.endsWith(imported, tail) ? {
			written: written.substr(0, written.length - tail.length),
			qualified: imported.substr(0, imported.length - tail.length)
		} : null;
	}

	/**
	 * The reference of an assignment or increment whose bare target was qualified as a module-level variable, carrying the source
	 * name as a read's does: a local, a member of `this` or a static of the enclosing class of that name takes precedence (typing).
	 */
	static function targetReference(name:String, locals:LocalScope,
			reference:Null<compiler.syntax.Ast.AstReference>):Null<compiler.syntax.Ast.AstReference>
		return name.indexOf(".") >= 0
			|| locals.get(name) != true ? reference : new compiler.syntax.Ast.AstReference(true, name);

	public static function canonicalStatement(s:AstStatement, module:String, entry:String, locals:LocalScope,
			?aliases:AliasTable):AstStatement
		return switch s {
			case AnnotatedStatement(metadata, inner,
				span): AnnotatedStatement(metadata, canonicalStatement(inner, module, entry, locals, aliases), span);
			case ErrorStatement(_): s;
			case UninitializedDeclaration(n, t, span, nameSpan): UninitializedDeclaration(n, canonicalType(t, aliases),
				span, nameSpan);
			case VarDeclaration(n, t, e, span, nameSpan):
				var parameters = switch e {
					case Lambda(_, _, _, _, _, _, generic) if (generic != null): generic.parameters;
					default: null;
				};
				VarDeclaration(n, t == null ? null : canonicalType(t, aliases, parameters),
					canonicalExpression(e, module, entry, locals, aliases), span, nameSpan);
			case ScopedDeclaration(n, t, e, span, nameSpan):
				ScopedDeclaration(n, t == null ? null : canonicalType(t, aliases),
					canonicalExpression(e, module, entry, locals, aliases), span, nameSpan);
			case TemporaryDeclaration(local, t, e, span):
				TemporaryDeclaration(local, t == null ? null : canonicalType(t, aliases),
					canonicalExpression(e, module, entry, locals, aliases), span);
			case TemporaryAssignment(local, e, span):
				TemporaryAssignment(local, canonicalExpression(e, module, entry, locals, aliases), span);
			case DeclaredAssignment(name, declaration, e, span):
				DeclaredAssignment(name, declaration, canonicalExpression(e, module, entry, locals, aliases), span);
			case Assignment(n, e, span, _,
				reference): Assignment(canonicalAssignmentTarget(n, module, entry, locals, aliases, span),
				canonicalExpression(e, module, entry, locals, aliases), span, null,
				targetReference(n, locals, reference));
			case IndexAssignment(array, offset, e,
				span): IndexAssignment(canonicalExpression(array, module, entry, locals, aliases),
				canonicalExpression(offset, module, entry, locals, aliases),
				canonicalExpression(e, module, entry, locals, aliases), span);
			case FieldAssignment(object, field, e,
				span): FieldAssignment(canonicalExpression(object, module, entry, locals, aliases), field,
				canonicalExpression(e, module, entry, locals, aliases), span);
			case Return(e, span): Return(canonicalExpression(e, module, entry, locals, aliases), span);
			case Throw(e, span): Throw(canonicalExpression(e, module, entry, locals, aliases), span);
			case Defer(body, span): Defer(canonicalBlock(body, module, entry, locals, aliases), span);
			case Try(tryBranch, catches, span): Try(canonicalBlock(tryBranch, module, entry, locals, aliases),
				[for (catchClause in catches)
				{
					name: catchClause.name,
					nameSpan: catchClause.nameSpan,
					type: canonicalType(catchClause.type, aliases),
					statements: canonicalBlock(catchClause.statements, module, entry, locals, aliases,
						[catchClause.name]),
					span: catchClause.span
				}], span);
			case ReturnVoid(span): ReturnVoid(span);
			case Break(span): Break(span);
			case Continue(span): Continue(span);
			case Increment(name, delta, span,
				reference): Increment(canonicalAssignmentTarget(name, module, entry, locals, aliases, span),
				delta, span, targetReference(name, locals, reference));
			case If(c, y, n,
				span): If(canonicalExpression(c, module, entry, locals, aliases),
				canonicalBlock(y, module, entry, locals, aliases),
				canonicalBlock(n, module, entry, locals, aliases), span);
			case While(c, b, span): While(canonicalExpression(c, module, entry, locals, aliases),
				canonicalBlock(b, module, entry, locals, aliases), span);
			case DoWhile(b, c, span): DoWhile(canonicalBlock(b, module, entry, locals, aliases),
				canonicalExpression(c, module, entry, locals, aliases), span);
			case ForIn(name, valueName, iterable, body, span, keySpan,
				valueSpan): ForIn(name, valueName, canonicalExpression(iterable, module, entry, locals, aliases),
				canonicalBlock(body, module, entry, locals, aliases, [
					name,
					valueName
				]), span, keySpan, valueSpan);
			case Switch(expression, cases, defaultBranch, hasDefault, span):
				Switch(canonicalExpression(expression, module, entry, locals, aliases), [for (switchCase in cases) {
					var patterns = [for (pattern in switchCase.patterns) canonicalExpression(pattern, module, entry,
						locals, aliases)],
						inner = caseLocals(patterns[0], locals, aliases);
					{
						patterns:patterns,
							guard:canonicalOptionalExpression(switchCase.guard, module, entry, inner, aliases),
							statements:canonicalBlock(switchCase.statements, module, entry, inner, aliases),
							span:switchCase.span
					}
				}], canonicalBlock(defaultBranch, module, entry, locals, aliases), hasDefault,
					span);
			case Expression(e, span): Expression(canonicalExpression(e, module, entry, locals, aliases), span);
		}

	/** A case's guard and body see the bindings of its pattern before module or import names. */
	static function caseLocals(pattern:AstExpression, locals:LocalScope, aliases:Null<AliasTable>):LocalScope {
		var names:Array<Null<String>> = [];
		function collect(value:AstExpression):Void {
			switch value {
				case Variable(name, _, reference):
					var capture = AstPredicates.patternCaptureName(name, reference);
					if (capture != null && (aliases == null || !aliases.isPatternConstant(name)))
						names.push(capture);
				case Capture(name, inner, _):
					names.push(name);
					collect(inner);
				case Extractor(_, inner, _):
					collect(inner);
				case Call(_, arguments, _), ArrayLiteral(arguments, _):
					for (argument in arguments)
						collect(argument);
				case ObjectLiteral(fields, _):
					for (field in fields)
						collect(field.value);
				default:
			}
		}
		collect(pattern);
		return names.length == 0 ? locals : bindNames(locals, names);
	}

	public static function canonicalExpression(e:AstExpression, module:String, entry:String, locals:LocalScope,
			?aliases:AliasTable):AstExpression
		return switch e {
			case AnnotatedExpression(metadata, inner,
				span): AnnotatedExpression(metadata, canonicalExpression(inner, module, entry, locals, aliases), span);
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				StringLiteral(_, _), BoolLiteral(_, _),
				NullLiteral(_),
				Unreachable(_), EmptyExpression(_), BreakExpression(_), ContinueExpression(_),
				ErrorExpression(_), TemporaryVariable(_, _), DeclaredVariable(_, _, _), DefaultArgument(_): e;
			case Variable(name, span, reference):
				var imported = importedReference(name, locals, aliases),
					builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name), name,
						locals, aliases),
					resolved = imported != null ? storedImport(name, imported, aliases,
						span) : builtin != null ? builtin : stored(moduleMemberPath(name, module, entry, locals),
						aliases);
				resolved == name ? e : Variable(resolved, span,
					compiler.syntax.Ast.AstReference.renamed(reference, name));
			case Member(object, name, s):
				var qualifiedName = expressionPath(e),
					imported = qualifiedName == null ? null : importedReference(qualifiedName, locals, aliases),
					// A module-level variable named by its full path (`pack.Mod.x`) is read where it is stored.
					storedPath = qualifiedName == null || imported != null ? null : stored(qualifiedName, aliases);
				var builtin = qualifiedName == null
					|| imported != null ? null : builtinStatic(compiler.runtime.BuiltinMethods
					.staticOfPath(qualifiedName), qualifiedName, locals, aliases);
				if (imported != null) Variable(storedImport(qualifiedName, imported, aliases, s), s);
				else if (builtin != null) Variable(builtin, s);
				else if (storedPath != null && storedPath != qualifiedName) Variable(storedPath, s);
				else Member(canonicalExpression(object, module, entry, locals, aliases), name, s);
			case Add(a, b, s): Add(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Sub(a, b, s): Sub(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Mul(a, b, s): Mul(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Div(a, b, s): Div(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Mod(a, b, s): Mod(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case BitAnd(a, b, s): BitAnd(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case BitXor(a, b, s): BitXor(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case BitOr(a, b, s): BitOr(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case ShiftLeft(a, b,
				s): ShiftLeft(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case ShiftRight(a, b,
				s): ShiftRight(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case UnsignedShiftRight(a, b, s):
				UnsignedShiftRight(canonicalExpression(a, module, entry, locals, aliases),
					canonicalExpression(b, module, entry, locals, aliases), s);
			case Negate(value, s): Negate(canonicalExpression(value, module, entry, locals, aliases), s);
			case Less(a, b, s): Less(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case LessEqual(a, b,
				s): LessEqual(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Greater(a, b, s): Greater(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case GreaterEqual(a, b,
				s): GreaterEqual(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Equal(a, b, s): Equal(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case NotEqual(a, b, s): NotEqual(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Not(value, s): Not(canonicalExpression(value, module, entry, locals, aliases), s);
			case Propagate(value, s): Propagate(canonicalExpression(value, module, entry, locals, aliases), s);
			case And(a, b, s): And(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Or(a, b, s): Or(canonicalExpression(a, module, entry, locals, aliases),
				canonicalExpression(b, module, entry, locals, aliases), s);
			case Conditional(predicate, whenTrue, whenFalse, s):
				Conditional(canonicalExpression(predicate, module, entry, locals, aliases),
					canonicalExpression(whenTrue, module, entry, locals, aliases),
					canonicalExpression(whenFalse, module, entry, locals, aliases), s);
			case BlockExpression(statements, value, s):
				var block = canonicalScope(statements, value, module, entry, locals, aliases, null);
				BlockExpression(block.statements, block.value, s);
			case AssignmentValue(store, s):
				AssignmentValue(canonicalStatement(store, module, entry, locals, aliases), s);
			case ThrowExpression(value, s): ThrowExpression(canonicalExpression(value, module, entry, locals, aliases),
				s);
			case Capture(name, pattern, s): Capture(name, canonicalExpression(pattern, module, entry, locals, aliases),
				s);
			case Spread(value, s): Spread(canonicalExpression(value, module, entry, locals, aliases), s);
			case NamedArgument(name, value, s):
				NamedArgument(name, canonicalExpression(value, module, entry, locals, aliases), s);
			case Extractor(expression, pattern, s):
				Extractor(canonicalExpression(expression, module, entry, locals, aliases),
					canonicalExpression(pattern, module, entry, locals, aliases), s);
			case Cast(value, target, s):
				Cast(canonicalExpression(value, module, entry, locals, aliases), canonicalOptionalType(target, aliases),
					s);
			case CheckType(value, type, s):
				CheckType(canonicalExpression(value, module, entry, locals, aliases), canonicalType(type, aliases), s);
			case TextOf(value, s):
				TextOf(canonicalExpression(value, module, entry, locals, aliases), s);
			case IsType(value, type, s):
				IsType(canonicalExpression(value, module, entry, locals, aliases), canonicalType(type, aliases), s);
			case GenericCall(written, typeArguments, s):
				GenericCall(canonicalExpression(written, module, entry, locals, aliases),
					[for (type in typeArguments) canonicalType(type, aliases)], s);
			case SwitchExpression(subject, cases, fallback, s):
				SwitchExpression(canonicalExpression(subject, module, entry, locals, aliases),
					[for (switchCase in cases) {
						var patterns = [for (pattern in switchCase.patterns) canonicalExpression(pattern, module, entry,
							locals, aliases)],
							inner = caseLocals(patterns[0], locals, aliases);
						{
							patterns:patterns,
								guard:canonicalOptionalExpression(switchCase.guard, module, entry, inner, aliases),
								result:canonicalExpression(switchCase.result, module, entry, inner, aliases),
								span:switchCase.span
						}
					}], canonicalOptionalExpression(fallback, module, entry, locals, aliases), s);
			case ObjectLiteral(fields, s): ObjectLiteral([for (field in fields)
				{
					name: field.name, value: canonicalExpression(field.value, module, entry, locals, aliases),
					span: field.span
				}], s);
			case ArrayLiteral(values,
				s): ArrayLiteral([for (value in values) canonicalExpression(value, module, entry, locals, aliases)], s);
			case MapLiteral(entries, s): MapLiteral([for (mapEntry in entries)
				{
					key: canonicalExpression(mapEntry.key, module, entry, locals, aliases),
					value: canonicalExpression(mapEntry.value, module, entry, locals, aliases),
					span: mapEntry.span
				}], s);
			case ArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, s, keySpan, valueSpan):
				var inner = bindNames(locals, [keyName, valueName]);
				ArrayComprehension(keyName, valueName, canonicalExpression(iterable, module, entry, locals, aliases),
					canonicalOptionalExpression(predicate, module, entry, inner, aliases),
					canonicalExpression(value, module, entry, inner, aliases),
					flattened, s, keySpan, valueSpan);
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, s, keySpan, valueSpan):
				var inner = bindNames(locals, [keyName, valueName]);
				MapComprehension(keyName, valueName, canonicalExpression(iterable, module, entry, locals, aliases),
					canonicalOptionalExpression(predicate, module, entry, inner, aliases),
					canonicalExpression(key, module, entry, inner, aliases),
					canonicalExpression(value, module, entry, inner, aliases), s, keySpan, valueSpan);
			case Range(start, rangeEnd,
				s): Range(canonicalExpression(start, module, entry, locals, aliases),
				canonicalExpression(rangeEnd, module, entry, locals, aliases), s);
			case Call(name, args, s, reference):
				var arguments = [for (argument in args) canonicalExpression(argument, module, entry, locals, aliases)],
					// A method of a built-in type's static (`Int.MIN.abs()`) is called on the value.
					receiver = builtinStatic(compiler.runtime.BuiltinMethods.staticReceiverOf(name), name, locals,
						aliases);
				if (receiver != null)
					return MethodCall(Variable(receiver, s), name.substr(name.lastIndexOf(".") + 1), arguments, s);
				var local = locals.get(compiler.core.QualifiedName.first(name)) == false,
					imported = local ? null : resolveOptionalExpressionAlias(name, aliases),
					builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name), name,
						locals, aliases),
					resolved = imported != null ? storedImport(name, imported, aliases,
						s) : builtin != null ? builtin : stored(moduleMemberPath(name, module, entry, locals), aliases);
				Call(resolved, arguments, s,
					resolved == name ? reference : compiler.syntax.Ast.AstReference.renamed(reference,
					name));
			case NativeLayoutQuery(kind, type, field, s): NativeLayoutQuery(kind, canonicalType(type, aliases), field,
				s);
			case KeyPathLiteral(root, fields, s):
				var pathRoot = root, pathFields = fields;
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							if (aliases != null && aliases.exists(candidate)
								&& !aliases.exists(EXPRESSION_ONLY_PREFIX + candidate)) {
								pathRoot = NamedType(resolveTypeName(candidate, aliases));
								var suffix = name.substr(candidate.length);
								pathFields = (suffix.length == 0 ? [] : suffix.substr(1).split(".")).concat(fields);
								break;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default: pathRoot = canonicalType(root, aliases);
				}
				KeyPathLiteral(pathRoot, pathFields, s);
			case ClosureCall(callee, args, s):
				ClosureCall(canonicalExpression(callee, module, entry, locals, aliases),
					[for (a in args) canonicalExpression(a, module, entry, locals, aliases)], s);
			case MethodCall(object, name, args,
				s): MethodCall(canonicalExpression(object, module, entry, locals, aliases), name,
				[for (a in args) canonicalExpression(a, module, entry, locals, aliases)], s);
			case New(typeName, args, s): New(resolveTypeName(typeName, aliases),
				[for (a in args) canonicalExpression(a, module, entry, locals, aliases)], s);
			case NewGeneric(typeName, typeArguments, args, s):
				NewGeneric(resolveTypeName(typeName, aliases),
					[for (type in typeArguments) canonicalType(type, aliases)],
					[for (a in args) canonicalExpression(a, module, entry, locals, aliases)], s);
			case NewArray(element, length, s): NewArray(canonicalType(element, aliases),
				canonicalExpression(length, module, entry, locals, aliases), s);
			case NewMap(key, value, s): NewMap(canonicalType(key, aliases), canonicalType(value, aliases), s);
			case Index(array, offset,
				s): Index(canonicalExpression(array, module, entry, locals, aliases),
				canonicalExpression(offset, module, entry, locals, aliases), s);
			case PostfixIncrement(target, delta,
				s): PostfixIncrement(canonicalExpression(target, module, entry, locals, aliases), delta, s);
			case Lambda(arguments, body, identity, s, isInline, isNamed, generic):
				if (generic != null && aliases != null) {
					aliases = copyAliases(aliases);
					for (parameter in generic.parameters)
						aliases.set(parameter, parameter);
				}
				Lambda([for (argument in arguments)
					{
						name: argument.name,
						type: canonicalType(argument.type, aliases),
						span: argument.span,
						// A local function's optional parameters and defaults let calls omit them.
						optional: argument.optional,
						defaultValue: canonicalOptionalExpression(argument.defaultValue, module, entry, locals,
							aliases),
						metadata: argument.metadata,
						local: argument.local,
						escapesByDefault: argument.escapesByDefault
					}],
					canonicalBlock(body, module, entry, locals, aliases,
					[for (argument in arguments) argument.name]), identity, s, isInline, isNamed,
					generic == null ? null : {
						parameters: generic.parameters,
						constraints: canonicalConstraints(generic.constraints, aliases, generic.parameters)
					});
		}

	public static function canonicalOptionalExpression(e:Null<AstExpression>, module:String, entry:String,
			locals:LocalScope,
			aliases:Null<AliasTable>):Null<AstExpression> {
		if (e == null)
			return null;
		return canonicalExpression(e, module, entry, locals, aliases);
	}

	public static function canonicalOptionalType(type:Null<compiler.syntax.Ast.AstType>,
			aliases:Null<AliasTable>):Null<compiler.syntax.Ast.AstType> {
		if (type == null)
			return null;
		return canonicalType(type, aliases);
	}

	/**
		Marks an alias that only expressions resolve. An imported enum
		constructor shares its short name's alias entry with types, so without
		the mark a type position such as `catch (_:Dynamic)` would resolve to a
		constructor named `Dynamic`.
	**/
	static final EXPRESSION_ONLY_PREFIX = "#expression:";

	/** The type a name an expression alias took resolved to (`addExpressionAlias`). */
	static final SHADOWED_TYPE_PREFIX = "#shadowed-type:";

	/** Aliases `name` to `target` in expressions, leaving type positions untouched. */
	/**
	 * `name` as `target` in expressions only. A type the name resolved to before (a type of the package or the program, which an
	 * imported constructor comes before in an expression) is what it still resolves to in a type position.
	 */
	public static function addExpressionAlias(aliases:AliasTable, name:String, target:String):Void {
		var shadowedType = aliases.get(name);
		if (shadowedType != null)
			aliases.set(SHADOWED_TYPE_PREFIX + name, shadowedType);
		aliases.set(name, target);
		aliases.set(EXPRESSION_ONLY_PREFIX + name, target);
	}

	public static function resolveTypeName(name:String, aliases:Null<AliasTable>):String {
		if (aliases == null)
			return name;
		var availableAliases:AliasTable = aliases;
		if (!availableAliases.exists(name))
			return name;
		if (availableAliases.exists(EXPRESSION_ONLY_PREFIX + name))
			return availableAliases.get(SHADOWED_TYPE_PREFIX + name) ?? name;
		return availableAliases.get(name);
	}

	public static function resolveOptionalTypeName(name:Null<String>, aliases:Null<AliasTable>):Null<String> {
		if (name == null)
			return null;
		return resolveTypeName(name, aliases);
	}

	public static function resolveExpressionAlias(name:String, aliases:AliasTable):Null<String> {
		var candidate = name;
		while (true) {
			if (aliases.exists(candidate)) {
				var resolved = aliases.get(candidate),
					suffix = name.substring(candidate.length, name.length);
				return resolved + suffix;
			}
			var parent = compiler.core.QualifiedName.parentOrEmpty(candidate);
			if (parent.length == 0)
				return null;
			candidate = parent;
		}
	}

	/**
	 * `member`, the built-in type's static that the dotted `path` names (`BuiltinMethods`, `Int.MAX`), where no local or import
	 * has the type's name, which then names that instead; null when `member` is.
	 */
	static function builtinStatic(member:Null<String>, path:String, locals:LocalScope,
			aliases:Null<AliasTable>):Null<String>
		return member == null || locals.exists(compiler.core.QualifiedName.first(path))
			|| resolveOptionalExpressionAlias(path, aliases) != null ? null : member;

	public static function resolveOptionalExpressionAlias(name:String, aliases:Null<AliasTable>):Null<String> {
		if (aliases == null)
			return null;
		return resolveExpressionAlias(name, aliases);
	}

	static function expressionPath(expression:AstExpression):Null<String>
		return switch expression {
			case Variable(name, _): name;
			case Member(object, name, _):
				var prefix = expressionPath(object);
				prefix == null ? null : prefix + "." + name;
			case _: null;
		};

	public static function canonicalType(type:compiler.syntax.Ast.AstType, aliases:Null<AliasTable>,
			?typeParameters:Array<String>):compiler.syntax.Ast.AstType
		return switch type {
			case NativeAbstractType(declaration, tag): NativeAbstractType(resolveTypeName(declaration, aliases), tag);
			case NamedType(name): NamedType(typeParameters != null
				&& typeParameters.indexOf(name) >= 0 ? name : resolveTypeName(name, aliases));
			case AppliedType(name, arguments): AppliedType(resolveTypeName(name, aliases), [
				for (argument in arguments)
					canonicalType(argument, aliases, typeParameters)
			]);
			case ArrayType(element): ArrayType(canonicalType(element, aliases, typeParameters));
			case MapType(key, value): MapType(canonicalType(key, aliases, typeParameters),
				canonicalType(value, aliases, typeParameters));
			case NullableType(element): NullableType(canonicalType(element, aliases, typeParameters));
			case FunctionType(arguments,
				result,
				flags): FunctionType([for (argument in arguments) canonicalType(argument, aliases, typeParameters)],
				canonicalType(result, aliases, typeParameters), flags);
			case AnonymousType(fields): AnonymousType([for (field in fields)
				{
					name: field.name,
					type: canonicalType(field.type, aliases, typeParameters),
					optional: field.optional,
					isFinal: field.isFinal,
					metadata: field.metadata,
					span: field.span
				}]);
			default: type;
		};
}
