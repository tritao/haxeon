package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.UnresolvedNameKind;
import compiler.ffi.NativeLayout;
import compiler.runtime.BuiltinMethods;
import compiler.semantic.InterfaceFieldAccessors;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.types.DeclarationIndex;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.IntrinsicMembers;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.typing.calls.BuiltinMethodCalls;
import compiler.types.typing.calls.VoidArguments;

/**
 * Declaration-level validation for `ProgramTyper`: entry point, conformances, interfaces,
 * enums and per-case constants, value layouts, overloads, intrinsics, and native bindings.
 */
@:allow(compiler.types.typing)
class ProgramDeclarationValidator {
	static function validateEntryPoint(session:TypingSession, bodyTyper:BodyTyper, entryPoint:Null<String>,
			entrySpan:Null<SourceSpan>):Void {
		var main:Null<AstFunction> = entryPoint != null
			? session.signatures.get(entryPoint) : {var found = session.signatures.get("main");
		found != null ? found : session.signatures.get("Main.main");
		};
		if (main == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_CONFLICT,
				'Program must define executable entry point "${entryPoint == null ? "main" : entryPoint}"',
				entrySpan ?? session.declarations.fallbackSpan));
		var result = main.arguments.length == 0 ? bodyTyper.functionResultType(main, main.span) : TVoid,
			returnsIntOrVoid = switch result {
				case TInt, TVoid: true;
				default: false;
			};
		// An unannotated entry point whose body failed has no result type: its body's error is the one to report.
		var bodyFailed = AstFunctions.isInferred(main.result) && session.recoveredErrors.length > 0;
		if (main.arguments.length != 0 || (!returnsIntOrVoid && !bodyFailed))
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_CONFLICT,
				'Executable entry point "${entryPoint == null ? main.name : entryPoint}" must take no arguments and return Int or Void',
				main.span));
	}

	static function validateTypedEnumMemoryTypes(session:TypingSession, typedEnums:Array<TypedEnum>, partialKept:Bool,
			partialIndex:Null<ProgramTyperReuse.PartialKeptIndex>):Void {
		for (enumDecl in typedEnums)
			if (!partialKept || partialIndex == null || partialIndex.needsEnum(enumDecl.name, enumDecl.span))
				for (caseDecl in enumDecl.cases)
					for (parameter in caseDecl.params) {
						if (session.borrowedViews.mentionsView(parameter))
							compiler.types.analysis.BorrowedViews.fail(parameter,
								'is stored in enum case "${enumDecl.name}.${caseDecl.name}"', caseDecl.span);
						if (NativeLayout.containsNativeMemoryOnlyType(parameter))
							BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
								'C types and native records cannot be stored in a Haxe enum',
								caseDecl.span);
					}
	}

	static function validateTypedInterfaceMemoryTypes(programInterfaces:Array<AstInterface>,
			typedInterfaces:Array<TypedInterface>, partialKept:Bool, lazyPartial:Bool,
			partialIndex:Null<ProgramTyperReuse.PartialKeptIndex>):Void {
		var typedInterfaceByName:Null<SymbolMap<TypedInterface>> = null;
		if (lazyPartial) {
			var map = new SymbolMap<TypedInterface>();
			for (iface in typedInterfaces)
				map.set(SymbolTable.intern(iface.name), iface);
			typedInterfaceByName = map;
		}
		for (interfaceIndex in 0...programInterfaces.length) {
			var parsedIface = programInterfaces[interfaceIndex];
			if (partialKept && partialIndex != null
				&& !partialIndex.needsInterface(parsedIface.name, parsedIface.span))
				continue;
			var ifaceSym = typedInterfaceByName == null ? SymbolId.NONE : SymbolTable.known(parsedIface.name);
			var interfaceDecl = typedInterfaceByName != null
				? (ifaceSym.isNone() ? null : typedInterfaceByName.get(ifaceSym)) : typedInterfaces[interfaceIndex];
			if (interfaceDecl == null)
				continue;
			var parsedMethods = [for (method in parsedIface.methods) if (method.isDynamic != true) method];
			for (methodIndex in 0...interfaceDecl.methods.length) {
				var method = interfaceDecl.methods[methodIndex],
					parsedMethod = parsedMethods[methodIndex];
				for (argument in method.arguments)
					if (NativeLayout.containsNativeMemoryOnlyType(argument))
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
							'C types and native records cannot be passed by value in an interface',
							parsedMethod.span);
				if (NativeLayout.containsNativeMemoryOnlyType(method.result))
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'C types and native records cannot be returned by value in an interface',
						parsedMethod.span);
			}
		}
	}

	static function validateObservable(session:TypingSession, classDecl:AstClass, declaredType:CompilerType,
			classSemanticSubstitutions:Map<String, CompilerType>, isValue:Bool,
			isNativeValue:Bool):Void {
		if (!DeclaredConformance.has(session, declaredType, StdlibNames.OBSERVABLE))
			return;
		// Observable field access is generated after typing. Its per-object source is
		// therefore an implicit module dependency even when user code imports none of
		// the reactive runtime classes.
		session.runtimeDependencyTracker.record(classDecl.name + ".new", StdlibNames.OBSERVABLE_SOURCE);
		session.runtimeDependencyTracker.record(classDecl.name + ".new", StdlibNames.REACTIVE_RUNTIME);
		if (isValue || isNativeValue)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Observable conformance is only supported on classes with identity: "${classDecl.name}"',
				classDecl.span);
		if (classDecl.base != null) {
			var baseType = session.declarations.resolve(classDecl.base, classDecl.span, classSemanticSubstitutions);
			if (!DeclaredConformance.has(session, baseType, StdlibNames.OBSERVABLE))
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Observable class "${classDecl.name}" must extend an Observable base class',
					classDecl.span);
		}
		for (field in DiffIntrinsics.storedFields(classDecl))
			DeclaredConformance.requestObservableChange(session,
				session.declarations.types.fieldType(classDecl.name, field, classSemanticSubstitutions), field.span);
	}

	static function validateDeclaredConformance(session:TypingSession, classDecl:AstClass, declaredType:CompilerType,
			classSemanticSubstitutions:Map<String, CompilerType>):Void {
		if (!session.relations.isStruct(declaredType))
			return;
		if (DeclaredConformance.has(session, declaredType, StdlibNames.EQUATABLE)) {
			var hasEquals = false,
				hasHash = false,
				hasCompare = false,
				comparable = DeclaredConformance.has(session, declaredType, StdlibNames.COMPARABLE);
			for (method in classDecl.methods)
				if (method.name == "compare" && comparable) {
					hasCompare = true;
					validateCompareMethod(session, classDecl.name, comparable, method, declaredType,
						classSemanticSubstitutions);
				} else if (method.name == "equals") {
					hasEquals = true;
					if (method.isStatic
						|| method.arguments.length != 1
						|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span,
						classSemanticSubstitutions), declaredType)
						|| !TypeRelations.equals(session.declarations.types.resultType(method,
						classSemanticSubstitutions), TBool))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${classDecl.name}.equals" must have signature equals(other:${classDecl.name}):Bool',
							method.span);
				} else if (method.name == "hash"
					&& DeclaredConformance.has(session, declaredType, StdlibNames.HASHABLE)) {
					hasHash = true;
					if (method.isStatic
						|| method.arguments.length != 0
						|| !TypeRelations.equals(session.declarations.types.resultType(method,
						classSemanticSubstitutions), TInt))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${classDecl.name}.hash" must have signature hash():Int',
							method.span);
				}
			if (!hasEquals)
				for (entry in DiffIntrinsics.conformanceFields(session, declaredType)) {
					var field = entry.field, fieldType = entry.type;
					if (!DeclaredConformance.supportsEquality(session, fieldType))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Equatable for "${classDecl.name}": field "${field.name}" does not conform to Equatable',
							field.span);
				}
			if (comparable && !hasCompare) {
				if (hasEquals)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "${classDecl.name}" with a handwritten equals; provide compare(other:${classDecl.name}):Int',
						classDecl.span);
				for (entry in DiffIntrinsics.conformanceFields(session, declaredType))
					if (!DeclaredConformance.supportsCompare(session, entry.type))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Comparable for "${classDecl.name}": field "${entry.field.name}" does not conform to Comparable',
							entry.field.span);
			}
			if (DeclaredConformance.has(session, declaredType, StdlibNames.HASHABLE) && !hasHash) {
				if (hasEquals)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "${classDecl.name}" with a handwritten equals; provide hash():Int',
						classDecl.span);
				var hashFields = DiffIntrinsics.conformanceFields(session, declaredType);
				for (entry in hashFields) {
					var field = entry.field, fieldType = entry.type;
					if (!DeclaredConformance.supportsHash(session, fieldType))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Hashable for "${classDecl.name}": field "${field.name}" does not conform to Hashable',
							field.span);
				}
			}
		}
	}

	/** A written order: `compare(other:T):Int` on a type that declares `Comparable`. */
	static function validateCompareMethod(session:TypingSession, owner:String, comparable:Bool, method:AstFunction,
			type:CompilerType, substitutions:Map<String, CompilerType>):Void {
		if (!comparable)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE, 'Type "$owner" must declare Comparable to define compare',
				method.span);
		if (method.isStatic
			|| method.arguments.length != 1
			|| (method.typeParameters != null && method.typeParameters.length > 0)
			|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span, substitutions),
			type)
			|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions), TInt))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.compare" must have signature compare(other:$owner):Int', method.span);
	}

	static function validateEnumInterface(session:TypingSession, declaration:AstEnum, interfaceType:CompilerType,
			enumSubstitutions:Map<String, CompilerType>):Void {
		var interfaceName = switch interfaceType {
			case TInstance(NominalKind.Interface, name, _): name;
			default:
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Enum "${declaration.name}" must implement an interface', declaration.span);
				return;
		};
		var contract = session.interfaceDecls.getById(interfaceName.symbol);
		if (contract == null)
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedInterface, interfaceName.name,
				declaration.span));
		var interfaceSubstitutions = session.representation.nominalSubstitutions(interfaceType);
		for (base in contract.bases)
			validateEnumInterface(session, declaration, session.declarations.resolve(base, contract.span,
				interfaceSubstitutions), enumSubstitutions);
		for (method in contract.methods) {
			var implementation:Null<AstFunction> = null;
			if (declaration.methods != null)
				for (candidate in declaration.methods)
					if (candidate.name == method.name)
						implementation = candidate;
			if (implementation == null || implementation.isStatic)
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Enum "${declaration.name}" does not implement "$interfaceName.${method.name}"',
					declaration.span);
			else {
				var implTypeParams = implementation.typeParameters,
					hasImplTypeParams = if (implTypeParams != null) implTypeParams.length > 0 else false;
				if (hasImplTypeParams
					|| !meetsSignature(session, implementation, method, enumSubstitutions, interfaceSubstitutions))
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Method "${declaration.name}.${method.name}" does not match interface "$interfaceName"',
						implementation.span);
				failKeptBeyond(declaration.name, implementation, interfaceName.name, method);
			}
		}
	}

	/**
	 * Validates each enum's conformances, methods and constants. A program refreshed from one an earlier build typed
	 * (`SemanticProgram.replaceBodies`) validates only the enums it took again and those a selected function is a member of
	 * (`owners`): any other is the declaration validated then, and the declarations it reads are unchanged with it. `--check-reuse`
	 * (`check`) validates those too and requires them to pass.
	 */
	static function validateEnums(session:TypingSession, enums:Array<AstEnum>, replaced:Null<Map<String, Bool>>,
			owners:Map<String, Bool>, check:Bool):Void
		for (declaration in enums)
			if (replaced == null || replaced.exists(declaration.name) || owners.exists(declaration.name))
				validateEnumConformance(session, declaration);
			else if (check)
				try
					validateEnumConformance(session, declaration)
				catch (error:CompileError)
					throw new InternalError('--check-reuse: enum "${declaration.name}" is kept as validated, but fails: '
					+ error.diagnostics[0].message);

	/** Equality and hashing are properties of the enum type, not its chosen physical representation. */
	static function validateEnumConformance(session:TypingSession, declaration:AstEnum):Void {
		var substitutions:Map<String, CompilerType> = [];
		for (parameter in declaration.typeParameters)
			substitutions.set(parameter, TTypeParameter(DeclarationId.of(declaration.name), parameter));
		if (declaration.conformances != null)
			for (conformance in declaration.conformances) {
				var resolved = session.declarations.resolve(conformance, declaration.span, substitutions);
				DeclaredConformance.rejectReference(session, "Enum", declaration.name, resolved, declaration.span);
				validateEnumInterface(session, declaration, resolved, substitutions);
			}
		var type:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(declaration.name),
			[for (parameter in declaration.typeParameters) substitutions.get(parameter)
			?? TTypeParameter(DeclarationId.of(declaration.name), parameter)]),
			equatable = DeclaredConformance.has(session, type, StdlibNames.EQUATABLE),
			hashable = DeclaredConformance.has(session, type, StdlibNames.HASHABLE),
			comparable = DeclaredConformance.has(session, type, StdlibNames.COMPARABLE),
			hasEquals = false,
			hasHash = false,
			hasCompare = false;
		var hasPayload = false;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				hasPayload = true;
		validateEnumConstants(session, declaration, substitutions);
		var seenMethods = new SymbolMap<Bool>();
		if (declaration.methods != null)
			for (method in declaration.methods) {
				var methodSym = SymbolTable.intern(method.name);
				if (seenMethods.exists(methodSym))
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Duplicate method "${declaration.name}.${method.name}"', method.span);
				seenMethods.set(methodSym, true);
				if (!hasPayload && (method.name == "equals" || method.name == "hash"))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Nullary enum "${declaration.name}" uses tag equality and cannot override equals or hash',
						method.span);
				for (constructor in declaration.cases)
					if (constructor.name == method.name)
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Enum "${declaration.name}" declares both a case and a method named "${method.name}"',
							method.span);
				if (method.name == "compare" && comparable) {
					hasCompare = true;
					validateCompareMethod(session, declaration.name, comparable, method, type, substitutions);
					continue;
				}
				if (method.name != "equals" && method.name != "hash")
					continue;
				if (method.name == "equals") {
					hasEquals = true;
					if (!equatable)
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Enum "${declaration.name}" must declare Equatable to define equals',
							method.span);
					if (method.isStatic
						|| method.arguments.length != 1
						|| (method.typeParameters != null && method.typeParameters.length > 0)
						|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span,
						substitutions), type)
						|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions),
						TBool))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${declaration.name}.equals" must have signature equals(other:${declaration.name}):Bool',
							method.span);
				} else {
					hasHash = true;
					if (!hashable)
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Enum "${declaration.name}" must declare Hashable to define hash', method.span);
					if (method.isStatic
						|| method.arguments.length != 0
						|| (method.typeParameters != null && method.typeParameters.length > 0)
						|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions),
						TInt))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${declaration.name}.hash" must have signature hash():Int',
							method.span);
				}
			}
		if (hashable && hasEquals && !hasHash)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Cannot synthesize Hashable for "${declaration.name}" with a handwritten equals; provide hash():Int',
				declaration.span);
		if (comparable && hasEquals && !hasCompare)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Cannot synthesize Comparable for "${declaration.name}" with a handwritten equals; provide compare(other:${declaration.name}):Int',
				declaration.span);
		if (!equatable)
			return;
		for (constructor in declaration.cases)
			for (parameter in constructor.params) {
				var fieldType = session.representation.enumParameterType(declaration.typeParameters, parameter, type),
					field = parameter.name == null ? "payload" : parameter.name;
				if (!hasEquals && !DeclaredConformance.supportsEquality(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Equatable for "${declaration.name}": ${constructor.name}.$field does not conform to Equatable',
						parameter.span);
				if (hashable && !hasHash && !DeclaredConformance.supportsHash(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "${declaration.name}": ${constructor.name}.$field does not conform to Hashable',
						parameter.span);
				if (comparable && !hasCompare && !VoidArguments.isVoid(fieldType)
					&& !DeclaredConformance.supportsCompare(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "${declaration.name}": ${constructor.name}.$field does not conform to Comparable',
						parameter.span);
			}
	}

	/**
	 * An enum's per-case constants (docs/design/ENUM_MEMBERS.md): each has a name of its own and a constant type, and each case
	 * gives each a compile-time constant once, unless the constant has a default.
	 */
	static function validateEnumConstants(session:TypingSession, declaration:AstEnum,
			substitutions:Map<String, CompilerType>):Void {
		var constants = declaration.constants ?? [], owner = declaration.name, declared = new SymbolMap<CompilerType>();
		var statics = session.classDecls.get(compiler.semantic.TypeStatics.storageName(owner));
		for (constant in constants) {
			var constSym = SymbolTable.intern(constant.name);
			if (declared.exists(constSym))
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Duplicate per-case constant "$owner.${constant.name}"',
					constant.span);
			for (constructor in declaration.cases)
				if (constructor.name == constant.name)
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Enum "$owner" declares both a case and a per-case constant named "${constant.name}"',
						constant.span);
			for (method in declaration.methods ?? [])
				if (method.name == constant.name)
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Enum "$owner" declares both a method and a per-case constant named "${constant.name}"',
						constant.span);
			if (statics != null)
				for (field in statics.fields)
					if (field.name == constant.name)
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Enum "$owner" declares both a static and a per-case constant named "${constant.name}"',
							constant.span);
			var type = session.declarations.resolve(constant.type, constant.span, substitutions);
			if (!constantType(session, type))
				BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Per-case constant "$owner.${constant.name}" must be Int, Float, Bool, String, an enum without payloads, or Null of one',
					constant.span);
			declared.set(constSym, type);
			if (constant.defaultValue != null)
				requireConstantValue(session, owner, constant.name, constant.defaultValue, type);
		}
		for (constructor in declaration.cases) {
			var given = new SymbolMap<Bool>();
			for (value in constructor.constants ?? []) {
				var valueSym = SymbolTable.known(value.name),
					type = valueSym.isNone() ? null : declared.get(valueSym);
				if (type == null)
					BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
						'Enum "$owner" declares no per-case constant "${value.name}"', value.span);
				else {
					if (given.exists(valueSym))
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Case "$owner.${constructor.name}" sets "${value.name}" twice', value.span);
					given.set(valueSym, true);
					requireConstantValue(session, owner, value.name, value.value, type);
				}
			}
			for (constant in constants) {
				var constSym = SymbolTable.known(constant.name);
				if (constant.defaultValue == null && (constSym.isNone() || !given.exists(constSym)))
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Case "$owner.${constructor.name}" must set per-case constant "${constant.name}"',
						constructor.span);
			}
		}
	}

	/** Whether a per-case constant may have `type`: a value that is the same for every use of the case. */
	static function constantType(session:TypingSession, type:CompilerType):Bool {
		return switch type {
			case TInt, TFloat, TBool, TString: true;
			case TNullable(element): constantType(session, element);
			case TInstance(NominalKind.Enum, name, _):
				var enumDecl = session.enumDecls.getById(name.symbol);
				enumDecl != null && !Lambda.exists(enumDecl.cases, constructor -> constructor.params.length > 0);
			default: false;
		};
	}

	/**
	 * Requires that `value` is a compile-time constant of `type`: a literal, null for a nullable constant, a case of the enum
	 * it holds, or an operator over constants. Its type is checked where the getter types it.
	 */
	static function requireConstantValue(session:TypingSession, owner:String, constant:String,
			value:compiler.syntax.Ast.AstExpression, type:CompilerType):Void {
		var nullable = type.match(TNullable(_)),
			element = switch type {
				case TNullable(inner): inner;
				default: type;
			};
		var span = compiler.syntax.Parser.expressionSpan(value);
		if (!constantExpression(session, value, element, nullable))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Per-case constant "$owner.$constant" needs a compile-time constant value', span);
		// The value's type, said of the constant rather than of the getter that returns it.
		var given = constantValueType(value);
		if (given != null && !TypeRelations.equals(given, element) && !(given.match(TInt) && element.match(TFloat))
			&& !(given.match(TNull) && nullable))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Per-case constant "$owner.$constant" is ${compiler.semantic.SemanticSignature.display(element)}, not '
				+ compiler.semantic.SemanticSignature.display(given), span);
	}

	/** The type of a constant value, or null for a case of an enum (checked by `constantExpression`). */
	static function constantValueType(value:compiler.syntax.Ast.AstExpression):Null<CompilerType> {
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case FloatLiteral(_, _): TFloat;
			case StringLiteral(_, _): TString;
			case BoolLiteral(_, _): TBool;
			case NullLiteral(_): TNull;
			case Not(_, _), And(_, _, _), Or(_, _, _): TBool;
			case Negate(inner, _): constantValueType(inner);
			case Add(left, right, _):
				var l = constantValueType(left), r = constantValueType(right);
				(l != null && l.match(TString)) || (r != null && r.match(TString)) ? TString : numeric(l, r);
			case Sub(left, right, _), Mul(left, right, _), Mod(left, right, _):
				numeric(constantValueType(left), constantValueType(right));
			case Div(_, _, _): TFloat;
			case BitAnd(_, _, _), BitOr(_, _, _), BitXor(_, _, _), ShiftLeft(_, _, _), ShiftRight(_, _, _),
				UnsignedShiftRight(_, _, _): TInt;
			default: null;
		};
	}

	static function numeric(left:Null<CompilerType>, right:Null<CompilerType>):Null<CompilerType>
		return (left != null && left.match(TFloat)) || (right != null && right.match(TFloat)) ? TFloat : left;

	static function constantExpression(session:TypingSession, value:compiler.syntax.Ast.AstExpression,
			type:CompilerType, nullable:Bool):Bool {
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), FloatLiteral(_, _), StringLiteral(_, _),
				BoolLiteral(_, _): true;
			case NullLiteral(_): nullable;
			case Negate(inner, _), Not(inner, _): constantExpression(session, inner, type, false);
			case Add(left, right, _), Sub(left, right, _), Mul(left, right, _), Div(left, right, _),
				Mod(left, right, _),
				BitAnd(left, right, _), BitOr(left, right, _), BitXor(left, right, _), ShiftLeft(left, right, _),
				ShiftRight(left, right, _), UnsignedShiftRight(left, right, _), And(left, right, _), Or(left, right, _):
				constantExpression(session, left, type, false) && constantExpression(session, right, type, false);
			case Variable(name, _):
				switch type {
					case TInstance(NominalKind.Enum, enumName, _):
						var caseName = name.indexOf(".") < 0 ? name : name.substr(name.lastIndexOf(".") + 1),
							enumDecl = session.enumDecls.getById(enumName.symbol);
						enumDecl != null && Lambda.exists(enumDecl.cases, constructor -> constructor.name == caseName);
					default: false;
				}
			case Member(Variable(prefix, span), name, _):
				constantExpression(session, Variable(prefix + "." + name, span), type, false);
			default: false;
		};
	}

	/** How many values may hold each other in place: a generic struct that holds ever larger instances of others never ends. */
	static inline final MAX_VALUE_DEPTH = 64;

	/**
	 * Fails when a value of `declaration` would hold itself in place. A nullable value still contains its payload inline, so it
	 * cannot break a by-value cycle; neither can a type argument, which a generic struct holds in place where its field is of that
	 * type parameter. `instance` is `declaration`'s type where a field names it, null for the declaration itself, in its own type
	 * parameters. `visiting` holds the instances around it.
	 */
	static function validateFiniteValueLayout(session:TypingSession, declaration:AstClass, visiting:Array<String>,
			complete:SymbolMap<Bool>, ?instance:CompilerType):Void {
		var own = BodyTyper.declarationTypeSubstitutions(declaration.name, declaration.typeParameters);
		switch instance {
			case TInstance(_, _, arguments) if (arguments.length == declaration.typeParameters.length):
				own = [for (index in 0...arguments.length) declaration.typeParameters[index] => arguments[index]];
			default:
		}
		var shown = instance == null || declaration.typeParameters.length == 0 ? declaration.name
			: SemanticSignature.display(instance),
			cycle = visiting.indexOf(shown);
		// The declaration itself is named as its fields name it.
		if (cycle < 0 && visiting.length > 0 && visiting[0] == declaration.name && isOwnInstance(declaration, instance))
			cycle = 0;
		if (cycle >= 0)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Value layout contains a by-value cycle: ${visiting.slice(cycle).concat([shown]).join(" -> ")}',
				declaration.span);
		if (visiting.length >= MAX_VALUE_DEPTH)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Value layout contains a by-value cycle: ${visiting.slice(0, 4).join(" -> ")} -> ...',
				declaration.span);
		var declSym = SymbolTable.intern(shown);
		if (complete.exists(declSym))
			return;
		var path = visiting.concat([shown]);
		for (field in declaration.fields) {
			if (field.isStatic || !DiffIntrinsics.hasStoredField(field))
				continue;
			var type = session.declarations.types.fieldType(declaration.name, field, own);
			validateFiniteValueField(session, type, path, complete);
		}
		complete.set(declSym, true);
	}

	/** Whether `instance` is the generic `declaration` in its own type parameters. */
	static function isOwnInstance(declaration:AstClass, instance:Null<CompilerType>):Bool
		return switch instance {
			case TInstance(_, _, arguments):
				var own = declaration.typeParameters.length > 0
					&& arguments.length == declaration.typeParameters.length;
				for (index in 0...arguments.length)
					switch arguments[index] {
						case TTypeParameter(owner, name) if (owner.name == declaration.name
							&& name == declaration.typeParameters[index]):
						default: own = false;
					}
				own;
			default: false;
		};

	static function validateFiniteValueField(session:TypingSession, type:CompilerType, visiting:Array<String>,
			complete:SymbolMap<Bool>):Void {
		switch type {
			case TNullable(element):
				validateFiniteValueField(session, element, visiting, complete);
			case TAbstract(_, _, representation):
				validateFiniteValueField(session, representation, visiting, complete);
			case TInstance(NominalKind.Class, name, _) if (session.relations.isValueClass(type)):
				var nested = session.declarations.classes.getById(name.symbol);
				if (nested != null)
					validateFiniteValueLayout(session, nested, visiting, complete, type);
			default:
		}
	}

	static function hasMetadata(metadata:Array<AstMetadata>, name:String):Bool {
		for (entry in metadata)
			if (entry.name == name)
				return true;
		return false;
	}

	static function validateStructPropertyMetadata(classDecl:AstClass, isValue:Bool, isNativeValue:Bool):Void {
		for (metadata in classDecl.metadata)
			if (metadata.name == "flat" || metadata.name == "portable") {
				if (metadata.arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:${metadata.name} does not accept arguments',
						metadata.span);
				if (!isValue && !isNativeValue)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'@:${metadata.name} may only assert a value struct layout', metadata.span);
			}
	}

	static function validateRepresentationMetadata(metadata:Array<AstMetadata>, isValue:Bool):Bool {
		var hasRepresentation = false;
		for (entry in metadata)
			if (entry.name == "repr") {
				if (hasRepresentation)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Duplicate @:repr metadata', entry.span);
				hasRepresentation = true;
				if (entry.arguments.length != 1)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
						entry.span);
				var representation:Null<String> = null;
				switch entry.arguments[0] {
					case StringLiteral(value, _):
						representation = value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
							entry.span);
				}
				if (representation == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
						entry.span);
				if (representation != "C")
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Unsupported native representation "$representation"', entry.span);
				if (!isValue)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr("C") requires @:value', entry.span);
			}
		return hasRepresentation;
	}

	static function validateInterfaceImplementation(session:TypingSession, bodyTyper:BodyTyper, classDecl:AstClass,
			interfaceInstance:CompilerType, classSubstitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		var interfaceName = switch interfaceInstance {
			case TInstance(Interface, name, _): name;
			default:
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Implemented type must be an interface", span);
				return;
		};
		// Every enum value is an `EnumValue` without declaring it, and nothing else is: an object that declared it would pass a
		// test for one.
		if (interfaceName == DeclarationId.ENUM_VALUE)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Class "${classDecl.name}" cannot implement EnumValue: only an enum value is one', span);
		if (StructProperties.isConstraintType(interfaceInstance)) {
			var property = interfaceName == DeclarationId.FLAT ? "Flat" : "Portable",
				actual = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), []);
			if (!session.relations.satisfiesConstraint(actual, interfaceInstance)) {
				var detail = session.relations.constraintFailure(actual, interfaceInstance);
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Struct "${classDecl.name}" does not satisfy $property: $detail', span);
			}
			return;
		}
		if (!session.interfaceDecls.existsById(interfaceName.symbol))
			return;
		var interfaceDecl = session.interfaceDecls.getById(interfaceName.symbol),
			interfaceSubstitutions = session.representation.nominalSubstitutions(interfaceInstance);
		for (baseType in interfaceDecl.bases) {
			var baseInstance = session.declarations.resolve(baseType, interfaceDecl.span, interfaceSubstitutions),
				base = BodyTyper.inheritanceName(baseType);
			if (!session.interfaceDecls.exists(base) && !StructProperties.isConstraintType(baseInstance))
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedInterface, base, span));
			validateInterfaceImplementation(session, bodyTyper, classDecl, baseInstance, classSubstitutions, span);
		}
		InterfaceProperties.validateImplementation(session, bodyTyper, classDecl, interfaceDecl,
			interfaceSubstitutions);
		for (method in interfaceDecl.methods) {
			// The accessors its variables and properties imply: the class's hidden ones are made to match
			// (`InterfaceFieldAccessors`), and a `get` or `set` side's, which the variable's check found, is checked in Haxe's words.
			var implied = AstFunctions.hasMetadata(method, InterfaceFieldAccessors.GENERATED);
			if (implied && InterfaceFieldAccessors.isHiddenAccessor(method.name))
				continue;
			var implementation = bodyTyper.findMethod(classDecl.name, method.name);
			if (method.isDynamic == true && (implementation == null || implementation.isStatic)) {
				var variable = MemberAccess.classField(session, classDecl.name, method.name, false);
				if (variable != null)
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Field ${method.name} has different property access than in $interfaceName (${InterfaceProperties.kindOf(variable.field)} should be dynamic method)',
						InterfaceProperties.nameSpan(variable.field.span, method.name));
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Field ${method.name} needed by $interfaceName is missing',
					InterfaceProperties.classNameSpan(classDecl));
			}
			if (implementation == null || implementation.isStatic)
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'${classDecl.isStruct == true ? "Struct" : "Class"} "${classDecl.name}" does not implement "$interfaceName.${method.name}"',
					span);
			else {
				var implementationName = implementation.owner + "." + method.name,
					implementationMethod = session.signatures.get(implementationName);
				// An intrinsic instance method (`Span.get`) has no body for an interface's slot to call.
				if (implementationMethod != null
					&& IntrinsicMembers.isMember(implementationName, implementationMethod))
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'"$implementationName" cannot implement "$interfaceName.${method.name}": the compiler expands each call of it, so it has no body to call',
						span);
				if (implementationMethod != null) {
					var isDynamic = DynamicMethods.isDynamic(session, implementationMethod, implementation.owner),
						expectsDynamic = method.isDynamic == true;
					if (expectsDynamic && !MemberAccess.isPublicMethod(session, implementation.owner, method.name))
						BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Field ${method.name} should be public as requested by $interfaceName',
							InterfaceProperties.methodNameSpan(implementationMethod));
					if (isDynamic != expectsDynamic) {
						var actualKind = isDynamic ? "dynamic method" : "method",
							expectedKind = expectsDynamic ? "dynamic method" : "method";
						BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Field ${method.name} has different property access than in $interfaceName ($actualKind should be $expectedKind)',
							InterfaceProperties.methodNameSpan(implementationMethod));
					}
				}
				// An inherited implementation's signature is in its own class's parameters, bound by how this class extends it.
				var implementationSubstitutions = classSubstitutions;
				if (implementation.owner != classDecl.name) {
					var instance = TInstance(Class, DeclarationId.of(classDecl.name),
						[for (parameter in classDecl.typeParameters) {
							var substituted = classSubstitutions.get(parameter);
							if (substituted == null)
								throw new InternalError('Missing class type parameter "$parameter"');
							substituted;
						}]),
							projected = session.declarations.inheritance.project(instance, implementation.owner);
					if (projected != null)
						implementationSubstitutions = session.representation.nominalSubstitutions(projected);
				}
				if (implementationMethod == null
					|| !meetsSignature(session, implementationMethod, method, implementationSubstitutions,
					interfaceSubstitutions)) {
					if ((implied || method.isDynamic == true) && implementationMethod != null)
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Field ${method.name} has different type than in $interfaceName',
							InterfaceProperties.methodNameSpan(implementationMethod));
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Method "${classDecl.name}.${method.name}" does not match interface "$interfaceName"',
						span);
				}
				if (implementationMethod != null)
					failKeptBeyond(classDecl.name, implementationMethod, interfaceName.name, method);
			}
		}
	}

	/**
	 * Fails when `implementation` keeps an argument (`@:escaping`) that `interfaceName`'s `method` does not let it keep, or
	 * does not borrow one that `method` borrows only for the call (`@:scoped`).
	 */
	static function failKeptBeyond(owner:String, implementation:AstFunction, interfaceName:String,
			method:AstFunction):Void {
		var kept = DeclarationIndex.keptBeyond(implementation, method);
		if (kept != null)
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.${method.name}" may keep its argument "$kept" (@:escaping), which interface "$interfaceName" does not let it keep',
				implementation.span);
		var unscoped = DeclarationIndex.unscopedBeyond(implementation, method);
		if (unscoped != null)
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.${method.name}" may keep its argument "$unscoped", which interface "$interfaceName" borrows only for the call (@:scoped)',
				implementation.span);
	}

	/**
	 * Whether `left`, a method that implements `right`, meets its signature: the same types and optional flags, except that a
	 * function type may differ in its escape marks as far as `TypeRelations.standsInSignature` lets it.
	 */
	static function meetsSignature(session:TypingSession, left:AstFunction, right:AstFunction,
			?leftSubstitutions:Map<String, CompilerType>,
			?rightSubstitutions:Map<String, CompilerType>):Bool {
		if (right.isDynamic == true) {
			var leftParameters = BodyTyper.functionTypeParameters(left),
				rightParameters = BodyTyper.functionTypeParameters(right);
			if (leftParameters.length != rightParameters.length)
				return false;
			if (leftParameters.length > 0) {
				var nextLeft:Map<String, CompilerType> = leftSubstitutions == null
					? [] : [for (name => type in leftSubstitutions) name => type];
				var nextRight:Map<String, CompilerType> = rightSubstitutions == null
					? [] : [for (name => type in rightSubstitutions) name => type];
				for (index in 0...leftParameters.length) {
					var parameter = TTypeParameter(DeclarationId.of(right.name), rightParameters[index]);
					nextLeft.set(leftParameters[index], parameter);
					nextRight.set(rightParameters[index], parameter);
				}
				leftSubstitutions = nextLeft;
				rightSubstitutions = nextRight;
			}
		}
		if (left.arguments.length != right.arguments.length
			|| !TypeRelations.standsInSignature(session.declarations.types.resultType(left, leftSubstitutions),
			session.declarations.types.resultType(right, rightSubstitutions)))
			return false;
		// Haxe compares the optional flags too (`Not_matching_optional`), and `?x:Int` is `Null<Int>`.
		var leftArguments = session.declarations.types.argumentTypes(left, leftSubstitutions),
			rightArguments = session.declarations.types.argumentTypes(right, rightSubstitutions);
		for (i in 0...left.arguments.length)
			if (AstPredicates.isOptionalArgument(left.arguments[i])
				!= AstPredicates.isOptionalArgument(right.arguments[i])
				|| !TypeRelations.standsInSignature(DeclarationIndex.comparedArgumentType(rightArguments[i],
				session.relations), DeclarationIndex.comparedArgumentType(leftArguments[i], session.relations)))
				return false;
		return true;
	}

	/**
	 * Whether `method` is an intrinsic the standard library declares (`BuiltinMethodCalls.expandsEachCall`): an `extern` without a
	 * body or a native binding. The compiler expands a call by the function's qualified name, so no other declaration can be
	 * one. A built-in type's method declared `extern` must be one the compiler implements: it has no other implementation.
	 */
	static function isIntrinsic(classDecl:AstClass, method:AstFunction):Bool {
		var name = classDecl.name + "." + method.name;
		if (AstFunctions.hasMetadata(method, "hlNative") || AstFunctions.hasMetadata(method, "cNative"))
			return false;
		if (!BuiltinMethodCalls.expandsEachCall(name)) {
			if (BuiltinMethods.declares(classDecl.name))
				BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					'Built-in method "$name" is declared extern, but the compiler does not implement it', method.span);
			return false;
		}
		if (!method.body.isEmpty())
			BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				'Intrinsic "$name" cannot have a body: the compiler expands each call', method.span);
		return true;
	}

	/**
	 * `@:overload(function(arguments) {})` gives a built-in method another parameter list, which a call takes when its argument
	 * count fits (`BuiltinMethodCalls.declaredBuiltinCallId`): it shares the method's type parameters and result, so its arguments are
	 * written with their types and its body is empty. Only a built-in method the compiler implements has one, as only its
	 * calls choose between forms (ADR 0030).
	 */
	static function checkOverloads(method:AstFunction, owner:Null<AstClass>):Void {
		var metadata = method.metadata;
		if (metadata == null)
			return;
		for (entry in metadata)
			if (entry.name == "overload") {
				if (owner == null
					|| method.isExtern != true
					|| !BuiltinMethodCalls.implementsBuiltinMethod(owner.name + "." + method.name))
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:overload is only for a built-in method the compiler implements', entry.span);
				var form = entry.arguments.length == 1 ? switch entry.arguments[0] {
					case Lambda(arguments, statements, _, _, _, _, generic):
						statements.length == 0 && generic == null
							&& [for (argument in arguments) if (AstFunctions.isInferred(argument.type)) argument].length
							== 0;
					default: false;
				} : false;
				if (!form)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:overload takes one function(arguments) {} whose arguments are written with their types',
						entry.span);
			}
	}

	/**
	 * Each intrinsic `classDecl` declares is an `extern` without a body: the compiler expands its calls, so a body would
	 * never run. (That the standard library declares every intrinsic, `StdlibNamesMain` checks.)
	 */
	static function requireIntrinsics(classDecl:AstClass):Void {
		var members = StdlibNames.intrinsicsOf(classDecl.name);
		if (members.length > 0)
			for (method in classDecl.methods)
				if (method.isExtern != true && members.indexOf(method.name) >= 0)
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'Intrinsic "${classDecl.name}.${method.name}" must be declared extern, without a body: the compiler expands each call',
						method.span);
	}

	static function rejectNativeBinding(fn:AstFunction, name:String):Void {
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == "cNative")
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'@:${entry.name} binds only an extern function; "$name" has a body, which would run instead',
						entry.span);
				else if (entry.name == "nonBlocking")
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'@:nonBlocking describes only a @:cNative extern function; "$name" has a body', entry.span);
	}
}
