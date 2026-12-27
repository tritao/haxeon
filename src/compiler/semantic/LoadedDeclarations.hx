package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.syntax.Ast;
import compiler.types.analysis.PurityAnnotations;

/**
 * The program's declarations by canonical name for an analysis that reads few of them in a build that has not loaded them all (a
 * restart that stays lazy, ADR 0025 F5.3): a lookup that misses loads the module declaring the name, and makes the methods its
 * class or enum is given from other declarations (`ImplicitConstructors`, `InterfaceFieldAccessors`, `InterfaceDefaults`).
 */
class LoadedDeclarations implements compiler.types.analysis.PurityInference.PurityNames {
	public final classes:DeclarationTable<AstClass>;

	/** Every function, module functions and the methods of every type, as `SemanticProgram.fillSignatures` holds them. */
	public final signatures:DeclarationTable<AstFunction>;

	public final abstracts:Map<String, AstAbstract> = [];
	public final aliases:Map<String, AstTypeAlias> = [];

	final typeNames:Map<String, Bool> = [];
	final interfaces:Map<String, AstInterface> = [];
	final enums:Map<String, AstEnum> = [];
	final classesByName:Map<String, AstClass> = [];
	final signaturesByName:Map<String, AstFunction> = [];
	final asked:Map<String, Bool> = [];
	final held:Map<String, Bool> = [];
	final given:Map<String, Bool> = [];

	/** The program's functions annotated pure, which need no declaration loaded. */
	final annotatedPure:Map<String, Bool>;

	final moduleOf:(String) -> Null<String>;
	final canonicalOf:(String) -> Null<CanonicalModule>;

	/** `moduleOf` gives the module that declares a name, and `canonicalOf` a module's declarations, loading them. */
	public function new(annotatedPure:Map<String, Bool>, @:escaping moduleOf:(String) -> Null<String>,
			@:escaping canonicalOf:(String) -> Null<CanonicalModule>) {
		this.annotatedPure = annotatedPure;
		this.moduleOf = moduleOf;
		this.canonicalOf = canonicalOf;
		classes = new DeclarationTable(FactAspect.Members, FactAspect.Shape, DeclarationFacts.KIND_CLASSES,
			classesByName);
		signatures = new DeclarationTable(FactAspect.Signature, FactAspect.Signature, DeclarationFacts.KIND_CLASSES,
			signaturesByName);
		classes.onMiss = load;
		signatures.onMiss = name -> {
			load(name);
			if (!signaturesByName.exists(name))
				giveMethods(QualifiedName.parentOrEmpty(name));
		};
	}

	/** Loads the module that declares `name`, when one does. */
	public function load(name:String):Void {
		if (asked.exists(name))
			return;
		asked.set(name, true);
		var module = moduleOf(name);
		if (module == null || held.exists(module))
			return;
		held.set(module, true);
		var canonical = canonicalOf(module);
		if (canonical == null)
			return;
		for (declaration in canonical.aliases)
			aliases.set(declaration.name, declaration);
		for (declaration in canonical.enums) {
			typeNames.set(declaration.name, true);
			enums.set(declaration.name, declaration);
		}
		for (declaration in canonical.interfaces) {
			typeNames.set(declaration.name, true);
			interfaces.set(declaration.name, declaration);
			for (method in declaration.methods)
				signaturesByName.set(declaration.name + "." + method.name, method);
		}
		for (declaration in canonical.classes) {
			typeNames.set(declaration.name, true);
			classesByName.set(declaration.name, declaration);
			for (method in declaration.methods)
				signaturesByName.set(declaration.name + "." + method.name, method);
		}
		for (declaration in canonical.abstracts) {
			typeNames.set(declaration.name, true);
			abstracts.set(declaration.name, declaration);
			for (method in declaration.methods)
				signaturesByName.set(declaration.name + "." + method.name,
					SemanticProgram.withOwnerTypeParameters(method, declaration.typeParameters));
		}
		for (fn in canonical.programFunctions)
			signaturesByName.set(fn.name, fn);
	}

	/** Holds the methods class or enum `owner` is given from its base, its fields or its interfaces, loading those. */
	function giveMethods(owner:String):Void {
		if (given.exists(owner))
			return;
		given.set(owner, true);
		var reachedClasses:Array<AstClass> = [],
			reachedInterfaces:Array<AstInterface> = [],
			seen:Map<String, Bool> = [];
		function reach(type:Null<AstType>):Void {
			if (type == null)
				return;
			for (name in ImplicitConstructors.namedTypes(type)) {
				if (seen.exists(name))
					continue;
				seen.set(name, true);
				load(name);
				var classDecl = classesByName.get(name), interfaceDecl = interfaces.get(name);
				if (classDecl != null) {
					reachedClasses.push(classDecl);
					reach(classDecl.base);
					for (implemented in classDecl.interfaces)
						reach(implemented);
					if (classDecl.isStruct == true)
						for (field in classDecl.fields)
							if (!field.isStatic)
								reach(field.type);
				} else if (interfaceDecl != null) {
					reachedInterfaces.push(interfaceDecl);
					for (base in interfaceDecl.bases)
						reach(base);
				}
			}
		}
		var enumDecl = enums.get(owner), conformances = enumDecl == null ? null : enumDecl.conformances;
		if (enumDecl != null && conformances != null) {
			for (conformance in conformances)
				reach(conformance);
			for (copy in InterfaceDefaults.addEnums([enumDecl], reachedInterfaces))
				signaturesByName.set(copy.owner + "." + copy.method.name, copy.method);
			return;
		}
		reach(NamedType(owner));
		for (made in ImplicitConstructors.add(reachedClasses))
			signaturesByName.set(made.owner + ".new", made.method);
		for (made in InterfaceFieldAccessors.add(reachedClasses, reachedInterfaces))
			signaturesByName.set(made.owner + "." + made.method.name, made.method);
		for (made in InterfaceDefaults.add(reachedClasses, reachedInterfaces))
			signaturesByName.set(made.owner + "." + made.method.name, made.method);
	}

	/** Loads what decides whether `type` is a scalar (`PurityInference.isScalarValue`): the typedefs and abstracts it goes through. */
	public function loadScalar(type:Null<AstType>, depth:Int = 0):Void
		switch type {
			case NamedType(name) if (depth <= 16):
				load(name);
				var alias = aliases.get(name), declaration = abstracts.get(name);
				if (alias != null)
					loadScalar(alias.type, depth + 1);
				else if (declaration != null)
					loadScalar(declaration.underlying, depth + 1);
			default:
		}

	public function isAnnotatedPure(name:String):Bool
		return PurityAnnotations.isPureByName(name) || annotatedPure.exists(name);

	public function isTypeName(name:String):Bool {
		load(name);
		return typeNames.exists(name);
	}
}
