package compiler.semantic;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;

/**
 * The default methods of interfaces (`interface Reader { function readAll():Bytes { ... } }`, ADR 0007 section 10), given to
 * the classes that implement them. A default is checked once, in its interface's own terms (`ProgramTyper.checkDefaults`): it
 * may use what the interface declares, and its errors are reported there. A class that neither declares a default's method nor
 * inherits it from a base class gets a copy of it, which is the default's code for the class: typed as the class's own method,
 * with `this` the class and the interface's type parameters bound as the class implements the interface
 * (`AstFunction.interfaceDefault`). The copy keeps the interface's positions, so what the body may name is what the interface's
 * module may. A base class's copy is inherited like any of its methods, and an override replaces it.
 *
 * Two defaults of one method from different interfaces reaching a class are an error unless the class declares the method:
 * which one runs would otherwise depend on the order of `implements`.
 *
 * As `InterfaceFieldAccessors` adds accessors, the copies are added where the program is assembled, since they depend on the
 * interfaces of other modules. A copy reads its default's body (`FactAspect.Body` of `Interface.method`), so editing the default
 * types every copy again.
 */
class InterfaceDefaults {
	/** Adds the copies to the classes and returns them, each with the class that now declares it. */
	public static function add(classes:Array<AstClass>, interfaces:Array<AstInterface>):Array<{
		owner:String,
		method:AstFunction,
		declaration:AstClass
	}> {
		if (!hasDefaults(interfaces))
			return [];
		var indexOf:Map<String, Int> = [],
			interfaceByName:Map<String, AstInterface> =
				[for (declaration in interfaces) declaration.name => declaration];
		for (index in 0...classes.length)
			indexOf.set(classes[index].name, index);
		var added:Array<{owner:String, method:AstFunction, declaration:AstClass}> = [], done:Map<String, Bool> = [];
		function hasMethod(className:Null<String>, name:String):Bool {
			var seen:Map<String, Bool> = [];
			while (className != null && !seen.exists(className)) {
				seen.set(className, true);
				var index = indexOf.get(className);
				if (index == null)
					return false;
				for (method in classes[index].methods)
					if (method.name == name && !method.isStatic)
						return true;
				className = nominalName(classes[index].base);
			}
			return false;
		}
		function visit(className:String):Void {
			if (done.exists(className))
				return;
			done.set(className, true);
			var index = indexOf.get(className);
			if (index == null)
				return;
			// A base class's copies are inherited: it is given its own first.
			var baseName = nominalName(classes[index].base);
			if (baseName != null)
				visit(baseName);
			var declaration = classes[index];
			if (declaration.isExtern == true)
				return;
			var found:Map<String, {owner:AstInterface, method:AstFunction, bound:Map<String, AstType>}> = [],
				order:Array<String> = [];
			for (implemented in declaration.interfaces)
				collect(implemented, interfaceByName, [], (owner, method, bound) -> {
					if (hasMethod(className, method.name))
						return;
					var held = found.get(method.name);
					if (held == null) {
						found.set(method.name, {owner: owner, method: method, bound: bound});
						order.push(method.name);
					} else if (held.owner.name != owner.name)
						throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Class "$className" has the default methods of both "${held.owner.name}" and "${owner.name}" for '
							+ '"${method.name}": declare "${method.name}" in it',
							declaration.span));
				});
			if (order.length == 0)
				return;
			var copies = [];
			for (name in order) {
				var entry = found.get(name);
				if (entry != null)
					copies.push(copyOf(entry));
			}
			classes[index] = InterfaceFieldAccessors.withMethods(declaration, copies);
			for (copy in copies)
				added.push({owner: className, method: copy, declaration: classes[index]});
		}
		for (declaration in classes.copy())
			visit(declaration.name);
		return added;
	}

	/** Adds the copies to the enums and returns them, each with the enum that now declares it. */
	public static function addEnums(enums:Array<AstEnum>, interfaces:Array<AstInterface>):Array<{
		owner:String,
		method:AstFunction,
		declaration:AstEnum
	}> {
		if (!hasDefaults(interfaces))
			return [];
		var interfaceByName:Map<String, AstInterface> =
			[for (declaration in interfaces) declaration.name => declaration];
		var added:Array<{owner:String, method:AstFunction, declaration:AstEnum}> = [];
		for (index in 0...enums.length) {
			var declaration = enums[index], conformances = declaration.conformances;
			if (conformances == null || conformances.length == 0)
				continue;
			function hasMethod(name:String):Bool {
				var methods = declaration.methods;
				if (methods != null)
					for (method in methods)
						if (method.name == name && !method.isStatic)
							return true;
				return false;
			}
			var found:Map<String, {owner:AstInterface, method:AstFunction, bound:Map<String, AstType>}> = [],
				order:Array<String> = [];
			for (implemented in conformances)
				collect(implemented, interfaceByName, [], (owner, method, bound) -> {
					if (hasMethod(method.name))
						return;
					var held = found.get(method.name);
					if (held == null) {
						found.set(method.name, {owner: owner, method: method, bound: bound});
						order.push(method.name);
					} else if (held.owner.name != owner.name)
						throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Enum "${declaration.name}" has the default methods of both "${held.owner.name}" and "${owner.name}" for '
							+ '"${method.name}": declare "${method.name}" in it',
							declaration.span));
				});
			if (order.length == 0)
				continue;
			var copies = [];
			for (name in order) {
				var entry = found.get(name);
				if (entry != null)
					copies.push(copyOf(entry));
			}
			enums[index] = withEnumMethods(declaration, copies);
			for (copy in copies)
				added.push({owner: declaration.name, method: copy, declaration: enums[index]});
		}
		return added;
	}

	/** `declaration` with `added` appended to its methods. */
	public static function withEnumMethods(declaration:AstEnum, added:Array<AstFunction>):AstEnum {
		if (added.length == 0)
			return declaration;
		var methods = (declaration.methods ?? []).copy();
		for (method in added)
			methods.push(method);
		return {
			name: declaration.name,
			nameSpan: declaration.nameSpan,
			visibility: declaration.visibility,
			typeParameters: declaration.typeParameters,
			typeConstraints: declaration.typeConstraints,
			conformances: declaration.conformances,
			methods: methods,
			fields: declaration.fields,
			constants: declaration.constants,
			metadata: declaration.metadata,
			cases: declaration.cases,
			span: declaration.span
		};
	}

	/**
	 * `program` with the copies its classes and enums do not have yet: all of them for a program no assembly gave them
	 * (`compiler.Frontend`), none for one that did.
	 */
	public static function withDefaults(program:AstProgram):AstProgram {
		var classes = program.classes.copy(),
			enums = program.enums.copy(),
			addedClasses = add(classes, program.interfaces).length,
			addedEnums = addEnums(enums, program.interfaces).length;
		return addedClasses == 0 && addedEnums == 0 ? program : {
			packageName: program.packageName,
			imports: program.imports,
			usings: program.usings,
			aliases: program.aliases,
			enums: enums,
			abstracts: program.abstracts,
			dimensions: program.dimensions,
			interfaces: program.interfaces,
			classes: classes,
			functions: program.functions,
			fields: program.fields
		};
	}

	static function hasDefaults(interfaces:Array<AstInterface>):Bool {
		for (declaration in interfaces)
			for (method in declaration.methods)
				if (method.isDefault == true)
					return true;
		return false;
	}

	/**
	 * Visits the default methods of the interface `type` and of its bases, with each interface's type parameters bound as the
	 * implementing class sees them. An interface's own method hides a base's of the same name: a base's default it redeclares
	 * without a body is no default of the class.
	 */
	static function collect(type:AstType, interfaces:Map<String, AstInterface>, visited:Array<String>,
			found:(AstInterface, AstFunction, Map<String, AstType>) -> Void, ?hidden:Map<String, Bool>):Void {
		var name = nominalName(type), declaration = name == null ? null : interfaces.get(name);
		if (declaration == null || visited.indexOf(declaration.name) >= 0)
			return;
		visited.push(declaration.name);
		var bound:Map<String, AstType> = [];
		switch type {
			case AppliedType(_, arguments):
				for (index in 0...declaration.typeParameters.length)
					if (index < arguments.length)
						bound.set(declaration.typeParameters[index], arguments[index]);
			default:
		}
		var hides:Map<String, Bool> = hidden == null ? [] : hidden.copy();
		for (method in declaration.methods) {
			if (method.isDefault == true && !hides.exists(method.name))
				found(declaration, method, bound);
			hides.set(method.name, true);
		}
		for (base in declaration.bases)
			collect(ImplicitConstructors.substitute(base, bound), interfaces, visited, found, hides);
	}

	/** The class's copy of a default: its signature in the class's terms, its body bound to them when typed. */
	static function copyOf(source:{owner:AstInterface, method:AstFunction, bound:Map<String, AstType>}):AstFunction {
		var method = source.method, bound = source.bound, owner = source.owner;
		var arguments:Array<AstArgument> = [
			for (argument in method.arguments)
				{
					name: argument.name,
					type: ImplicitConstructors.substitute(argument.type, bound),
					span: argument.span,
					optional: argument.optional,
					defaultValue: argument.defaultValue,
					defaultValueSpan: argument.defaultValueSpan,
					nameSpan: argument.nameSpan,
					local: argument.local,
					metadata: argument.metadata,
					escapesByDefault: argument.escapesByDefault
				}
		];
		return {
			name: method.name,
			nameSpan: method.nameSpan,
			isStatic: false,
			visibility: AstVisibility.Public,
			isOverride: null,
			isDynamic: null,
			isAbstract: null,
			isDefault: null,
			interfaceDefault: {
				owner: owner.name,
				typeParameters: owner.typeParameters,
				typeArguments: [
					for (parameter in owner.typeParameters)
						bound.get(parameter) ?? NamedType("Dynamic")
				]
			},
			isExtern: false,
			isInline: method.isInline,
			isAsync: method.isAsync,
			isUnsafe: method.isUnsafe,
			metadata: method.metadata,
			typeParameters: method.typeParameters,
			typeConstraints: method.typeConstraints,
			arguments: arguments,
			result: ImplicitConstructors.substitute(method.result, bound),
			body: method.body,
			span: method.span
		};
	}

	static function nominalName(type:Null<AstType>):Null<String>
		return switch type {
			case NamedType(name), AppliedType(name, _): name;
			default: null;
		};
}
