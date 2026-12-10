package compiler.semantic;

import compiler.syntax.Ast.AstTypeConstraint;
import compiler.core.Source.SourceSpan;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstBodyArgument;
import compiler.syntax.AstBody.AstBodyCatch;
import compiler.syntax.AstBody.AstBodyLambda;
import compiler.syntax.AstBody.AstBodySwitchCase;
import compiler.syntax.AstBody.AstBodySwitchExprCase;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;

private final class CanonicalChanges {
	public var count:Int = 0;

	public inline function new() {}
}

/** Canonicalizes module-relative syntax into compiler-wide declaration names. */
class ModuleCanonicalizer {
	public static function canonicalFunction(fn:AstFunction, module:String, entry:String, moduleLocals:LocalScope,
			?explicitName:String, ?moduleAliases:AliasTable, ?bodyBuilder:AstBodyBuilder):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases, changes = new CanonicalChanges();
		var name = explicitName != null ? explicitName : module == entry
			&& fn.name == "main" ? "main" : module + "." + fn.name,
			typeParameters = fn.typeParameters,
			functionAliases = aliases == null || typeParameters == null
				|| typeParameters.length == 0 ? aliases : copyAliases(aliases);
		if (functionAliases != null && typeParameters != null)
			for (parameter in typeParameters)
				functionAliases.set(parameter, parameter);
		var typeConstraints = functionAliases == null ? fn.typeConstraints : rewriteConstraints(fn.typeConstraints,
			functionAliases, fn.typeParameters, changes),
			arguments = rewriteArguments(fn.arguments, module, entry, locals, functionAliases, fn.typeParameters,
				changes),
			result = rewriteType(fn.result, functionAliases, fn.typeParameters, changes),
			bodyScope = bindArguments(locals, fn.arguments),
			body = canonicalizeBody(fn.body, module, entry, bodyScope, bodyScope != locals, functionAliases,
				bodyBuilder);
		return AstFunctions.withSignatureBody(fn, name, typeConstraints, arguments, result, body);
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
			?bound:Array<Null<String>>):Array<AstStatement> {
		if (statements.length == 0)
			return statements;
		var scope = bound == null ? locals : bindNames(locals, bound);
		return rewriteBlockWithScope(statements, module, entry, scope, scope != locals, aliases,
			new CanonicalChanges());
	}

	static function rewriteBlock(statements:Array<AstStatement>, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstStatement> {
		if (statements.length == 0)
			return statements;
		return rewriteBlockWithScope(statements, module, entry, locals, false, aliases, changes);
	}

	static function rewriteBlockWithScope(statements:Array<AstStatement>, module:String, entry:String,
			scope:LocalScope, owned:Bool, aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstStatement> {
		var length = statements.length;
		if (length == 0)
			return statements;
		var result:Null<Array<AstStatement>> = null;
		for (i in 0...length) {
			var statement = statements[i];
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
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			var mark = changes.count,
				next = rewriteStatement(statement, module, entry, scope, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = statements.slice(0, i);
				result.push(next);
			}
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		return result == null ? statements : result;
	}

	/** A block expression and its value expression, which sees the block's locals. */
	static function rewriteBlockExpression(original:AstExpression, statements:Array<AstStatement>,
			value:Null<AstExpression>, span:SourceSpan, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstExpression {
		var scope = locals,
			owned = false,
			length = statements.length,
			result:Null<Array<AstStatement>> = null,
			blockMark = changes.count;
		for (i in 0...length) {
			var statement = statements[i];
			var declared = switch statement {
				case VarDeclaration(name, _, _, _, _) | ScopedDeclaration(name, _, _, _,
					_) | UninitializedDeclaration(name,
					_, _, _): name;
				case _: null;
			}
			var recursive = switch statement {
				case VarDeclaration(_, _, Lambda(_, _, _, _), _, _): true;
				case _: false;
			}
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			var mark = changes.count,
				next = rewriteStatement(statement, module, entry, scope, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = statements.slice(0, i);
				result.push(next);
			}
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		var nextStatements = result == null ? statements : result,
			nextValue = value == null ? null : rewriteExpression(value, module, entry, scope, aliases, changes);
		return changes.count == blockMark ? original : BlockExpression(nextStatements, nextValue, span);
	}

	/** `locals` with `names` bound: each maps to false, neither qualified as a module declaration nor resolved as an import. */
	static function bindNames(locals:LocalScope, names:Array<Null<String>>):LocalScope
		return locals.bind(names);

	static function bindArguments(locals:LocalScope, arguments:Array<AstArgument>):LocalScope {
		if (arguments.length == 0)
			return locals;
		var scope = locals, owned = false;
		for (argument in arguments)
			if (scope.get(argument.name) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(argument.name, false);
			}
		return scope;
	}

	static function rewriteArguments(arguments:Array<AstArgument>, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, typeParameters:Null<Array<String>>,
			changes:CanonicalChanges):Array<AstArgument> {
		var length = arguments.length;
		if (length == 0)
			return arguments;
		var result:Null<Array<AstArgument>> = null;
		for (i in 0...length) {
			var argument = arguments[i],
				mark = changes.count,
				nextType = rewriteType(argument.type, aliases, typeParameters, changes),
				nextDefault = rewriteOptionalExpression(argument.defaultValue, module, entry, locals, aliases, changes);
			if (changes.count == mark) {
				if (result != null)
					result.push(argument);
				continue;
			}
			if (result == null)
				result = arguments.slice(0, i);
			result.push({
				name: argument.name,
				type: nextType,
				span: argument.span,
				optional: argument.optional,
				defaultValueSpan: argument.defaultValueSpan,
				nameSpan: argument.nameSpan,
				defaultValue: nextDefault,
				metadata: argument.metadata,
				local: argument.local,
				escapesByDefault: argument.escapesByDefault
			});
		}
		return result == null ? arguments : result;
	}

	static function rewriteExpressions(items:Array<AstExpression>, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstExpression> {
		var length = items.length;
		if (length == 0)
			return items;
		var result:Null<Array<AstExpression>> = null;
		for (i in 0...length) {
			var item = items[i],
				mark = changes.count,
				next = rewriteExpression(item, module, entry, locals, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = items.slice(0, i);
				result.push(next);
			}
		}
		return result == null ? items : result;
	}

	static function rewriteTypes(items:Array<compiler.syntax.Ast.AstType>, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, changes:CanonicalChanges):Array<compiler.syntax.Ast.AstType> {
		var length = items.length;
		if (length == 0)
			return items;
		var result:Null<Array<compiler.syntax.Ast.AstType>> = null;
		for (i in 0...length) {
			var item = items[i],
				mark = changes.count,
				next = rewriteType(item, aliases, typeParameters, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = items.slice(0, i);
				result.push(next);
			}
		}
		return result == null ? items : result;
	}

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
			aliases:AliasTable):Array<compiler.syntax.Ast.AstMetadata> {
		var length = metadata.length;
		if (length == 0)
			return metadata;
		var changes = new CanonicalChanges(),
			result:Null<Array<compiler.syntax.Ast.AstMetadata>> = null;
		for (i in 0...length) {
			var annotation = metadata[i],
				mark = changes.count,
				nextName = resolveTypeName(annotation.name, aliases),
				// Access grants name a source path and `@:forward` names fields, not imported expression aliases.
				nextArgs = annotation.name == "access" || annotation.name == "allow"
					|| annotation.name == "forward" ? annotation.arguments : rewriteExpressions(annotation.arguments,
					module, entry, locals, aliases, changes);
			if (nextName == annotation.name && changes.count == mark) {
				if (result != null)
					result.push(annotation);
				continue;
			}
			if (result == null)
				result = metadata.slice(0, i);
			result.push({
				name: nextName,
				arguments: nextArgs,
				span: annotation.span
			});
		}
		return result == null ? metadata : result;
	}

	public static function canonicalAbstract(decl:compiler.syntax.Ast.AstAbstract, aliases:AliasTable,
			packageName:Null<String>, module:String, entry:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder):compiler.syntax.Ast.AstAbstract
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
					canonicalAbstractMethod(method, decl.typeParameters, module, entry, locals, method.name, aliases,
						bodyBuilder)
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
			entry:String, moduleLocals:LocalScope, name:String, moduleAliases:AliasTable,
			?bodyBuilder:AstBodyBuilder):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases;
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters),
			methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
		if (parameters.length > 0)
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
		var changes = new CanonicalChanges(),
			typeConstraints = rewriteConstraints(method.typeConstraints, methodAliases, parameters, changes),
			arguments = rewriteArguments(method.arguments, module, entry, locals, methodAliases, parameters, changes),
			result = rewriteType(method.result, methodAliases, parameters, changes),
			bodyScope = bindArguments(locals, method.arguments),
			body = canonicalizeBody(method.body, module, entry, bodyScope, bodyScope != locals, methodAliases,
				bodyBuilder);
		return AstFunctions.withSignatureBody(method, name, typeConstraints, arguments, result, body);
	}

	/** `interfaceDecl` with canonical names, and with the accessors its variables and properties imply (`InterfaceFieldAccessors`). */
	public static function canonicalInterface(interfaceDecl:compiler.syntax.Ast.AstInterface, aliases:AliasTable,
			packageName:Null<String>, module:String, entry:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder):compiler.syntax.Ast.AstInterface {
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
					canonicalInterfaceMethod(method, interfaceDecl.typeParameters, aliases, module, entry, locals,
						bodyBuilder)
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
			aliases:AliasTable, module:String, entry:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder):AstFunction {
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters);
		var changes = new CanonicalChanges(),
			typeConstraints = rewriteConstraints(method.typeConstraints, aliases, parameters, changes),
			arguments = rewriteArguments(method.arguments, module, entry, locals, aliases, parameters, changes);
		// A default's body (`InterfaceDefaults`) is canonicalized as a method's is, with the type parameters in scope.
		var body:AstBody = AstBody.emptyColumnar();
		if (method.isDefault == true) {
			var methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
			var bodyScope = bindArguments(locals, method.arguments);
			body = canonicalizeBody(method.body, module, entry, bodyScope, bodyScope != locals, methodAliases,
				bodyBuilder);
		}
		return AstFunctions.copy(method, method.name, false, method.metadata, method.typeParameters, typeConstraints,
			arguments,
			canonicalType(method.result, aliases, parameters), body, method.span);
	}

	public static function canonicalConstraints(constraints:Null<Array<AstTypeConstraint>>,
			aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>):Null<Array<AstTypeConstraint>>
		return rewriteConstraints(constraints, aliases, typeParameters, new CanonicalChanges());

	static function rewriteConstraints(constraints:Null<Array<AstTypeConstraint>>,
			aliases:Null<AliasTable>, typeParameters:Null<Array<String>>,
			changes:CanonicalChanges):Null<Array<AstTypeConstraint>> {
		if (constraints == null || constraints.length == 0)
			return constraints;
		var result:Null<Array<AstTypeConstraint>> = null;
		for (i in 0...constraints.length) {
			var constraint = constraints[i],
				mark = changes.count,
				nextType = rewriteType(constraint.type, aliases, typeParameters, changes);
			if (changes.count == mark) {
				if (result != null)
					result.push(constraint);
				continue;
			}
			if (result == null)
				result = constraints.slice(0, i);
			result.push({
				parameter: constraint.parameter,
				type: nextType,
				span: constraint.span
			});
		}
		return result == null ? constraints : result;
	}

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
		return rewriteStatement(s, module, entry, locals, aliases, new CanonicalChanges());

	static function rewriteStatement(s:AstStatement, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstStatement
		return switch s {
			case AnnotatedStatement(metadata, inner, span):
				var mark = changes.count,
					nextInner = rewriteStatement(inner, module, entry, locals, aliases, changes);
				changes.count == mark ? s : AnnotatedStatement(metadata, nextInner, span);
			case ErrorStatement(_), ReturnVoid(_), Break(_), Continue(_): s;
			case UninitializedDeclaration(n, t, span, nameSpan):
				var mark = changes.count,
					nextType = rewriteType(t, aliases, null, changes);
				changes.count == mark ? s : UninitializedDeclaration(n, nextType, span, nameSpan);
			case VarDeclaration(n, t, e, span, nameSpan):
				var mark = changes.count,
					parameters = switch e {
						case Lambda(_, _, _, _, _, _, generic) if (generic != null): generic.parameters;
						default: null;
					};
				var nextType = t == null ? null : rewriteType(t, aliases, parameters, changes),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : VarDeclaration(n, nextType, nextExpr, span, nameSpan);
			case ScopedDeclaration(n, t, e, span, nameSpan):
				var mark = changes.count,
					nextType = t == null ? null : rewriteType(t, aliases, null, changes),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : ScopedDeclaration(n, nextType, nextExpr, span, nameSpan);
			case TemporaryDeclaration(local, t, e, span):
				var mark = changes.count,
					nextType = t == null ? null : rewriteType(t, aliases, null, changes),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : TemporaryDeclaration(local, nextType, nextExpr, span);
			case TemporaryAssignment(local, e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : TemporaryAssignment(local, nextExpr, span);
			case DeclaredAssignment(name, declaration, e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : DeclaredAssignment(name, declaration, nextExpr, span);
			case Assignment(n, e, span, assignmentType, reference):
				var mark = changes.count,
					nextTarget = canonicalAssignmentTarget(n, module, entry, locals, aliases, span),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes),
					nextRef = targetReference(n, locals, reference);
				if (assignmentType == null && nextTarget == n && nextRef == reference && changes.count == mark)
					s;
				else {
					if (changes.count == mark)
						changes.count++;
					Assignment(nextTarget, nextExpr, span, null, nextRef);
				}
			case IndexAssignment(array, offset, e, span):
				var mark = changes.count,
					nextArray = rewriteExpression(array, module, entry, locals, aliases, changes),
					nextOffset = rewriteExpression(offset, module, entry, locals, aliases, changes),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : IndexAssignment(nextArray, nextOffset, nextExpr, span);
			case FieldAssignment(object, field, e, span):
				var mark = changes.count,
					nextObject = rewriteExpression(object, module, entry, locals, aliases, changes),
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : FieldAssignment(nextObject, field, nextExpr, span);
			case Return(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : Return(nextExpr, span);
			case Throw(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : Throw(nextExpr, span);
			case Defer(body, span):
				var mark = changes.count,
					nextBody = rewriteBlock(body, module, entry, locals, aliases, changes);
				changes.count == mark ? s : Defer(nextBody, span);
			case Try(tryBranch, catches, span):
				var mark = changes.count,
					nextTry = rewriteBlock(tryBranch, module, entry, locals, aliases, changes),
					nextCatches:Null<Array<compiler.syntax.Ast.AstCatch>> = null;
				for (i in 0...catches.length) {
					var catchClause = catches[i],
						catchMark = changes.count,
						nextType = rewriteType(catchClause.type, aliases, null, changes),
						catchScope = locals.bindOne(catchClause.name),
						nextStatements = rewriteBlockWithScope(catchClause.statements, module, entry, catchScope,
							catchScope != locals, aliases, changes);
					if (changes.count == catchMark) {
						if (nextCatches != null)
							nextCatches.push(catchClause);
						continue;
					}
					if (nextCatches == null)
						nextCatches = catches.slice(0, i);
					nextCatches.push({
						name: catchClause.name,
						nameSpan: catchClause.nameSpan,
						type: nextType,
						statements: nextStatements,
						span: catchClause.span
					});
				}
				changes.count == mark ? s : Try(nextTry, nextCatches == null ? catches : nextCatches, span);
			case Increment(name, delta, span, reference):
				var nextTarget = canonicalAssignmentTarget(name, module, entry, locals, aliases, span),
					nextRef = targetReference(name, locals, reference);
				if (nextTarget == name && nextRef == reference)
					s;
				else {
					changes.count++;
					Increment(nextTarget, delta, span, nextRef);
				}
			case If(c, y, n, span):
				var mark = changes.count,
					nextCond = rewriteExpression(c, module, entry, locals, aliases, changes),
					nextYes = rewriteBlock(y, module, entry, locals, aliases, changes),
					nextNo = rewriteBlock(n, module, entry, locals, aliases, changes);
				changes.count == mark ? s : If(nextCond, nextYes, nextNo, span);
			case While(c, b, span):
				var mark = changes.count,
					nextCond = rewriteExpression(c, module, entry, locals, aliases, changes),
					nextBody = rewriteBlock(b, module, entry, locals, aliases, changes);
				changes.count == mark ? s : While(nextCond, nextBody, span);
			case DoWhile(b, c, span):
				var mark = changes.count,
					nextBody = rewriteBlock(b, module, entry, locals, aliases, changes),
					nextCond = rewriteExpression(c, module, entry, locals, aliases, changes);
				changes.count == mark ? s : DoWhile(nextBody, nextCond, span);
			case ForIn(name, valueName, iterable, body, span, keySpan, valueSpan):
				var mark = changes.count,
					nextIterable = rewriteExpression(iterable, module, entry, locals, aliases, changes),
					loopScope = locals.bindTwo(name, valueName),
					nextBody = rewriteBlockWithScope(body, module, entry, loopScope, loopScope != locals, aliases,
						changes);
				changes.count == mark ? s : ForIn(name, valueName, nextIterable, nextBody, span, keySpan, valueSpan);
			case Switch(expression, cases, defaultBranch, hasDefault, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(expression, module, entry, locals, aliases, changes),
					nextCases:Null<Array<compiler.syntax.Ast.AstSwitchCase>> = null;
				for (i in 0...cases.length) {
					var switchCase = cases[i],
						caseMark = changes.count,
						nextPatterns = rewriteExpressions(switchCase.patterns, module, entry, locals, aliases, changes),
						inner = caseLocals(nextPatterns[0], locals, aliases),
						nextGuard = rewriteOptionalExpression(switchCase.guard, module, entry, inner, aliases, changes),
						nextStatements = rewriteBlockWithScope(switchCase.statements, module, entry, inner,
							inner != locals, aliases, changes);
					if (changes.count == caseMark) {
						if (nextCases != null)
							nextCases.push(switchCase);
						continue;
					}
					if (nextCases == null)
						nextCases = cases.slice(0, i);
					nextCases.push({
						patterns: nextPatterns,
						guard: nextGuard,
						statements: nextStatements,
						span: switchCase.span
					});
				}
				var nextDefault = rewriteBlock(defaultBranch, module, entry, locals, aliases, changes);
				changes.count == mark ? s : Switch(nextExpr, nextCases == null ? cases : nextCases, nextDefault,
					hasDefault, span);
			case Expression(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, entry, locals, aliases, changes);
				changes.count == mark ? s : Expression(nextExpr, span);
		}

	/** A case's guard and body see the bindings of its pattern before module or import names. */
	static function caseLocals(pattern:AstExpression, locals:LocalScope, aliases:Null<AliasTable>):LocalScope {
		var names:Null<Array<Null<String>>> = null;
		function collect(value:AstExpression):Void {
			switch value {
				case Variable(name, _, reference):
					var capture = AstPredicates.patternCaptureName(name, reference);
					if (capture != null && (aliases == null || !aliases.isPatternConstant(name))) {
						if (names == null)
							names = [];
						names.push(capture);
					}
				case Capture(name, inner, _):
					if (names == null)
						names = [];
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
		return names == null ? locals : bindNames(locals, names);
	}

	public static function canonicalExpression(e:AstExpression, module:String, entry:String, locals:LocalScope,
			?aliases:AliasTable):AstExpression
		return rewriteExpression(e, module, entry, locals, aliases, new CanonicalChanges());

	static function rewriteExpression(e:AstExpression, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstExpression
		return switch e {
			case AnnotatedExpression(metadata, inner, span):
				var mark = changes.count,
					nextInner = rewriteExpression(inner, module, entry, locals, aliases, changes);
				changes.count == mark ? e : AnnotatedExpression(metadata, nextInner, span);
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
				if (resolved == name)
					e;
				else {
					changes.count++;
					Variable(resolved, span, compiler.syntax.Ast.AstReference.renamed(reference, name));
				}
			case Member(object, name, s):
				var qualifiedName = expressionPath(e),
					imported = qualifiedName == null ? null : importedReference(qualifiedName, locals, aliases),
					// A module-level variable named by its full path (`pack.Mod.x`) is read where it is stored.
					storedPath = qualifiedName == null || imported != null ? null : stored(qualifiedName, aliases);
				var builtin = qualifiedName == null
					|| imported != null ? null : builtinStatic(compiler.runtime.BuiltinMethods
					.staticOfPath(qualifiedName), qualifiedName, locals, aliases);
				if (imported != null) {
					changes.count++;
					Variable(storedImport(qualifiedName, imported, aliases, s), s);
				} else if (builtin != null) {
					changes.count++;
					Variable(builtin, s);
				} else if (storedPath != null && storedPath != qualifiedName) {
					changes.count++;
					Variable(storedPath, s);
				} else {
					var mark = changes.count,
						nextObject = rewriteExpression(object, module, entry, locals, aliases, changes);
					changes.count == mark ? e : Member(nextObject, name, s);
				}
			case Add(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Add(na, nb, s);
			case Sub(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Sub(na, nb, s);
			case Mul(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Mul(na, nb, s);
			case Div(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Div(na, nb, s);
			case Mod(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Mod(na, nb, s);
			case BitAnd(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : BitAnd(na, nb, s);
			case BitXor(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : BitXor(na, nb, s);
			case BitOr(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : BitOr(na, nb, s);
			case ShiftLeft(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : ShiftLeft(na, nb, s);
			case ShiftRight(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : ShiftRight(na, nb, s);
			case UnsignedShiftRight(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : UnsignedShiftRight(na, nb, s);
			case Negate(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Negate(next, s);
			case Less(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Less(na, nb, s);
			case LessEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : LessEqual(na, nb, s);
			case Greater(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Greater(na, nb, s);
			case GreaterEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : GreaterEqual(na, nb, s);
			case Equal(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Equal(na, nb, s);
			case NotEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : NotEqual(na, nb, s);
			case Not(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Not(next, s);
			case Propagate(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Propagate(next, s);
			case And(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : And(na, nb, s);
			case Or(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, entry, locals, aliases, changes),
					nb = rewriteExpression(b, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Or(na, nb, s);
			case Conditional(predicate, whenTrue, whenFalse, s):
				var mark = changes.count,
					np = rewriteExpression(predicate, module, entry, locals, aliases, changes),
					nt = rewriteExpression(whenTrue, module, entry, locals, aliases, changes),
					nf = rewriteExpression(whenFalse, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Conditional(np, nt, nf, s);
			case BlockExpression(statements, value, s):
				rewriteBlockExpression(e, statements, value, s, module, entry, locals, aliases, changes);
			case AssignmentValue(store, s):
				var mark = changes.count,
					next = rewriteStatement(store, module, entry, locals, aliases, changes);
				changes.count == mark ? e : AssignmentValue(next, s);
			case ThrowExpression(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : ThrowExpression(next, s);
			case Capture(name, pattern, s):
				var mark = changes.count,
					next = rewriteExpression(pattern, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Capture(name, next, s);
			case Spread(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Spread(next, s);
			case NamedArgument(name, value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : NamedArgument(name, next, s);
			case Extractor(expression, pattern, s):
				var mark = changes.count,
					ne = rewriteExpression(expression, module, entry, locals, aliases, changes),
					np = rewriteExpression(pattern, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Extractor(ne, np, s);
			case Cast(value, target, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, entry, locals, aliases, changes),
					nt = rewriteOptionalType(target, aliases, changes);
				changes.count == mark ? e : Cast(nv, nt, s);
			case CheckType(value, type, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, entry, locals, aliases, changes),
					nt = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : CheckType(nv, nt, s);
			case TextOf(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, entry, locals, aliases, changes);
				changes.count == mark ? e : TextOf(next, s);
			case IsType(value, type, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, entry, locals, aliases, changes),
					nt = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : IsType(nv, nt, s);
			case GenericCall(written, typeArguments, s):
				var mark = changes.count,
					nw = rewriteExpression(written, module, entry, locals, aliases, changes),
					nt = rewriteTypes(typeArguments, aliases, null, changes);
				changes.count == mark ? e : GenericCall(nw, nt, s);
			case SwitchExpression(subject, cases, fallback, s):
				var mark = changes.count,
					nextSubject = rewriteExpression(subject, module, entry, locals, aliases, changes),
					nextCases:Null<Array<compiler.syntax.Ast.AstSwitchExpressionCase>> = null;
				for (i in 0...cases.length) {
					var switchCase = cases[i],
						caseMark = changes.count,
						nextPatterns = rewriteExpressions(switchCase.patterns, module, entry, locals, aliases, changes),
						inner = caseLocals(nextPatterns[0], locals, aliases),
						nextGuard = rewriteOptionalExpression(switchCase.guard, module, entry, inner, aliases, changes),
						nextResult = rewriteExpression(switchCase.result, module, entry, inner, aliases, changes);
					if (changes.count == caseMark) {
						if (nextCases != null)
							nextCases.push(switchCase);
						continue;
					}
					if (nextCases == null)
						nextCases = cases.slice(0, i);
					nextCases.push({
						patterns: nextPatterns,
						guard: nextGuard,
						result: nextResult,
						span: switchCase.span
					});
				}
				var nextFallback = rewriteOptionalExpression(fallback, module, entry, locals, aliases, changes);
				changes.count == mark ? e : SwitchExpression(nextSubject, nextCases == null ? cases : nextCases,
					nextFallback, s);
			case ObjectLiteral(fields, s):
				var nextFields:Null<Array<compiler.syntax.Ast.AstObjectField>> = null;
				for (i in 0...fields.length) {
					var field = fields[i],
						fieldMark = changes.count,
						nextValue = rewriteExpression(field.value, module, entry, locals, aliases, changes);
					if (changes.count == fieldMark) {
						if (nextFields != null)
							nextFields.push(field);
						continue;
					}
					if (nextFields == null)
						nextFields = fields.slice(0, i);
					nextFields.push({
						name: field.name,
						value: nextValue,
						span: field.span
					});
				}
				nextFields == null ? e : ObjectLiteral(nextFields, s);
			case ArrayLiteral(values, s):
				var mark = changes.count,
					nextValues = rewriteExpressions(values, module, entry, locals, aliases, changes);
				changes.count == mark ? e : ArrayLiteral(nextValues, s);
			case MapLiteral(entries, s):
				var nextEntries:Null<Array<compiler.syntax.Ast.AstMapEntry>> = null;
				for (i in 0...entries.length) {
					var mapEntry = entries[i],
						entryMark = changes.count,
						nextKey = rewriteExpression(mapEntry.key, module, entry, locals, aliases, changes),
						nextValue = rewriteExpression(mapEntry.value, module, entry, locals, aliases, changes);
					if (changes.count == entryMark) {
						if (nextEntries != null)
							nextEntries.push(mapEntry);
						continue;
					}
					if (nextEntries == null)
						nextEntries = entries.slice(0, i);
					nextEntries.push({
						key: nextKey,
						value: nextValue,
						span: mapEntry.span
					});
				}
				nextEntries == null ? e : MapLiteral(nextEntries, s);
			case ArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, s, keySpan, valueSpan):
				var mark = changes.count,
					inner = locals.bindTwo(keyName, valueName),
					ni = rewriteExpression(iterable, module, entry, locals, aliases, changes),
					np = rewriteOptionalExpression(predicate, module, entry, inner, aliases, changes),
					nv = rewriteExpression(value, module, entry, inner, aliases, changes);
				changes.count == mark ? e : ArrayComprehension(keyName, valueName, ni, np, nv, flattened, s, keySpan,
					valueSpan);
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, s, keySpan, valueSpan):
				var mark = changes.count,
					inner = locals.bindTwo(keyName, valueName),
					ni = rewriteExpression(iterable, module, entry, locals, aliases, changes),
					np = rewriteOptionalExpression(predicate, module, entry, inner, aliases, changes),
					nk = rewriteExpression(key, module, entry, inner, aliases, changes),
					nv = rewriteExpression(value, module, entry, inner, aliases, changes);
				changes.count == mark ? e : MapComprehension(keyName, valueName, ni, np, nk, nv, s, keySpan, valueSpan);
			case Range(start, rangeEnd, s):
				var mark = changes.count,
					ns = rewriteExpression(start, module, entry, locals, aliases, changes),
					ne = rewriteExpression(rangeEnd, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Range(ns, ne, s);
			case Call(name, args, s, reference):
				var mark = changes.count,
					arguments = rewriteExpressions(args, module, entry, locals, aliases, changes),
					// A method of a built-in type's static (`Int.MIN.abs()`) is called on the value.
					receiver = builtinStatic(compiler.runtime.BuiltinMethods.staticReceiverOf(name), name, locals,
						aliases);
				if (receiver != null) {
					changes.count++;
					return MethodCall(Variable(receiver, s), name.substr(name.lastIndexOf(".") + 1), arguments, s);
				}
				var local = locals.get(compiler.core.QualifiedName.first(name)) == false,
					imported = local ? null : resolveOptionalExpressionAlias(name, aliases),
					builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name), name,
						locals, aliases),
					resolved = imported != null ? storedImport(name, imported, aliases,
						s) : builtin != null ? builtin : stored(moduleMemberPath(name, module, entry, locals), aliases);
				if (resolved == name && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					Call(resolved, arguments, s,
						resolved == name ? reference : compiler.syntax.Ast.AstReference.renamed(reference, name));
				}
			case NativeLayoutQuery(kind, type, field, s):
				var mark = changes.count,
					nextType = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : NativeLayoutQuery(kind, nextType, field, s);
			case KeyPathLiteral(root, fields, s):
				var mark = changes.count, pathRoot = root, pathFields = fields;
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							if (aliases != null && aliases.exists(candidate)
								&& !aliases.exists(EXPRESSION_ONLY_PREFIX + candidate)) {
								var nextName = resolveTypeName(candidate, aliases),
									suffix = name.substr(candidate.length);
								if (nextName != name || suffix.length > 0) {
									changes.count++;
									pathRoot = NamedType(nextName);
									pathFields = (suffix.length == 0 ? [] : suffix.substr(1).split(".")).concat(fields);
								}
								break;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default: pathRoot = rewriteType(root, aliases, null, changes);
				}
				changes.count == mark ? e : KeyPathLiteral(pathRoot, pathFields, s);
			case ClosureCall(callee, args, s):
				var mark = changes.count,
					nc = rewriteExpression(callee, module, entry, locals, aliases, changes),
					na = rewriteExpressions(args, module, entry, locals, aliases, changes);
				changes.count == mark ? e : ClosureCall(nc, na, s);
			case MethodCall(object, name, args, s):
				var mark = changes.count,
					no = rewriteExpression(object, module, entry, locals, aliases, changes),
					na = rewriteExpressions(args, module, entry, locals, aliases, changes);
				changes.count == mark ? e : MethodCall(no, name, na, s);
			case New(typeName, args, s):
				var mark = changes.count,
					nt = resolveTypeName(typeName, aliases),
					na = rewriteExpressions(args, module, entry, locals, aliases, changes);
				if (nt == typeName && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					New(nt, na, s);
				}
			case NewGeneric(typeName, typeArguments, args, s):
				var mark = changes.count,
					nt = resolveTypeName(typeName, aliases),
					nta = rewriteTypes(typeArguments, aliases, null, changes),
					na = rewriteExpressions(args, module, entry, locals, aliases, changes);
				if (nt == typeName && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					NewGeneric(nt, nta, na, s);
				}
			case NewArray(element, length, s):
				var mark = changes.count,
					ne = rewriteType(element, aliases, null, changes),
					nl = rewriteExpression(length, module, entry, locals, aliases, changes);
				changes.count == mark ? e : NewArray(ne, nl, s);
			case NewMap(key, value, s):
				var mark = changes.count,
					nk = rewriteType(key, aliases, null, changes),
					nv = rewriteType(value, aliases, null, changes);
				changes.count == mark ? e : NewMap(nk, nv, s);
			case Index(array, offset, s):
				var mark = changes.count,
					na = rewriteExpression(array, module, entry, locals, aliases, changes),
					no = rewriteExpression(offset, module, entry, locals, aliases, changes);
				changes.count == mark ? e : Index(na, no, s);
			case PostfixIncrement(target, delta, s):
				var mark = changes.count,
					next = rewriteExpression(target, module, entry, locals, aliases, changes);
				changes.count == mark ? e : PostfixIncrement(next, delta, s);
			case Lambda(arguments, body, identity, s, isInline, isNamed, generic):
				var mark = changes.count;
				if (generic != null && aliases != null) {
					aliases = copyAliases(aliases);
					for (parameter in generic.parameters)
						aliases.set(parameter, parameter);
				}
				var nextArgs = rewriteArguments(arguments, module, entry, locals, aliases, null, changes),
					bodyScope = bindArguments(locals, arguments),
					nextBody = rewriteBlockWithScope(body, module, entry, bodyScope, bodyScope != locals, aliases,
						changes),
					nextGeneric:Null<compiler.syntax.Ast.AstLocalGenerics> = generic;
				if (generic != null) {
					var genMark = changes.count,
						nextConstraints = rewriteConstraints(generic.constraints, aliases, generic.parameters, changes);
					if (changes.count != genMark)
						nextGeneric = {
							parameters: generic.parameters,
							constraints: nextConstraints
						};
				}
				changes.count == mark ? e : Lambda(nextArgs, nextBody, identity, s, isInline, isNamed, nextGeneric);
		}

	public static function canonicalOptionalExpression(e:Null<AstExpression>, module:String, entry:String,
			locals:LocalScope,
			aliases:Null<AliasTable>):Null<AstExpression> {
		if (e == null)
			return null;
		return rewriteExpression(e, module, entry, locals, aliases, new CanonicalChanges());
	}

	static function rewriteOptionalExpression(e:Null<AstExpression>, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Null<AstExpression> {
		if (e == null)
			return null;
		return rewriteExpression(e, module, entry, locals, aliases, changes);
	}

	public static function canonicalOptionalType(type:Null<compiler.syntax.Ast.AstType>,
			aliases:Null<AliasTable>):Null<compiler.syntax.Ast.AstType> {
		if (type == null)
			return null;
		return rewriteType(type, aliases, null, new CanonicalChanges());
	}

	static function rewriteOptionalType(type:Null<compiler.syntax.Ast.AstType>, aliases:Null<AliasTable>,
			changes:CanonicalChanges):Null<compiler.syntax.Ast.AstType> {
		if (type == null)
			return null;
		return rewriteType(type, aliases, null, changes);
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
		return rewriteType(type, aliases, typeParameters, new CanonicalChanges());

	static function rewriteType(type:compiler.syntax.Ast.AstType, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, changes:CanonicalChanges):compiler.syntax.Ast.AstType
		return switch type {
			case NativeAbstractType(declaration, tag):
				var next = resolveTypeName(declaration, aliases);
				if (next == declaration)
					type;
				else {
					changes.count++;
					NativeAbstractType(next, tag);
				}
			case NamedType(name):
				var next = typeParameters != null && typeParameters.indexOf(name) >= 0 ? name : resolveTypeName(name,
					aliases);
				if (next == name)
					type;
				else {
					changes.count++;
					NamedType(next);
				}
			case AppliedType(name, arguments):
				var mark = changes.count,
					nextName = resolveTypeName(name, aliases),
					nextArgs = rewriteTypes(arguments, aliases, typeParameters, changes);
				if (nextName == name && changes.count == mark)
					type;
				else {
					if (changes.count == mark)
						changes.count++;
					AppliedType(nextName, nextArgs);
				}
			case ArrayType(element):
				var mark = changes.count,
					next = rewriteType(element, aliases, typeParameters, changes);
				changes.count == mark ? type : ArrayType(next);
			case MapType(key, value):
				var mark = changes.count,
					nextKey = rewriteType(key, aliases, typeParameters, changes),
					nextValue = rewriteType(value, aliases, typeParameters, changes);
				changes.count == mark ? type : MapType(nextKey, nextValue);
			case NullableType(element):
				var mark = changes.count,
					next = rewriteType(element, aliases, typeParameters, changes);
				changes.count == mark ? type : NullableType(next);
			case FunctionType(arguments, result, flags):
				var mark = changes.count,
					nextArgs = rewriteTypes(arguments, aliases, typeParameters, changes),
					nextResult = rewriteType(result, aliases, typeParameters, changes);
				changes.count == mark ? type : FunctionType(nextArgs, nextResult, flags);
			case AnonymousType(fields):
				var nextFields:Null<Array<compiler.syntax.Ast.AstAnonymousField>> = null;
				for (i in 0...fields.length) {
					var field = fields[i],
						fieldMark = changes.count,
						nextType = rewriteType(field.type, aliases, typeParameters, changes);
					if (changes.count == fieldMark) {
						if (nextFields != null)
							nextFields.push(field);
						continue;
					}
					if (nextFields == null)
						nextFields = fields.slice(0, i);
					nextFields.push({
						name: field.name,
						type: nextType,
						optional: field.optional,
						isFinal: field.isFinal,
						metadata: field.metadata,
						span: field.span
					});
				}
				nextFields == null ? type : AnonymousType(nextFields);
			default: type;
		};

	// --- Native columnar AstBody COW canonicalizer ---

	/**
	 * Canonicalizes `body` in place when columnar: performs a zero-allocation read pass first and returns `body`
	 * unchanged when nothing needs rewriting; only rebuilds a fresh columnar `AstBody` when at least one reference or
	 * type changes.
	 */
	public static function canonicalizeBody(body:AstBody, module:String, entry:String, scope:LocalScope, owned:Bool,
			aliases:Null<AliasTable>, ?builder:AstBodyBuilder):AstBody {
		if (body.isEmpty())
			return body;
		if (!body.isColumnar) {
			var statements = body.statements;
			var next = rewriteBlockWithScope(statements, module, entry, scope, owned, aliases, new CanonicalChanges());
			return next == statements ? body : AstBody.of(next);
		}
		var active = builder != null ? builder : new AstBodyBuilder();
		active.reset();
		var changes = new CanonicalChanges();
		var rootStart = rebuildColumnarBlockWithScope(body, body.rootStart, body.rootCount, module, entry, scope,
			owned, aliases, active, changes);
		return changes.count == 0 ? body : active.finish(rootStart, body.rootCount);
	}

	static function storedImportPure(written:String, imported:String, aliases:Null<AliasTable>):String {
		var member = importedMember(written, imported);
		if (aliases != null && member != null && aliases.isTypeStatic(member.qualified))
			return imported;
		return stored(imported, aliases);
	}

	static function canonicalAssignmentTargetPure(name:String, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>):String {
		if (name.indexOf(".") < 0)
			return locals.get(name) == true ? stored(module + "." + name, aliases) : name;
		var imported = importedReference(name, locals, aliases);
		return imported == null ? stored(moduleMemberPath(name, module, entry, locals),
			aliases) : storedImportPure(name, imported, aliases);
	}

	static function hasTypeChanges(type:compiler.syntax.Ast.AstType, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>):Bool {
		if (aliases == null)
			return false;
		return switch type {
			case NativeAbstractType(declaration, _):
				resolveTypeName(declaration, aliases) != declaration;
			case NamedType(name):
				!(typeParameters != null && typeParameters.indexOf(name) >= 0) && resolveTypeName(name, aliases) != name;
			case AppliedType(name, arguments):
				if (resolveTypeName(name, aliases) != name)
					return true;
				for (arg in arguments)
					if (hasTypeChanges(arg, aliases, typeParameters))
						return true;
				false;
			case ArrayType(element) | NullableType(element):
				hasTypeChanges(element, aliases, typeParameters);
			case MapType(key, value):
				hasTypeChanges(key, aliases, typeParameters) || hasTypeChanges(value, aliases, typeParameters);
			case FunctionType(arguments, result, _):
				for (arg in arguments)
					if (hasTypeChanges(arg, aliases, typeParameters))
						return true;
				hasTypeChanges(result, aliases, typeParameters);
			case AnonymousType(fields):
				for (field in fields)
					if (hasTypeChanges(field.type, aliases, typeParameters))
						return true;
				false;
			default: false;
		};
	}

	static function hasConstraintsChanges(constraints:Null<Array<AstTypeConstraint>>, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>):Bool {
		if (constraints == null || aliases == null)
			return false;
		for (c in constraints)
			if (hasTypeChanges(c.type, aliases, typeParameters))
				return true;
		return false;
	}

	static function bindColumnarArguments(locals:LocalScope, body:AstBody,
			arguments:Array<AstBodyArgument>):LocalScope {
		if (arguments.length == 0)
			return locals;
		var scope = locals, owned = false;
		for (argument in arguments) {
			var name = body.strings[argument.name];
			if (scope.get(name) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(name, false);
			}
		}
		return scope;
	}

	static function columnarExpressionPath(body:AstBody, id:AstExprId):Null<String> {
		return switch body.exprKindAt(id) {
			case KVariable: body.strings[body.exprArg0At(id)];
			case KMember:
				var prefix = columnarExpressionPath(body, body.exprArg0At(id));
				prefix == null ? null : prefix + "." + body.strings[body.exprArg1At(id)];
			default: null;
		};
	}

	static function columnarCaseLocals(body:AstBody, patternId:AstExprId, locals:LocalScope,
			aliases:Null<AliasTable>):LocalScope {
		var names:Null<Array<Null<String>>> = null;
		function collect(id:AstExprId):Void {
			switch body.exprKindAt(id) {
				case KVariable:
					var name = body.strings[body.exprArg0At(id)];
					var capture = AstPredicates.patternCaptureName(name, body.decodeReference(body.exprArg1At(id)));
					if (capture != null && (aliases == null || !aliases.isPatternConstant(name))) {
						if (names == null)
							names = [];
						names.push(capture);
					}
				case KCapture:
					if (names == null)
						names = [];
					names.push(body.strings[body.exprArg0At(id)]);
					collect(body.exprArg1At(id));
				case KExtractor:
					collect(body.exprArg1At(id));
				case KCall:
					var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
					var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
					for (i in 0...count)
						collect(body.poolAt(start + i));
				case KArrayLiteral:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count)
						collect(body.poolAt(start + i));
				case KObjectLiteral:
					var start = body.exprArg0At(id), count = body.exprArg1At(id);
					for (i in 0...count)
						collect(body.poolAt(start + i * 3 + 1));
				default:
			}
		}
		collect(patternId);
		return names == null ? locals : bindNames(locals, names);
	}

	static function builderCaseLocals(builder:AstBodyBuilder, patternId:AstExprId, locals:LocalScope,
			aliases:Null<AliasTable>):LocalScope {
		var names:Null<Array<Null<String>>> = null;
		function collect(id:AstExprId):Void {
			switch builder.exprKindAt(id) {
				case KVariable:
					var name = builder.stringAt(builder.exprArg0At(id));
					var capture = AstPredicates.patternCaptureName(name,
						builder.decodeReference(builder.exprArg1At(id)));
					if (capture != null && (aliases == null || !aliases.isPatternConstant(name))) {
						if (names == null)
							names = [];
						names.push(capture);
					}
				case KCapture:
					if (names == null)
						names = [];
					names.push(builder.stringAt(builder.exprArg0At(id)));
					collect(builder.exprArg1At(id));
				case KExtractor:
					collect(builder.exprArg1At(id));
				case KCall:
					var start = builder.exprArg1At(id), aux = builder.exprAuxAt(id);
					var count = aux >= 0 ? (aux >>> 1) : builder.poolAt(~aux);
					for (i in 0...count)
						collect(builder.poolAt(start + i));
				case KArrayLiteral:
					var start = builder.exprArg0At(id), count = builder.exprArg1At(id);
					for (i in 0...count)
						collect(builder.poolAt(start + i));
				case KObjectLiteral:
					var start = builder.exprArg0At(id), count = builder.exprArg1At(id);
					for (i in 0...count)
						collect(builder.poolAt(start + i * 3 + 1));
				default:
			}
		}
		collect(patternId);
		return names == null ? locals : bindNames(locals, names);
	}

	static function hasColumnarBlockChanges(body:AstBody, start:Int, count:Int, module:String, entry:String,
			scope:LocalScope, owned:Bool, aliases:Null<AliasTable>):Bool {
		for (i in 0...count) {
			var id:AstStmtId = body.poolAt(start + i);
			var kind = body.stmtKindAt(id);
			var declared:Null<String> = switch kind {
				case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
					body.strings[body.stmtArg0At(id)];
				default: null;
			};
			var recursive = kind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(id)) == KLambda;
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			if (hasColumnarStmtChanges(body, id, module, entry, scope, aliases))
				return true;
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		return false;
	}

	static function hasColumnarStmtChanges(body:AstBody, id:AstStmtId, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>):Bool {
		return switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				hasColumnarStmtChanges(body, body.stmtArg1At(id), module, entry, locals, aliases);
			case SErrorStatement | SReturnVoid | SBreak | SContinue:
				false;
			case SUninitializedDeclaration:
				hasTypeChanges(body.typeAt(body.stmtArg1At(id)), aliases, null);
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0) {
					var parameters:Null<Array<String>> = null;
					if (body.exprKindAt(initId) == KLambda) {
						var coldData = body.cold;
						var lamTable = coldData == null ? null : coldData.lambdas;
						if (lamTable != null) {
							var g = lamTable[body.exprArg0At(initId)].generic;
							if (g != null)
								parameters = g.parameters;
						}
					}
					if (hasTypeChanges(body.typeAt(body.poolAt(~arg2)), aliases, parameters))
						return true;
				}
				hasColumnarExprChanges(body, initId, module, entry, locals, aliases);
			case SScopedDeclaration:
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0 && hasTypeChanges(body.typeAt(body.poolAt(~arg2)), aliases, null))
					return true;
				hasColumnarExprChanges(body, body.stmtArg1At(id), module, entry, locals, aliases);
			case STemporaryDeclaration:
				var typeId = body.stmtArg2At(id);
				if (typeId >= 0 && hasTypeChanges(body.typeAt(typeId), aliases, null))
					return true;
				hasColumnarExprChanges(body, body.stmtArg1At(id), module, entry, locals, aliases);
			case STemporaryAssignment:
				hasColumnarExprChanges(body, body.stmtArg1At(id), module, entry, locals, aliases);
			case SDeclaredAssignment:
				hasColumnarExprChanges(body, body.stmtArg2At(id), module, entry, locals, aliases);
			case SAssignment:
				var arg2 = body.stmtArg2At(id);
				if ((arg2 & 3) != 0)
					return true;
				var n = body.strings[body.stmtArg0At(id)];
				if (n.indexOf(".") < 0 && locals.get(n) == true)
					return true;
				if (canonicalAssignmentTargetPure(n, module, entry, locals, aliases) != n)
					return true;
				hasColumnarExprChanges(body, body.stmtArg1At(id), module, entry, locals, aliases);
			case SIncrement:
				var n = body.strings[body.stmtArg0At(id)];
				if (n.indexOf(".") < 0 && locals.get(n) == true)
					return true;
				canonicalAssignmentTargetPure(n, module, entry, locals, aliases) != n;
			case SIndexAssignment:
				hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.stmtArg1At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.stmtArg2At(id), module, entry, locals, aliases);
			case SFieldAssignment:
				hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.stmtArg2At(id), module, entry, locals, aliases);
			case SReturn | SThrow | SExpression:
				hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases);
			case SDefer:
				hasColumnarBlockChanges(body, body.stmtArg0At(id), body.stmtArg1At(id), module, entry, locals, false,
					aliases);
			case STry:
				if (hasColumnarBlockChanges(body, body.stmtArg0At(id), body.stmtArg1At(id), module, entry, locals,
					false, aliases))
					return true;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							if (hasTypeChanges(body.typeAt(c.type), aliases, null))
								return true;
							var catchScope = locals.bindOne(body.strings[c.name]);
							if (hasColumnarBlockChanges(body, c.stmtsStart, c.stmtsCount, module, entry, catchScope,
								catchScope != locals, aliases))
								return true;
						}
				}
				false;
			case SIf:
				if (hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases))
					return true;
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					hasColumnarBlockChanges(body, body.stmtArg1At(id), arg2, module, entry, locals, false, aliases);
				} else {
					var meta = body.stmtArg1At(id);
					hasColumnarBlockChanges(body, body.poolAt(meta), body.poolAt(meta + 1), module, entry, locals,
						false, aliases)
						|| hasColumnarBlockChanges(body, body.poolAt(meta + 2), body.poolAt(meta + 3), module, entry,
							locals, false, aliases);
				}
			case SWhile:
				hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases)
					|| hasColumnarBlockChanges(body, body.stmtArg1At(id), body.stmtArg2At(id), module, entry, locals,
						false, aliases);
			case SDoWhile:
				hasColumnarBlockChanges(body, body.stmtArg1At(id), body.stmtArg2At(id), module, entry, locals, false,
					aliases)
					|| hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases);
			case SForIn:
				if (hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.stmtArg1At(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var valName = valId < 0 ? null : body.strings[valId];
				var loopScope = locals.bindTwo(keyName, valName);
				hasColumnarBlockChanges(body, body.poolAt(meta + 4), body.poolAt(meta + 5), module, entry, loopScope,
					loopScope != locals, aliases);
			case SSwitch:
				if (hasColumnarExprChanges(body, body.stmtArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							if (hasColumnarExprChanges(body, body.poolAt(sc.patternsStart + j), module, entry, locals,
								aliases))
								return true;
						var inner = columnarCaseLocals(body, body.poolAt(sc.patternsStart), locals, aliases);
						if (sc.guardExpr != AstExprId.NONE
							&& hasColumnarExprChanges(body, sc.guardExpr, module, entry, inner, aliases))
							return true;
						if (hasColumnarBlockChanges(body, sc.stmtsStart, sc.stmtsCount, module, entry, inner,
							inner != locals, aliases))
							return true;
					}
				hasColumnarBlockChanges(body, body.poolAt(meta + 2), body.poolAt(meta + 3), module, entry, locals,
					false, aliases);
			default: false;
		};
	}

	static function hasColumnarExprChanges(body:AstBody, id:AstExprId, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>):Bool {
		return switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, locals, aliases);
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KBoolLiteral
				| KNullLiteral | KUnreachable | KEmptyExpression | KErrorExpression | KTemporaryVariable
				| KDeclaredVariable | KDefaultArgument | KBreakExpression | KContinueExpression:
				false;
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				var imported = importedReference(name, locals, aliases);
				var builtin = imported != null ? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name),
					name, locals, aliases);
				var resolved = imported != null ? storedImportPure(name, imported, aliases) : builtin != null ? builtin
					: stored(moduleMemberPath(name, module, entry, locals), aliases);
				resolved != name;
			case KMember:
				var qualifiedName = columnarExpressionPath(body, id);
				if (qualifiedName != null) {
					var imported = importedReference(qualifiedName, locals, aliases);
					if (imported != null)
						return true;
					var builtin = builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(qualifiedName),
						qualifiedName, locals, aliases);
					if (builtin != null)
						return true;
					var storedPath = stored(qualifiedName, aliases);
					if (storedPath != qualifiedName)
						return true;
				}
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KNegate | KNot | KPropagate | KThrowExpression | KSpread | KTextOf | KPostfixIncrement:
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KCapture | KNamedArgument:
				hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, locals, aliases);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KExtractor | KRange | KIndex:
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, locals, aliases);
			case KConditional:
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, locals, aliases)
					|| hasColumnarExprChanges(body, body.exprAuxAt(id), module, entry, locals, aliases);
			case KBlockExpression:
				var scope = locals, owned = false;
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					var stmtId:AstStmtId = body.poolAt(start + i);
					var kind = body.stmtKindAt(stmtId);
					var declared:Null<String> = switch kind {
						case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
							body.strings[body.stmtArg0At(stmtId)];
						default: null;
					};
					var recursive = kind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(stmtId)) == KLambda;
					if (declared != null && recursive && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
					if (hasColumnarStmtChanges(body, stmtId, module, entry, scope, aliases))
						return true;
					if (declared != null && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
				}
				hasColumnarExprChanges(body, body.exprAuxAt(id), module, entry, scope, aliases);
			case KAssignmentValue:
				hasColumnarStmtChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KCast:
				var targetId = body.exprArg1At(id);
				if (targetId >= 0 && hasTypeChanges(body.typeAt(targetId), aliases, null))
					return true;
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KCheckType | KIsType:
				hasTypeChanges(body.typeAt(body.exprArg1At(id)), aliases, null)
					|| hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KGenericCall:
				var tStart = body.exprArg1At(id), tCount = body.exprAuxAt(id);
				for (i in 0...tCount)
					if (hasTypeChanges(body.typeAt(body.poolAt(tStart + i)), aliases, null))
						return true;
				hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases);
			case KSwitchExpression:
				if (hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								if (hasColumnarExprChanges(body, body.poolAt(sc.patternsStart + j), module, entry,
									locals, aliases))
									return true;
							var inner = columnarCaseLocals(body, body.poolAt(sc.patternsStart), locals, aliases);
							if (sc.guardExpr != AstExprId.NONE
								&& hasColumnarExprChanges(body, sc.guardExpr, module, entry, inner, aliases))
								return true;
							if (hasColumnarExprChanges(body, sc.resultExpr, module, entry, inner, aliases))
								return true;
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				def != AstExprId.NONE && hasColumnarExprChanges(body, def, module, entry, locals, aliases);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i * 3 + 1), module, entry, locals, aliases))
						return true;
				false;
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i), module, entry, locals, aliases))
						return true;
				false;
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i * 3), module, entry, locals, aliases)
						|| hasColumnarExprChanges(body, body.poolAt(start + i * 3 + 1), module, entry, locals, aliases))
						return true;
				false;
			case KArrayComprehension:
				if (hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var inner = locals.bindTwo(keyName, valId < 0 ? null : body.strings[valId]);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE && hasColumnarExprChanges(body, cond, module, entry, inner, aliases))
					return true;
				hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, inner, aliases);
			case KMapComprehension:
				if (hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var inner = locals.bindTwo(keyName, valId < 0 ? null : body.strings[valId]);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE && hasColumnarExprChanges(body, cond, module, entry, inner, aliases))
					return true;
				hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, inner, aliases)
					|| hasColumnarExprChanges(body, body.poolAt(meta + 3), module, entry, inner, aliases);
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				if (builtinStatic(compiler.runtime.BuiltinMethods.staticReceiverOf(name), name, locals, aliases) != null)
					return true;
				var local = locals.get(compiler.core.QualifiedName.first(name)) == false;
				var imported = local ? null : resolveOptionalExpressionAlias(name, aliases);
				var builtin = imported != null ? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name),
					name, locals, aliases);
				var resolved = imported != null ? storedImportPure(name, imported, aliases) : builtin != null ? builtin
					: stored(moduleMemberPath(name, module, entry, locals), aliases);
				if (resolved != name)
					return true;
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i), module, entry, locals, aliases))
						return true;
				false;
			case KNativeLayoutQuery:
				hasTypeChanges(body.typeAt(body.exprArg1At(id)), aliases, null);
			case KKeyPathLiteral:
				var root = body.typeAt(body.exprArg0At(id));
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							if (aliases != null && aliases.exists(candidate)
								&& !aliases.exists(EXPRESSION_ONLY_PREFIX + candidate)) {
								var nextName = resolveTypeName(candidate, aliases),
									suffix = name.substr(candidate.length);
								return nextName != name || suffix.length > 0;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
						false;
					default:
						hasTypeChanges(root, aliases, null);
				}
			case KClosureCall:
				if (hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases))
					return true;
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i), module, entry, locals, aliases))
						return true;
				false;
			case KMethodCall:
				if (hasColumnarExprChanges(body, body.exprArg0At(id), module, entry, locals, aliases))
					return true;
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						if (hasColumnarExprChanges(body, body.poolAt(start + i), module, entry, locals, aliases))
							return true;
				}
				false;
			case KNew:
				var typeName = body.strings[body.exprArg0At(id)];
				if (resolveTypeName(typeName, aliases) != typeName)
					return true;
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					if (hasColumnarExprChanges(body, body.poolAt(start + i), module, entry, locals, aliases))
						return true;
				false;
			case KNewGeneric:
				var typeName = body.strings[body.exprArg0At(id)];
				if (resolveTypeName(typeName, aliases) != typeName)
					return true;
				var meta = body.exprArg1At(id);
				var tStart = body.poolAt(meta), tCount = body.poolAt(meta + 1);
				for (i in 0...tCount)
					if (hasTypeChanges(body.typeAt(body.poolAt(tStart + i)), aliases, null))
						return true;
				var aStart = body.poolAt(meta + 2), aCount = body.poolAt(meta + 3);
				for (i in 0...aCount)
					if (hasColumnarExprChanges(body, body.poolAt(aStart + i), module, entry, locals, aliases))
						return true;
				false;
			case KNewArray:
				hasTypeChanges(body.typeAt(body.exprArg0At(id)), aliases, null)
					|| hasColumnarExprChanges(body, body.exprArg1At(id), module, entry, locals, aliases);
			case KNewMap:
				hasTypeChanges(body.typeAt(body.exprArg0At(id)), aliases, null)
					|| hasTypeChanges(body.typeAt(body.exprArg1At(id)), aliases, null);
			case KLambda:
				var coldData = body.cold;
				var lamTable = coldData == null ? null : coldData.lambdas;
				if (lamTable == null)
					return false;
				var lam = lamTable[body.exprArg0At(id)];
				var lamAliases = aliases;
				if (lam.generic != null && lamAliases != null) {
					lamAliases = copyAliases(lamAliases);
					for (parameter in lam.generic.parameters)
						lamAliases.set(parameter, parameter);
				}
				for (arg in lam.arguments) {
					if (hasTypeChanges(body.typeAt(arg.type), lamAliases, null))
						return true;
					if (arg.defaultValue != AstExprId.NONE
						&& hasColumnarExprChanges(body, arg.defaultValue, module, entry, locals, lamAliases))
						return true;
				}
				var bodyScope = bindColumnarArguments(locals, body, lam.arguments);
				if (hasColumnarBlockChanges(body, body.exprArg1At(id), body.exprAuxAt(id), module, entry, bodyScope,
					bodyScope != locals, lamAliases))
					return true;
				lam.generic != null && hasConstraintsChanges(lam.generic.constraints, lamAliases,
					lam.generic.parameters);
			default: false;
		};
	}

	static function rebuildColumnarBlockWithScope(body:AstBody, start:Int, count:Int, module:String, entry:String,
			scope:LocalScope, owned:Bool, aliases:Null<AliasTable>, out:AstBodyBuilder,
			changes:CanonicalChanges):Int {
		if (count == 0)
			return 0;
		var mark = out.stmtStack.length;
		for (i in 0...count) {
			var id:AstStmtId = body.poolAt(start + i);
			var kind = body.stmtKindAt(id);
			var declared:Null<String> = switch kind {
				case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
					body.strings[body.stmtArg0At(id)];
				default: null;
			};
			var recursive = kind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(id)) == KLambda;
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			out.stmtStack.push(rebuildColumnarStmt(body, id, module, entry, scope, aliases, out, changes));
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		return out.pushPoolStmts(out.stmtStack, mark);
	}

	static function rebuildColumnarExprList(body:AstBody, start:Int, count:Int, module:String, entry:String,
			locals:LocalScope, aliases:Null<AliasTable>, out:AstBodyBuilder, changes:CanonicalChanges):Int {
		if (count == 0)
			return 0;
		var mark = out.exprStack.length;
		for (i in 0...count)
			out.exprStack.push(rebuildColumnarExpr(body, body.poolAt(start + i), module, entry, locals, aliases, out,
				changes));
		return out.pushPoolExprs(out.exprStack, mark);
	}

	static function rebuildColumnarTypeList(body:AstBody, start:Int, count:Int, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, out:AstBodyBuilder, changes:CanonicalChanges):Int {
		if (count == 0)
			return 0;
		var outStart = out.reservePool(count);
		for (i in 0...count)
			out.setPool(outStart + i,
				out.internType(rewriteType(body.typeAt(body.poolAt(start + i)), aliases, typeParameters, changes)));
		return outStart;
	}

	static function rebuildColumnarStmt(body:AstBody, id:AstStmtId, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, out:AstBodyBuilder, changes:CanonicalChanges):AstStmtId {
		var span = body.stmtSpanAt(id);
		return switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				out.emitStmtRow(SAnnotatedStatement, span, body.stmtArg0At(id),
					rebuildColumnarStmt(body, body.stmtArg1At(id), module, entry, locals, aliases, out, changes), 0);
			case SErrorStatement:
				out.emitStmtRow(SErrorStatement, span, 0, 0, 0);
			case SUninitializedDeclaration:
				var nextType = rewriteType(body.typeAt(body.stmtArg1At(id)), aliases, null, changes);
				out.emitStmtRow(SUninitializedDeclaration, span, out.internString(body.strings[body.stmtArg0At(id)]),
					out.internType(nextType), out.pushExtraSpan(body.extraSpanAt(body.stmtArg2At(id))));
			case SVarDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				var nextType:Null<compiler.syntax.Ast.AstType> = null;
				var nameSpan:SourceSpan;
				if (arg2 >= 0) {
					nameSpan = body.extraSpanAt(arg2);
				} else {
					var meta = ~arg2;
					var parameters:Null<Array<String>> = null;
					if (body.exprKindAt(initId) == KLambda) {
						var coldData = body.cold;
						var lamTable = coldData == null ? null : coldData.lambdas;
						if (lamTable != null) {
							var g = lamTable[body.exprArg0At(initId)].generic;
							if (g != null)
								parameters = g.parameters;
						}
					}
					nextType = rewriteType(body.typeAt(body.poolAt(meta)), aliases, parameters, changes);
					nameSpan = body.extraSpanAt(body.poolAt(meta + 1));
				}
				out.emitVarDeclaration(name, nextType,
					rebuildColumnarExpr(body, initId, module, entry, locals, aliases, out, changes), span, nameSpan);
			case SScopedDeclaration:
				var name = body.strings[body.stmtArg0At(id)];
				var arg2 = body.stmtArg2At(id);
				var nextType:Null<compiler.syntax.Ast.AstType> = null;
				var nameSpan:SourceSpan;
				if (arg2 >= 0) {
					nameSpan = body.extraSpanAt(arg2);
				} else {
					var meta = ~arg2;
					nextType = rewriteType(body.typeAt(body.poolAt(meta)), aliases, null, changes);
					nameSpan = body.extraSpanAt(body.poolAt(meta + 1));
				}
				out.emitScopedDeclaration(name, nextType,
					rebuildColumnarExpr(body, body.stmtArg1At(id), module, entry, locals, aliases, out, changes), span,
					nameSpan);
			case STemporaryDeclaration:
				var typeId = body.stmtArg2At(id);
				var nextTypeId = typeId < 0 ? -1 : out.internType(rewriteType(body.typeAt(typeId), aliases, null,
					changes));
				out.emitStmtRow(STemporaryDeclaration, span, out.internTemporary(body.decodeTemporaryAt(body.stmtArg0At(id))),
					rebuildColumnarExpr(body, body.stmtArg1At(id), module, entry, locals, aliases, out, changes),
					nextTypeId);
			case STemporaryAssignment:
				out.emitStmtRow(STemporaryAssignment, span, out.internTemporary(body.decodeTemporaryAt(body.stmtArg0At(id))),
					rebuildColumnarExpr(body, body.stmtArg1At(id), module, entry, locals, aliases, out, changes), 0);
			case SDeclaredAssignment:
				out.emitStmtRow(SDeclaredAssignment, span, out.internString(body.strings[body.stmtArg0At(id)]),
					body.stmtArg1At(id),
					rebuildColumnarExpr(body, body.stmtArg2At(id), module, entry, locals, aliases, out, changes));
			case SAssignment:
				var n = body.strings[body.stmtArg0At(id)];
				var arg2 = body.stmtArg2At(id);
				var nextTarget = canonicalAssignmentTarget(n, module, entry, locals, aliases, span);
				var nextExpr = rebuildColumnarExpr(body, body.stmtArg1At(id), module, entry, locals, aliases, out,
					changes);
				var origRef = body.decodeReference(arg2 >>> 2);
				var nextRef = targetReference(n, locals, origRef);
				if (nextTarget != n || nextRef != origRef || (arg2 & 3) != 0)
					changes.count++;
				out.emitAssignment(nextTarget, nextExpr, span, null, nextRef);
			case SIndexAssignment:
				out.emitIndexAssignment(
					rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out, changes),
					rebuildColumnarExpr(body, body.stmtArg1At(id), module, entry, locals, aliases, out, changes),
					rebuildColumnarExpr(body, body.stmtArg2At(id), module, entry, locals, aliases, out, changes), span);
			case SFieldAssignment:
				out.emitFieldAssignment(
					rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out, changes),
					body.strings[body.stmtArg1At(id)],
					rebuildColumnarExpr(body, body.stmtArg2At(id), module, entry, locals, aliases, out, changes), span);
			case SReturn:
				out.emitReturn(
					rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out, changes), span);
			case SReturnVoid:
				out.emitReturnVoid(span);
			case SThrow:
				out.emitStmtRow(SThrow, span,
					rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out, changes), 0, 0);
			case SDefer:
				var count = body.stmtArg1At(id);
				out.emitStmtRow(SDefer, span,
					rebuildColumnarBlockWithScope(body, body.stmtArg0At(id), count, module, entry, locals, false,
						aliases, out, changes),
					count, 0);
			case STry:
				var tryCount = body.stmtArg1At(id);
				var tryStart = rebuildColumnarBlockWithScope(body, body.stmtArg0At(id), tryCount, module, entry, locals,
					false, aliases, out, changes);
				var meta = body.stmtArg2At(id);
				var outMeta = -1;
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null && cCount > 0) {
						var built:Array<AstBodyCatch> = [];
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							var cName = body.strings[c.name];
							var nextType = rewriteType(body.typeAt(c.type), aliases, null, changes);
							var catchScope = locals.bindOne(cName);
							var stmtsStart = rebuildColumnarBlockWithScope(body, c.stmtsStart, c.stmtsCount, module,
								entry, catchScope, catchScope != locals, aliases, out, changes);
							built.push(new AstBodyCatch(out.internString(cName),
								out.pushExtraSpan(body.extraSpanAt(c.nameSpan)), out.internType(nextType), stmtsStart,
								c.stmtsCount, out.pushExtraSpan(body.extraSpanAt(c.span))));
						}
						outMeta = out.pushPool2(out.addCatches(built), built.length);
					}
				}
				out.emitStmtRow(STry, span, tryStart, tryCount, outMeta);
			case SIncrement:
				var n = body.strings[body.stmtArg0At(id)];
				var nextTarget = canonicalAssignmentTarget(n, module, entry, locals, aliases, span);
				var origRef = body.decodeReference(body.stmtArg2At(id));
				var nextRef = targetReference(n, locals, origRef);
				if (nextTarget != n || nextRef != origRef)
					changes.count++;
				out.emitIncrement(nextTarget, body.stmtArg1At(id), span, nextRef);
			case SIf:
				var condId = rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out,
					changes);
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					var thenStart = rebuildColumnarBlockWithScope(body, body.stmtArg1At(id), arg2, module, entry,
						locals, false, aliases, out, changes);
					out.emitIf(condId, thenStart, arg2, 0, 0, span);
				} else {
					var meta = body.stmtArg1At(id);
					var thenCount = body.poolAt(meta + 1);
					var elseCount = body.poolAt(meta + 3);
					var thenStart = rebuildColumnarBlockWithScope(body, body.poolAt(meta), thenCount, module, entry,
						locals, false, aliases, out, changes);
					var elseStart = rebuildColumnarBlockWithScope(body, body.poolAt(meta + 2), elseCount, module, entry,
						locals, false, aliases, out, changes);
					out.emitIf(condId, thenStart, thenCount, elseStart, elseCount, span);
				}
			case SWhile:
				var condId = rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out,
					changes);
				var bCount = body.stmtArg2At(id);
				var bStart = rebuildColumnarBlockWithScope(body, body.stmtArg1At(id), bCount, module, entry, locals,
					false, aliases, out, changes);
				out.emitWhile(condId, bStart, bCount, span);
			case SDoWhile:
				var bCount = body.stmtArg2At(id);
				var bStart = rebuildColumnarBlockWithScope(body, body.stmtArg1At(id), bCount, module, entry, locals,
					false, aliases, out, changes);
				var condId = rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out,
					changes);
				out.emitStmtRow(SDoWhile, span, condId, bStart, bCount);
			case SForIn:
				var iterId = rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.stmtArg1At(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var valName = valId < 0 ? null : body.strings[valId];
				var keySpan = body.extraSpanAt(body.poolAt(meta + 2));
				var valSpanId = body.poolAt(meta + 3);
				var bCount = body.poolAt(meta + 5);
				var loopScope = locals.bindTwo(keyName, valName);
				var bStart = rebuildColumnarBlockWithScope(body, body.poolAt(meta + 4), bCount, module, entry, loopScope,
					loopScope != locals, aliases, out, changes);
				var outMeta = out.pushPool6(out.internString(keyName), valName == null ? -1 : out.internString(valName),
					out.pushExtraSpan(keySpan), valSpanId < 0 ? -1 : out.pushExtraSpan(body.extraSpanAt(valSpanId)),
					bStart, bCount);
				out.emitStmtRow(SForIn, span, iterId, outMeta, 0);
			case SBreak:
				out.emitBreak(span);
			case SContinue:
				out.emitContinue(span);
			case SSwitch:
				var subjId = rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var outCStart = 0;
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null && cCount > 0) {
					var built:Array<AstBodySwitchCase> = [];
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						var patStart = rebuildColumnarExprList(body, sc.patternsStart, sc.patternsCount, module, entry,
							locals, aliases, out, changes);
						var inner = builderCaseLocals(out, out.poolAt(patStart), locals, aliases);
						var guardId = sc.guardExpr == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body,
							sc.guardExpr, module, entry, inner, aliases, out, changes);
						var stmtsStart = rebuildColumnarBlockWithScope(body, sc.stmtsStart, sc.stmtsCount, module,
							entry, inner, inner != locals, aliases, out, changes);
						built.push(new AstBodySwitchCase(patStart, sc.patternsCount, guardId, stmtsStart, sc.stmtsCount,
							out.pushExtraSpan(body.extraSpanAt(sc.span))));
					}
					outCStart = out.addSwitchCases(built);
				}
				var defCount = body.poolAt(meta + 3);
				var defStart = rebuildColumnarBlockWithScope(body, body.poolAt(meta + 2), defCount, module, entry,
					locals, false, aliases, out, changes);
				var outMeta = out.pushPool4(outCStart, cCount, defStart, defCount);
				out.emitStmtRow(SSwitch, span, subjId, outMeta, body.stmtArg2At(id));
			case SExpression:
				out.emitExpressionStmt(
					rebuildColumnarExpr(body, body.stmtArg0At(id), module, entry, locals, aliases, out, changes), span);
			default:
				out.encodeStatement(rewriteStatement(body.decodeStatement(id), module, entry, locals, aliases,
					changes));
		};
	}

	static function rebuildColumnarExpr(body:AstBody, id:AstExprId, module:String, entry:String, locals:LocalScope,
			aliases:Null<AliasTable>, out:AstBodyBuilder, changes:CanonicalChanges):AstExprId {
		var span = body.exprSpanAt(id);
		var kind = body.exprKindAt(id);
		return switch kind {
			case KAnnotatedExpression:
				out.emitExprRow(KAnnotatedExpression, span, body.exprArg0At(id),
					rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, locals, aliases, out, changes), 0);
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KBoolLiteral | KNullLiteral | KUnreachable
				| KEmptyExpression | KErrorExpression | KDefaultArgument | KBreakExpression | KContinueExpression:
				out.emitExprRow(kind, span, body.exprArg0At(id), body.exprArg1At(id), 0);
			case KFloatLiteral:
				out.emitFloatLiteral(body.floats[body.exprArg0At(id)], span);
			case KStringLiteral:
				out.emitStringLiteral(body.strings[body.exprArg0At(id)], span);
			case KTemporaryVariable:
				out.emitExprRow(KTemporaryVariable, span,
					out.internTemporary(body.decodeTemporaryAt(body.exprArg0At(id))), 0, 0);
			case KDeclaredVariable:
				out.emitExprRow(KDeclaredVariable, span, out.internString(body.strings[body.exprArg0At(id)]),
					body.exprArg1At(id), 0);
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				var ref = body.decodeReference(body.exprArg1At(id));
				var imported = importedReference(name, locals, aliases);
				var builtin = imported != null ? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name),
					name, locals, aliases);
				var resolved = imported != null ? storedImport(name, imported, aliases,
					span) : builtin != null ? builtin : stored(moduleMemberPath(name, module, entry, locals), aliases);
				if (resolved != name)
					changes.count++;
				out.emitVariable(resolved, span,
					resolved == name ? ref : compiler.syntax.Ast.AstReference.renamed(ref, name));
			case KMember:
				var qualifiedName = columnarExpressionPath(body, id);
				var imported = qualifiedName == null ? null : importedReference(qualifiedName, locals, aliases);
				var storedPath = qualifiedName == null || imported != null ? null : stored(qualifiedName, aliases);
				var builtin = qualifiedName == null || imported != null ? null : builtinStatic(
					compiler.runtime.BuiltinMethods.staticOfPath(qualifiedName), qualifiedName, locals, aliases);
				if (imported != null && qualifiedName != null) {
					changes.count++;
					out.emitVariable(storedImport(qualifiedName, imported, aliases, span), span);
				} else if (builtin != null) {
					changes.count++;
					out.emitVariable(builtin, span);
				} else if (storedPath != null && storedPath != qualifiedName) {
					changes.count++;
					out.emitVariable(storedPath, span);
				} else {
					out.emitMember(
						rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
						body.strings[body.exprArg1At(id)], span);
				}
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange | KIndex | KExtractor:
				out.emitBinary(kind,
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
					rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, locals, aliases, out, changes), span);
			case KNegate | KNot | KPropagate | KThrowExpression | KSpread | KTextOf:
				out.emitUnary(kind,
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes), span);
			case KPostfixIncrement:
				out.emitExprRow(KPostfixIncrement, span,
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
					body.exprArg1At(id), 0);
			case KCapture | KNamedArgument:
				out.emitExprRow(kind, span, out.internString(body.strings[body.exprArg0At(id)]),
					rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, locals, aliases, out, changes), 0);
			case KConditional:
				out.emitConditional(
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
					rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, locals, aliases, out, changes),
					rebuildColumnarExpr(body, body.exprAuxAt(id), module, entry, locals, aliases, out, changes), span);
			case KBlockExpression:
				var scope = locals, owned = false;
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				var mark = out.stmtStack.length;
				for (i in 0...count) {
					var stmtId:AstStmtId = body.poolAt(start + i);
					var sKind = body.stmtKindAt(stmtId);
					var declared:Null<String> = switch sKind {
						case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
							body.strings[body.stmtArg0At(stmtId)];
						default: null;
					};
					var recursive = sKind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(stmtId)) == KLambda;
					if (declared != null && recursive && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
					out.stmtStack.push(rebuildColumnarStmt(body, stmtId, module, entry, scope, aliases, out, changes));
					if (declared != null && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
				}
				var outStart = count > 0 ? out.pushPoolStmts(out.stmtStack, mark) : 0;
				var resId = rebuildColumnarExpr(body, body.exprAuxAt(id), module, entry, scope, aliases, out, changes);
				out.emitBlockExpression(outStart, count, resId, span);
			case KAssignmentValue:
				out.emitExprRow(KAssignmentValue, span,
					rebuildColumnarStmt(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes), 0, 0);
			case KCast:
				var targetId = body.exprArg1At(id);
				var nextTargetId = targetId < 0 ? -1 : out.internType(rewriteType(body.typeAt(targetId), aliases, null,
					changes));
				out.emitExprRow(KCast, span,
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
					nextTargetId, 0);
			case KCheckType | KIsType:
				out.emitExprRow(kind, span,
					rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out, changes),
					out.internType(rewriteType(body.typeAt(body.exprArg1At(id)), aliases, null, changes)), 0);
			case KGenericCall:
				var innerId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var tCount = body.exprAuxAt(id);
				var tStart = rebuildColumnarTypeList(body, body.exprArg1At(id), tCount, aliases, null, out, changes);
				out.emitExprRow(KGenericCall, span, innerId, tStart, tCount);
			case KSwitchExpression:
				var subjId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.exprAuxAt(id);
				var outMeta = -1;
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null && cCount > 0) {
						var built:Array<AstBodySwitchExprCase> = [];
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							var patStart = rebuildColumnarExprList(body, sc.patternsStart, sc.patternsCount, module,
								entry, locals, aliases, out, changes);
							var inner = builderCaseLocals(out, out.poolAt(patStart), locals, aliases);
							var guardId = sc.guardExpr == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body,
								sc.guardExpr, module, entry, inner, aliases, out, changes);
							var resId = rebuildColumnarExpr(body, sc.resultExpr, module, entry, inner, aliases, out,
								changes);
							built.push(new AstBodySwitchExprCase(patStart, sc.patternsCount, guardId, resId,
								out.pushExtraSpan(body.extraSpanAt(sc.span))));
						}
						outMeta = out.pushPool2(out.addSwitchExprCases(built), built.length);
					}
				}
				var def:AstExprId = body.exprArg1At(id);
				var defId = def == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body, def, module, entry,
					locals, aliases, out, changes);
				out.emitExprRow(KSwitchExpression, span, subjId, defId, outMeta);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				var outStart = 0;
				if (count > 0) {
					var valIds:Array<AstExprId> = [];
					for (i in 0...count)
						valIds.push(rebuildColumnarExpr(body, body.poolAt(start + i * 3 + 1), module, entry, locals,
							aliases, out, changes));
					outStart = out.reservePool(count * 3);
					for (i in 0...count) {
						out.setPool(outStart + i * 3, out.internString(body.strings[body.poolAt(start + i * 3)]));
						out.setPool(outStart + i * 3 + 1, valIds[i]);
						out.setPool(outStart + i * 3 + 2,
							out.pushExtraSpan(body.extraSpanAt(body.poolAt(start + i * 3 + 2))));
					}
				}
				out.emitExprRow(KObjectLiteral, span, outStart, count, 0);
			case KArrayLiteral:
				var count = body.exprArg1At(id);
				var outStart = rebuildColumnarExprList(body, body.exprArg0At(id), count, module, entry, locals, aliases,
					out, changes);
				out.emitArrayLiteral(outStart, count, span);
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				var outStart = 0;
				if (count > 0) {
					var keys:Array<AstExprId> = [];
					var vals:Array<AstExprId> = [];
					for (i in 0...count) {
						keys.push(rebuildColumnarExpr(body, body.poolAt(start + i * 3), module, entry, locals, aliases,
							out, changes));
						vals.push(rebuildColumnarExpr(body, body.poolAt(start + i * 3 + 1), module, entry, locals,
							aliases, out, changes));
					}
					outStart = out.reservePool(count * 3);
					for (i in 0...count) {
						out.setPool(outStart + i * 3, keys[i]);
						out.setPool(outStart + i * 3 + 1, vals[i]);
						out.setPool(outStart + i * 3 + 2,
							out.pushExtraSpan(body.extraSpanAt(body.poolAt(start + i * 3 + 2))));
					}
				}
				out.emitExprRow(KMapLiteral, span, outStart, count, 0);
			case KArrayComprehension:
				var iterId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var valName = valId < 0 ? null : body.strings[valId];
				var inner = locals.bindTwo(keyName, valName);
				var cond:AstExprId = body.poolAt(meta + 2);
				var condId = cond == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body, cond, module, entry,
					inner, aliases, out, changes);
				var bodyValId = rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, inner, aliases, out,
					changes);
				var valSpanId = body.poolAt(meta + 5);
				var outMeta = out.pushPool6(out.internString(keyName), valName == null ? -1 : out.internString(valName),
					condId, body.poolAt(meta + 3), out.pushExtraSpan(body.extraSpanAt(body.poolAt(meta + 4))),
					valSpanId < 0 ? -1 : out.pushExtraSpan(body.extraSpanAt(valSpanId)));
				out.emitExprRow(KArrayComprehension, span, iterId, bodyValId, outMeta);
			case KMapComprehension:
				var iterId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var valName = valId < 0 ? null : body.strings[valId];
				var inner = locals.bindTwo(keyName, valName);
				var cond:AstExprId = body.poolAt(meta + 2);
				var condId = cond == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body, cond, module, entry,
					inner, aliases, out, changes);
				var keyExprId = rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, inner, aliases, out,
					changes);
				var valExprId = rebuildColumnarExpr(body, body.poolAt(meta + 3), module, entry, inner, aliases, out,
					changes);
				var valSpanId = body.poolAt(meta + 5);
				var outMeta = out.pushPool6(out.internString(keyName), valName == null ? -1 : out.internString(valName),
					condId, valExprId, out.pushExtraSpan(body.extraSpanAt(body.poolAt(meta + 4))),
					valSpanId < 0 ? -1 : out.pushExtraSpan(body.extraSpanAt(valSpanId)));
				out.emitExprRow(KMapComprehension, span, iterId, keyExprId, outMeta);
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				var refCode = aux >= 0 ? (aux & 1) : body.poolAt(~aux + 1);
				var argsStart = rebuildColumnarExprList(body, start, count, module, entry, locals, aliases, out,
					changes);
				var receiver = builtinStatic(compiler.runtime.BuiltinMethods.staticReceiverOf(name), name, locals,
					aliases);
				if (receiver != null) {
					changes.count++;
					var recvId = out.emitVariable(receiver, span);
					out.emitMethodCall(recvId, name.substr(name.lastIndexOf(".") + 1), argsStart, count, span);
				} else {
					var local = locals.get(compiler.core.QualifiedName.first(name)) == false;
					var imported = local ? null : resolveOptionalExpressionAlias(name, aliases);
					var builtin = imported != null ? null : builtinStatic(
						compiler.runtime.BuiltinMethods.staticOfPath(name), name, locals, aliases);
					var resolved = imported != null ? storedImport(name, imported, aliases,
						span) : builtin != null ? builtin : stored(moduleMemberPath(name, module, entry, locals),
						aliases);
					if (resolved != name)
						changes.count++;
					var origRef = body.decodeReference(refCode);
					out.emitCall(resolved, argsStart, count, span,
						resolved == name ? origRef : compiler.syntax.Ast.AstReference.renamed(origRef, name));
				}
			case KNativeLayoutQuery:
				var fieldId = body.exprAuxAt(id);
				out.emitExprRow(KNativeLayoutQuery, span, body.exprArg0At(id),
					out.internType(rewriteType(body.typeAt(body.exprArg1At(id)), aliases, null, changes)),
					fieldId < 0 ? -1 : out.internString(body.strings[fieldId]));
			case KKeyPathLiteral:
				var root = body.typeAt(body.exprArg0At(id));
				var fStart = body.exprArg1At(id), fCount = body.exprAuxAt(id);
				var fields:Array<String> = [];
				for (i in 0...fCount)
					fields.push(body.strings[body.poolAt(fStart + i)]);
				var pathRoot = root, pathFields = fields;
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							if (aliases != null && aliases.exists(candidate)
								&& !aliases.exists(EXPRESSION_ONLY_PREFIX + candidate)) {
								var nextName = resolveTypeName(candidate, aliases),
									suffix = name.substr(candidate.length);
								if (nextName != name || suffix.length > 0) {
									changes.count++;
									pathRoot = NamedType(nextName);
									pathFields = (suffix.length == 0 ? [] : suffix.substr(1).split(".")).concat(fields);
								}
								break;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default:
						pathRoot = rewriteType(root, aliases, null, changes);
				}
				var outFStart = 0;
				if (pathFields.length > 0) {
					outFStart = out.reservePool(pathFields.length);
					for (i in 0...pathFields.length)
						out.setPool(outFStart + i, out.internString(pathFields[i]));
				}
				out.emitExprRow(KKeyPathLiteral, span, out.internType(pathRoot), outFStart, pathFields.length);
			case KClosureCall:
				var calleeId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var count = body.exprAuxAt(id);
				var argsStart = rebuildColumnarExprList(body, body.exprArg1At(id), count, module, entry, locals, aliases,
					out, changes);
				out.emitClosureCall(calleeId, argsStart, count, span);
			case KMethodCall:
				var objId = rebuildColumnarExpr(body, body.exprArg0At(id), module, entry, locals, aliases, out,
					changes);
				var meta = body.exprAuxAt(id);
				var argsStart = 0, argsCount = 0;
				if (meta >= 0) {
					argsCount = body.poolAt(meta + 1);
					argsStart = rebuildColumnarExprList(body, body.poolAt(meta), argsCount, module, entry, locals,
						aliases, out, changes);
				}
				out.emitMethodCall(objId, body.strings[body.exprArg1At(id)], argsStart, argsCount, span);
			case KNew:
				var origTypeName = body.strings[body.exprArg0At(id)];
				var typeName = resolveTypeName(origTypeName, aliases);
				if (typeName != origTypeName)
					changes.count++;
				var count = body.exprAuxAt(id);
				var argsStart = rebuildColumnarExprList(body, body.exprArg1At(id), count, module, entry, locals, aliases,
					out, changes);
				out.emitNew(typeName, argsStart, count, span);
			case KNewGeneric:
				var origTypeName = body.strings[body.exprArg0At(id)];
				var typeName = resolveTypeName(origTypeName, aliases);
				if (typeName != origTypeName)
					changes.count++;
				var meta = body.exprArg1At(id);
				var tCount = body.poolAt(meta + 1);
				var tStart = rebuildColumnarTypeList(body, body.poolAt(meta), tCount, aliases, null, out, changes);
				var aCount = body.poolAt(meta + 3);
				var aStart = rebuildColumnarExprList(body, body.poolAt(meta + 2), aCount, module, entry, locals, aliases,
					out, changes);
				var outMeta = out.pushPool4(tStart, tCount, aStart, aCount);
				out.emitExprRow(KNewGeneric, span, out.internString(typeName), outMeta, 0);
			case KNewArray:
				out.emitExprRow(KNewArray, span,
					out.internType(rewriteType(body.typeAt(body.exprArg0At(id)), aliases, null, changes)),
					rebuildColumnarExpr(body, body.exprArg1At(id), module, entry, locals, aliases, out, changes), 0);
			case KNewMap:
				out.emitExprRow(KNewMap, span,
					out.internType(rewriteType(body.typeAt(body.exprArg0At(id)), aliases, null, changes)),
					out.internType(rewriteType(body.typeAt(body.exprArg1At(id)), aliases, null, changes)), 0);
			case KLambda:
				var coldData = body.cold;
				var lamTable = coldData == null ? null : coldData.lambdas;
				if (lamTable == null)
					return out.encodeExpression(rewriteExpression(body.decodeExpression(id), module, entry, locals,
						aliases, changes));
				var lam = lamTable[body.exprArg0At(id)];
				var lamAliases = aliases;
				if (lam.generic != null && lamAliases != null) {
					lamAliases = copyAliases(lamAliases);
					for (parameter in lam.generic.parameters)
						lamAliases.set(parameter, parameter);
				}
				var builtArgs:Array<AstBodyArgument> = [];
				for (arg in lam.arguments) {
					var defId = arg.defaultValue == AstExprId.NONE ? AstExprId.NONE : rebuildColumnarExpr(body,
						arg.defaultValue, module, entry, locals, lamAliases, out, changes);
					var nextType = rewriteType(body.typeAt(arg.type), lamAliases, null, changes);
					builtArgs.push(new AstBodyArgument(out.internString(body.strings[arg.name]),
						out.internType(nextType), out.pushExtraSpan(body.extraSpanAt(arg.span)),
						arg.nameSpan < 0 ? -1 : out.pushExtraSpan(body.extraSpanAt(arg.nameSpan)), arg.optional, defId,
						arg.defaultValueSpan < 0 ? -1 : out.pushExtraSpan(body.extraSpanAt(arg.defaultValueSpan)),
						arg.local, arg.metadata, arg.escapesByDefault));
				}
				var bodyScope = bindColumnarArguments(locals, body, lam.arguments);
				var bCount = body.exprAuxAt(id);
				var bStart = rebuildColumnarBlockWithScope(body, body.exprArg1At(id), bCount, module, entry, bodyScope,
					bodyScope != locals, lamAliases, out, changes);
				var nextGeneric = lam.generic;
				if (nextGeneric != null) {
					var markC = changes.count;
					var nextConstraints = rewriteConstraints(nextGeneric.constraints, lamAliases,
						nextGeneric.parameters, changes);
					if (changes.count > markC)
						nextGeneric = {
							parameters: nextGeneric.parameters,
							constraints: nextConstraints
						};
				}
				var lamId = out.addLambda(new AstBodyLambda(builtArgs, out.internString(body.strings[lam.identity]),
					lam.isInline, lam.isNamed, nextGeneric));
				out.emitExprRow(KLambda, span, lamId, bStart, bCount);
			default:
				out.encodeExpression(rewriteExpression(body.decodeExpression(id), module, entry, locals, aliases,
					changes));
		};
	}
}
