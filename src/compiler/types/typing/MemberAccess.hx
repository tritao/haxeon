package compiler.types.typing;

import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.core.OverlaySymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolId;
import compiler.semantic.TypeStatics;
import compiler.semantic.ModuleFields;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.InternalAccess;
import compiler.syntax.Ast;

/** A class's field, with the class that declares it. */
struct DeclaredField {
	public final declaration:AstClass;
	public final field:AstField;
}

/** A member that source names, as written where it is declared. */
typedef DeclaredMember = {
	/** The class, interface or abstract that declares it. */
	final owner:String;

	final name:String;

	/**
	 * Its visibility as written; an override written without a modifier has the visibility of what it overrides, and an
	 * interface's method is public whatever it is written.
	 */
	final visibility:AstVisibility;

	/** Where it is declared: a module-level variable is visible to its whole module, which is its source file. */
	final declaredIn:SourceSpan;

	final ownerMetadata:Array<AstMetadata>;
	final metadata:Null<Array<AstMetadata>>;
}

/**
 * The typer's one way to the members of classes, interfaces and abstracts.
 *
 * The lookups (`classField`, `methodInfo`) are pure: representation queries, generated code, inference and probes use them freely.
 * The access entry points (`field`, `method`) are for a member the user's source names: a field read or write, a method call or
 * method value, a static, a constructor, `super`. Each finds the member where it is declared and requires that the code reaching it
 * may, which is where Haxe's `private` is decided (`canAccess`: the declaring class and its subclasses, `@:allow`, `@:access`,
 * `@:privateAccess`). A site the compiler generates, or one that reads a member for its own reasons, does not call them.
 */
class MemberAccess {
	/**
	 * The field `name` of class `className`: an instance field of it or of the nearest base class declaring it, or a static field of
	 * `className` itself (statics are not inherited, as in Haxe).
	 */
	public static function classField(session:TypingSession, className:String, name:String,
			isStatic:Bool):Null<DeclaredField> {
		// An abstract's or enum's static variables are its storage class's (`TypeStatics`).
		if (isStatic && (session.declarations.abstracts.exists(className) || session.hasEnum(className)))
			className = TypeStatics.storageName(className);
		return classFieldWalk(session, className, session.classDecls.header(className), name, isStatic);
	}

	/** `classField` keyed by pre-interned `DeclarationId`, avoiding outer `StringMap` lookups. */
	public static function classFieldById(session:TypingSession, owner:DeclarationId, name:String,
			isStatic:Bool):Null<DeclaredField> {
		if (isStatic && (session.declarations.abstracts.existsById(owner.symbol)
			|| session.enumDecls.existsById(owner.symbol))) {
			var storage = TypeStatics.storageName(owner.name);
			return classFieldWalk(session, storage, session.classDecls.header(storage), name, isStatic);
		}
		return classFieldWalk(session, owner.name, session.classDecls.headerById(owner.symbol), name, isStatic);
	}

	static function classFieldWalk(session:TypingSession, className:String, firstDecl:Null<AstClass>, name:String,
			isStatic:Bool):Null<DeclaredField> {
		// A cycle is found without remembering the walk: a second walker at half the speed meets the first only on one.
		var owner:Null<String> = className, slow:Null<String> = className, steps = 0;
		var declaration = firstDecl;
		while (owner != null) {
			if (declaration == null)
				return null;
			session.readMember(FactAspect.ClassField, owner, name);
			for (field in declaration.fields)
				if (field.name == name && field.isStatic == isStatic)
					return new DeclaredField(declaration, field);
			// A static belongs to the class that declares it: a subclass neither inherits it nor names it.
			if (isStatic)
				return null;
			owner = declaration.base == null ? null : baseName(declaration.base);
			if (++steps % 2 == 0)
				slow = baseClassOf(session, slow);
			if (owner != null && owner == slow)
				throw new InternalError('Cyclic class hierarchy while resolving "$className.$name"');
			declaration = owner == null ? null : session.classDecls.header(owner);
		}
		return null;
	}

	static function member<V>(session:TypingSession, table:OverlaySymbolMap<Map<String, V>>, owner:String,
			name:String):Null<V> {
		// A lookup of one member reads that member: its signature, which says whether it is there.
		session.readMember(FactAspect.Signature, owner, name);
		var symbol = SymbolTable.known(owner),
			members = symbol.isNone() ? null : table.get(symbol);
		if (members == null) {
			var miss = session.signatures.onMiss;
			if (miss != null) {
				miss(owner);
				symbol = SymbolTable.known(owner);
				members = symbol.isNone() ? null : table.get(symbol);
			}
		}
		return members == null ? null : members.get(name);
	}

	static function memberBySymbol<V>(session:TypingSession, table:OverlaySymbolMap<Map<String, V>>, ownerName:String,
			ownerSymbol:SymbolId, name:String):Null<V> {
		session.readMemberBySymbol(FactAspect.Signature, ownerSymbol, name);
		var members = table.get(ownerSymbol);
		if (members == null) {
			var miss = session.signatures.onMiss;
			if (miss != null) {
				miss(ownerName);
				members = table.get(ownerSymbol);
			}
		}
		return members == null ? null : members.get(name);
	}

	static inline function memberById<V>(session:TypingSession, table:OverlaySymbolMap<Map<String, V>>,
			owner:DeclarationId,
			name:String):Null<V>
		return memberBySymbol(session, table, owner.name, owner.symbol, name);

	static function baseClassOf(session:TypingSession, className:Null<String>):Null<String> {
		var declaration = className == null ? null : session.classDecls.header(className);
		return declaration == null || declaration.base == null ? null : baseName(declaration.base);
	}

	/**
	 * The method `name` declared directly on `className` (no base-class walk): use for static calls/values, which never
	 * inherit from base classes, so warm builds do not record spurious reads on base classes.
	 */
	public static function ownMethodInfo(session:TypingSession, className:String,
			name:String):Null<SemanticMethodInfo>
		return member(session, session.methodsByOwner, className, name);

	/** `ownMethodInfo` keyed by pre-interned `DeclarationId`. */
	public static inline function ownMethodInfoById(session:TypingSession, owner:DeclarationId,
			name:String):Null<SemanticMethodInfo>
		return memberById(session, session.methodsByOwner, owner, name);

	/**
	 * The method `name` of `className`: its own, or an instance method of its base classes or (for an interface) its base
	 * interfaces, first found first. A static method is `className`'s own only: statics are not inherited, as in Haxe, so
	 * `Derived.make()` and a bare `make()` inside Derived do not reach Base's static `make`.
	 */
	public static function methodInfo(session:TypingSession, className:String, name:String):Null<SemanticMethodInfo> {
		var found = findMethod(session, className, name);
		return found == null || (found.isStatic && found.owner != className) ? null : found;
	}

	/** `methodInfo` keyed by pre-interned `DeclarationId`, avoiding the outer `StringMap` lookup. */
	public static inline function methodInfoById(session:TypingSession, owner:DeclarationId,
			name:String):Null<SemanticMethodInfo>
		return methodInfoBySymbol(session, owner.name, owner.symbol, name);

	/** `methodInfo` keyed by pre-interned `SymbolId`, avoiding the outer `StringMap` lookup. */
	public static function methodInfoBySymbol(session:TypingSession, ownerName:String, ownerSymbol:SymbolId,
			name:String):Null<SemanticMethodInfo> {
		var found = findMethodBySymbol(session, ownerName, ownerSymbol, name);
		return found == null || (found.isStatic && found.ownerSymbol != ownerSymbol) ? null : found;
	}

	static function findMethodBySymbol(session:TypingSession, ownerName:String, ownerSymbol:SymbolId,
			name:String):Null<SemanticMethodInfo> {
		var info = memberBySymbol(session, session.methodsByOwner, ownerName, ownerSymbol, name);
		if (info != null)
			return info;
		var classDecl = session.classDecls.headerById(ownerSymbol);
		if (classDecl != null) {
			var base = classDecl.base;
			return base == null ? null : findMethod(session, BodyTyper.inheritanceName(base), name);
		}
		var interfaceDecl = session.interfaceDecls.getById(ownerSymbol);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases) {
				var inherited = findMethod(session, BodyTyper.inheritanceName(base), name);
				if (inherited != null)
					return inherited;
			}
		return null;
	}

	static function findMethod(session:TypingSession, className:String, name:String):Null<SemanticMethodInfo> {
		var info = member(session, session.methodsByOwner, className, name);
		if (info != null)
			return info;
		var classDecl = session.classDecls.header(className);
		if (classDecl != null) {
			var base = classDecl.base;
			return base == null ? null : findMethod(session, BodyTyper.inheritanceName(base), name);
		}
		var interfaceDecl = session.interfaceDecls.get(className);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases) {
				var inherited = findMethod(session, BodyTyper.inheritanceName(base), name);
				if (inherited != null)
					return inherited;
			}
		return null;
	}

	/**
	 * Source names the field `name` of class `className` (an instance field of a value of that class, or a static through the
	 * class): requires that it may be reached from here. A name that is not a class field (a platform field, an interface's or a
	 * structure's) has nothing to require.
	 */
	public static function field(session:TypingSession, className:String, name:String, isStatic:Bool,
			span:SourceSpan):Void {
		var found = classField(session, className, name, isStatic);
		if (found != null)
			requireField(session, found.declaration, found.field, span);
	}

	public static function fieldById(session:TypingSession, owner:DeclarationId, name:String, isStatic:Bool,
			span:SourceSpan):Void {
		var found = classFieldById(session, owner, name, isStatic);
		if (found != null)
			requireField(session, found.declaration, found.field, span);
	}

	/** Source reaches `field` of `declaration`, found already (a write, which finds the field to check its property rules). */
	public static function requireField(session:TypingSession, declaration:AstClass, field:AstField,
			span:SourceSpan):Void {
		if (field.visibility == AstVisibility.Public && !session.declarations.hasInternalTypes())
			return;
		require(session, {
		// An abstract's static is reached as the abstract's member, where its storage class keeps it.
		owner: TypeStatics.ownerOf(declaration.name) ?? declaration.name,
			name: field.name,
			visibility: field.visibility,
			declaredIn: field.span,
			ownerMetadata: declaration.metadata,
			metadata: field.metadata}, span);
	}

	/** Source reaches the property `field` of abstract `declaration`: a read or write, which calls its accessor. */
	public static function abstractProperty(session:TypingSession, declaration:AstAbstract,
			field:AstField, span:SourceSpan):Void
		require(session, {
			owner: declaration.name,
			name: field.name,
			visibility: field.visibility,
			declaredIn: field.span,
			ownerMetadata: declaration.metadata == null ? [] : declaration.metadata,
			metadata: field.metadata
		}, span);

	/** Source reaches the variable or property `field` of interface `declaration`: a read or write, which calls its accessor. */
	public static function interfaceProperty(session:TypingSession, declaration:AstInterface, field:AstField,
			span:SourceSpan):Void
		require(session, {
			owner: declaration.name,
			name: field.name,
			visibility: field.visibility,
			declaredIn: field.span,
			ownerMetadata: [],
			metadata: field.metadata
		}, span);

	/**
	 * Source names the method `name` that `owner` declares (`owner.new` for a constructor): a call, a method value or `super`.
	 * `owner` is the declaring class, interface or abstract, as the method's lookup found it.
	 */
	/** Requires that the code being typed may reach `method`, which the enum `owner` declares. */
	public static function enumMethod(session:TypingSession, owner:String, method:compiler.syntax.Ast.AstFunction,
			span:SourceSpan):Void {
		require(session, {
			owner: owner,
			// A per-case constant is reached by its name, not its getter's.
			name: compiler.semantic.EnumConstants.constantOf(method.name) ?? method.name,
			visibility: method.visibility,
			declaredIn: method.span,
			ownerMetadata: ownerMetadata(session, owner),
			metadata: method.metadata
		}, span);
		if (method.isUnsafe == true)
			requireUnsafeFunction(session, owner + "." + method.name, span);
	}

	public static function method(session:TypingSession, owner:String, name:String, span:SourceSpan):Void {
		var declared = member(session, session.signaturesByOwner, owner, name);
		if (declared != null)
			methodDeclared(session, owner, name, declared, span);
	}

	/**
	 * `method` when the caller already resolved `declared:AstFunction` (e.g. from `SemanticMethodInfo.signature`): avoids a
	 * redundant `signaturesByOwner` lookup, and fast-paths `Public` methods without allocating a `DeclaredMember` or probing
	 * `interfaceDecls` / `classDecls`.
	 */
	public static function methodDeclared(session:TypingSession, owner:String, name:String, declared:AstFunction,
			span:SourceSpan):Void {
		if (declared.visibility == AstVisibility.Public) {
			if (session.declarations.isInternalType(owner))
				InternalAccess.require(session.declarations.sourcePackages, owner, declared.span, span);
			if (declared.isUnsafe == true)
				requireUnsafeFunction(session, owner + "." + name, span);
			return;
		}
		require(session, declaredMemberOf(session, owner, name, declared), span);
		if (declared.isUnsafe == true)
			requireUnsafeFunction(session, owner + "." + name, span);
	}

	/** Requires that the current context is inside an `unsafe { ... }` block or an `unsafe` function (`E1039`). */
	public static function requireUnsafe(session:TypingSession, operation:String, span:SourceSpan):Void {
		if (session.currentContext.unsafeDepth > 0)
			return;
		throw new CompileError(new Diagnostic(DiagnosticCode.UNSAFE_REQUIRED,
			'$operation requires an unsafe block (`unsafe { ... }`) or an `unsafe` function', span));
	}

	/** Requires an unsafe region when calling `name`, a function declared `unsafe` (`E1039`). */
	public static function requireUnsafeFunction(session:TypingSession, name:String, span:SourceSpan):Void {
		if (session.currentContext.unsafeDepth > 0)
			return;
		throw new CompileError(new Diagnostic(DiagnosticCode.UNSAFE_REQUIRED,
			'Calling unsafe function "$name" requires an unsafe block (`unsafe { ... }`) or an `unsafe` function',
			span));
	}

	/**
	 * Whether the code being typed may reach the method `name` that `owner` declares, as `method` requires, without reporting:
	 * Haxe passes over a static extension it may not reach and tries the next (`static extensions`, `can_access`).
	 */
	public static function mayReachMethod(session:TypingSession, owner:String, name:String, span:SourceSpan):Bool {
		var member = declaredMethod(session, owner, name);
		return member == null || (reachable(session, member, span) && (internalName(session, member) == null
			|| InternalAccess.allows(session.declarations.sourcePackages, member.declaredIn, span)));
	}

	/**
	 * The name an `E1031` reports when `member` is internal, written so itself or a member of an internal type (`owner`), or null
	 * when it may be named from any package. A module-level variable is named by its module.
	 */
	static function internalName(session:TypingSession, member:DeclaredMember):Null<String> {
		if (session.declarations.isInternalType(member.owner))
			return member.owner;
		if (!member.visibility.isInternal())
			return null;
		var storage = ModuleFields.storageName("");
		return member.owner.endsWith(storage)
			? member.owner.removeSuffix(storage) + "." + member.name : member.owner + "." + member.name;
	}

	public static function isPublicMethod(session:TypingSession, owner:String, name:String):Bool {
		var member = declaredMethod(session, owner, name);
		return member != null && isPublic(session, member);
	}

	static function declaredMethod(session:TypingSession, owner:String, name:String):Null<DeclaredMember> {
		var declared = member(session, session.signaturesByOwner, owner, name);
		return declared == null ? null : declaredMemberOf(session, owner, name, declared);
	}

	static function declaredMemberOf(session:TypingSession, owner:String, name:String,
			declared:AstFunction):DeclaredMember
		return {
			owner: owner,
			name: name,
			visibility: session.hasInterface(owner) ? AstVisibility.Public : (declared.visibility
				== AstVisibility.Unwritten
				&& declared.isOverride == true) ? overriddenVisibility(session, owner, name) : declared.visibility,
			declaredIn: declared.span,
			ownerMetadata: ownerMetadata(session, owner),
			metadata: declared.metadata
		};

	/**
	 * Requires that `member` may be reached from the code being typed (`E1030`, worded as Haxe words it): it is public, or the code
	 * may reach a private member of its owner (`canAccess`), or it is a module-level variable read in its own module.
	 */
	static function require(session:TypingSession, member:DeclaredMember, span:SourceSpan):Void {
		if (reachable(session, member, span)) {
			var internal = internalName(session, member);
			if (internal != null)
				InternalAccess.require(session.declarations.sourcePackages, internal, member.declaredIn, span);
			return;
		}
		throw new CompileError(new Diagnostic(DiagnosticCode.PRIVATE_ACCESS, member.name == "new"
			? 'Cannot access private constructor of ${member.owner}' : 'Cannot access private field ${member.name}',
			span));
	}

	static function reachable(session:TypingSession, member:DeclaredMember, span:SourceSpan):Bool
		return isPublic(session, member)
			|| canAccess(session, member.owner, member.ownerMetadata, member.name, member.metadata)
			|| (member.owner.endsWith(ModuleFields.storageName(""))
			&& span.file.path == member.declaredIn.file.path);

	/**
	 * Whether `member` is public, by Haxe's rule: as written, or with no modifier, when its owner is an interface, an extern
	 * class, or a class with `@:publicFields`; a class's or abstract's member is private otherwise.
	 */
	static function isPublic(session:TypingSession, member:DeclaredMember):Bool {
		if (member.visibility != AstVisibility.Unwritten)
			return member.visibility.reachable(false);
		if (session.hasInterface(member.owner))
			return true;
		var classDecl = session.classDecls.header(member.owner);
		if (classDecl != null && classDecl.isExtern == true)
			return true;
		var abstractDecl = session.declarations.abstractDeclaration(member.owner);
		if (abstractDecl != null && abstractDecl.isExtern == true)
			return true;
		for (entry in member.ownerMetadata)
			if (entry.name == "publicFields")
				return true;
		return false;
	}

	/**
	 * An override written without a modifier has the visibility of the method it overrides, as in Haxe. One that overrides
	 * nothing is a broken declaration, which the inherited-method check reports (`E1020`); it is not reported again here.
	 */
	static function overriddenVisibility(session:TypingSession, owner:String, name:String):AstVisibility {
		var classDecl = session.classDecls.header(owner);
		var current = classDecl == null || classDecl.base == null ? null : baseName(classDecl.base),
			seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var declared = member(session, session.signaturesByOwner, current, name);
			if (declared != null && (declared.visibility != AstVisibility.Unwritten || declared.isOverride != true))
				return declared.visibility == AstVisibility.Unwritten ? AstVisibility.Private : declared.visibility;
			var base = session.classDecls.header(current);
			current = base == null || base.base == null ? null : baseName(base.base);
		}
		return AstVisibility.Public;
	}

	/**
	 * Types `read` without requiring access again: it reaches members that source named where they were already allowed (a known
	 * key path's fields, read where the path is used), or that belong to the declaration being typed (an enum abstract value's
	 * initializer, typed where a value is first used). Not for code the user wrote here.
	 */
	public static function allowed<T>(session:TypingSession, read:() -> T):T {
		var context = session.currentContext;
		context.privateAccessDepth++;
		try {
			var result = read();
			context.privateAccessDepth--;
			return result;
		} catch (error:Exception) {
			context.privateAccessDepth--;
			throw error;
		}
	}

	static function ownerMetadata(session:TypingSession, owner:String):Array<AstMetadata> {
		var classDecl = session.classDecls.header(owner);
		if (classDecl != null)
			return classDecl.metadata;
		var enumDecl = session.enumDecls.get(owner);
		if (enumDecl != null)
			return enumDecl.metadata;
		var abstractDecl = session.declarations.abstractDeclaration(owner);
		return abstractDecl != null && abstractDecl.metadata != null ? abstractDecl.metadata : [];
	}

	/**
	 * Whether the code being typed may reach a private member `member` of `owner`, by Haxe's rules: inside `@:privateAccess`; in
	 * `owner` or a subclass of it; named by `@:allow` on `owner` or on the member; or reaching `owner` (or the member) by `@:access`
	 * on its class or its method.
	 */
	public static function canAccess(session:TypingSession, owner:String, ownerMetadata:Array<AstMetadata>,
			member:String,
			memberMetadata:Null<Array<AstMetadata>>):Bool {
		if (session.currentContext.privateAccessDepth > 0)
			return true;
		var caller = session.currentContext.lexicalOwner;
		if (caller != null) {
			if (caller == owner)
				return true;
			var callerSymbol = session.currentContext.lexicalOwnerSymbol();
			var declaration = session.classDecls.headerById(callerSymbol);
			var current = declaration == null || declaration.base == null ? null : baseName(declaration.base);
			if (current != null) {
				var seen:Null<Map<String, Bool>> = null;
				while (current != null) {
					if (current == caller || (seen != null && seen.exists(current)))
						throw new InternalError('Cyclic class hierarchy while checking access from "$caller"');
					if (current == owner)
						return true;
					var nextDecl = session.classDecls.header(current);
					var next = nextDecl == null || nextDecl.base == null ? null : baseName(nextDecl.base);
					if (next == null)
						break;
					if (seen == null) {
						seen = [];
						seen.set(caller, true);
					}
					seen.set(current, true);
					current = next;
				}
			}
		}
		var functionName = session.currentContext.sourceFunctionName;
		if (caller != null) {
			if (grants(ownerMetadata, "allow", caller, functionName)
				|| (memberMetadata != null && grants(memberMetadata, "allow", caller, functionName))
				|| hasAccess(session, caller, session.currentContext.lexicalOwnerSymbol(), owner, member))
				return true;
		}
		return moduleFunctionHasAccess(session, functionName, owner, member);
	}

	/**
	 * A module-level function is granted access by its own `@:access`, as a method is by its. It belongs to no class, so the
	 * caller's class (the module's, when the module declares one) says nothing about it.
	 */
	static function moduleFunctionHasAccess(session:TypingSession, functionName:String, owner:String,
			member:String):Bool {
		if (!session.signatures.has(functionName))
			return false;
		session.readSignature(functionName);
		var declaration = session.signatures.entry(functionName);
		return declaration.metadata != null && grants(declaration.metadata, "access", owner, owner + "." + member);
	}

	static function hasAccess(session:TypingSession, caller:String, callerSymbol:SymbolId, owner:String,
			member:String):Bool {
		var declaration = session.classDecls.getById(callerSymbol);
		if (declaration == null)
			return false;
		if (grants(declaration.metadata, "access", owner, owner + "." + member))
			return true;
		for (method in declaration.methods) {
			var name = method.name.contains(".") ? method.name : caller + "." + method.name;
			if (name == session.currentContext.sourceFunctionName) {
				session.readSignature(name);
				if (method.metadata != null && grants(method.metadata, "access", owner, owner + "." + member))
					return true;
			}
		}
		return false;
	}

	static function grants(metadata:Array<AstMetadata>, kind:String, caller:String, functionName:String):Bool {
		caller = compiler.semantic.ModuleCanonicalizer.sourceSpelling(caller);
		functionName = compiler.semantic.ModuleCanonicalizer.sourceSpelling(functionName);
		for (entry in metadata)
			if (entry.name == kind)
				for (argument in entry.arguments) {
					var path = expressionPath(argument);
					if (path != null
						&& (caller == path || functionName == path || caller.startsWith(path + ".")))
						return true;
				}
		return false;
	}

	static function expressionPath(expression:AstExpression):Null<String>
		return switch expression {
			case Variable(name, _): name;
			case Member(object, name, _):
				var prefix = expressionPath(object);
				prefix == null ? null : prefix + "." + name;
			default: null;
		};

	static function baseName(type:AstType):Null<String>
		return switch type {
			case NamedType(name), AppliedType(name, _): name;
			default: null;
		};
}
