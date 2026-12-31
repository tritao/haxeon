package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ffi.NativeLayout;
import compiler.semantic.UnitKind;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstFunctions;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedTypeMap;
import compiler.types.analysis.AbstractConstructorNormalizer;
import compiler.types.analysis.Scope;
import compiler.types.typing.ProgramTyper.ReachedBodies;
import compiler.types.typing.ProgramTyper.SelectedDefault;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;
import compiler.types.typing.calls.DefaultArguments;

/**
 * Function, method, abstract, enum, interface-default, native-bound, and field-initializer
 * body typing, check-only bodies, reached-body demand typing, and constructor initializer
 * synthesis for `ProgramTyper`.
 */
@:allow(compiler.types.typing)
class ProgramBodyTyping {
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_CELLS:Map<TypedLocal, String> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_CAPTURES:Map<String, String> = [];

	/** The indices `0...count` in the order units are typed: declaration order, or reversed. */
	static function typingOrder(typer:ProgramTyper, count:Int):Array<Int> {
		var order = [for (index in 0...count) index];
		if (typer.reverseTypingOrder)
			order.reverse();
		return order;
	}

	/** The label of `field`'s initializer in an error that its value does not fit the field. */
	static function initializerLabel(classDecl:AstClass, field:AstField):String
		return field.isStatic
			? 'static field "${classDecl.name}.${field.name}"' : 'field "${classDecl.name}.${field.name}"';

	static function typeFieldInitializer(typer:ProgramTyper, classDecl:AstClass, field:AstField,
			type:Null<CompilerType>,
			provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<Diagnostic>,
				type:CompilerType
			} {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			substitutions = session.representation.erasedNominalSubstitutions(classDecl.name);
		if (!field.isStatic && classDecl.typeParameters.length > 0) {
			var typed = elaboratedInitializer(typer, classDecl, field, UnitKind.initializer(classDecl.name, field.name),
				substitutions, type == null ? null : session.declarations.types.fieldType(classDecl.name, field,
				BodyTyper.declarationTypeSubstitutions(classDecl.name, classDecl.typeParameters)), provisional);
			// An annotated field's type is the one the class gives it; an unannotated one's is its initializer's, in the
			// class's own parameters, as Haxe types it.
			return {initializer: typed.initializer, warnings: typed.warnings, type: type == null ? typed.type : type};
		}
		var context = bodyTyper.enterBody(UnitKind.initializer(classDecl.name, field.name), substitutions,
			classDecl.name),
			scope = new Scope();
		context.memberInitializer = !field.isStatic;
		if (field.initializer == null)
			throw new InternalError('Field "${classDecl.name}.${field.name}" has no initializer');
		if (!field.isStatic)
			scope.defineReceiver(session.representation.receiverType(classDecl.name, substitutions), field.span);
		var initializer = type == null ? bodyTyper.typeInferredFieldInitializer(field, scope, classDecl.name,
			provisional) : bodyTyper.typeFieldInitializer(field, scope, type, initializerLabel(classDecl, field));
		bodyTyper.leaveBody(context);
		return {
			initializer: initializer,
			warnings: context.warnings,
			type: type == null ? TypedBody.initializerType(initializer) : type
		};
	}

	/**
	 * The initializer of instance field `field` of generic class `classDecl`, unit `unit`, made into the code of `representation`:
	 * typed with the class's type parameters as themselves, as its methods are, then elaborated (ADR 0032). `type` is the field's
	 * type in those parameters, null for an unannotated field, whose type is then the initializer's. A structure that mentions a
	 * type parameter cannot be inferred so: the field needs an annotation.
	 */
	static function elaboratedInitializer(typer:ProgramTyper, classDecl:AstClass, field:AstField, unit:String,
			representation:Map<String, CompilerType>, type:Null<CompilerType>, provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<Diagnostic>,
				type:CompilerType
			} {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		if (field.initializer == null)
			throw new InternalError('Field "${classDecl.name}.${field.name}" has no initializer');
		var own = BodyTyper.declarationTypeSubstitutions(classDecl.name, classDecl.typeParameters),
			elaboration = new GenericElaboration([classDecl.name], representation, bodyTyper),
			mark = session.closureConversion.mark(),
			usesMark = session.output.parameterUseCount(),
			context = bodyTyper.enterBody(unit, own, classDecl.name),
			scope = new Scope();
		context.memberInitializer = true;
		scope.defineReceiver(session.representation.receiverType(classDecl.name, own), field.span);
		var initializer = type == null ? bodyTyper.typeInferredFieldInitializer(field, scope, classDecl.name,
			provisional) : bodyTyper.typeFieldInitializer(field, scope, type, initializerLabel(classDecl, field)),
			initType = TypedBody.initializerType(initializer);
		if (type == null && structureMentionsParameter(session, initType))
			BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Cannot infer the type of field "${classDecl.name}.${field.name}" in generic class "${classDecl.name}" from its initializer; annotate it',
				field.span);
		var elaborated = elaboration.mapTypedBody(initializer);
		session.closureConversion.mapTypesSince(mark, elaboration);
		session.elaborateParameterUses(usesMark, elaboration.type);
		bodyTyper.leaveBody(context);
		return {initializer: elaborated, warnings: context.warnings, type: initType};
	}

	/** Whether `type` has a structure that mentions a type parameter, which `DeclarationTypeTable.substitute` does not reach. */
	static function structureMentionsParameter(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TNullable(element), TArray(element), TIterator(element): structureMentionsParameter(session, element);
			case TMap(key, value), TKeyPath(key, value, _):
				structureMentionsParameter(session, key) || structureMentionsParameter(session, value);
			case TFunction(arguments, result, _):
				structureMentionsParameter(session, result)
					|| arguments.any(arg -> structureMentionsParameter(session, arg));
			case TInstance(_, _, arguments):
				arguments.any(arg -> structureMentionsParameter(session, arg));
			case TAbstract(_, arguments, representation):
				arguments.any(arg -> structureMentionsParameter(session, arg))
					|| structureMentionsParameter(session, representation);
			case TAnonymous(_, _): session.representation.containsTypeParameter(type, []);
			default: false;
		};

	static function inlineFieldType(bodyTyper:BodyTyper, classDecl:AstClass, field:AstField):CompilerType {
		var resolved = bodyTyper.resolveInlineConstant(classDecl.name, field.name, field.span);
		if (resolved == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Unable to resolve inline constant "${classDecl.name}.${field.name}"', field.span));
		return resolved.value.type;
	}

	/**
	 * Whether `method` of declared class `classDecl` is typed in its own slot of `typeClassMethods`, with its signature as it is: not
	 * when the class or the method is generic (the slot's body is typed erased, or per specialization) or the class is extern.
	 */
	static function hasOwnSlot(typer:ProgramTyper, classDecl:AstClass, method:AstFunction):Bool
		return classDecl.isExtern != true
			&& typer.externTyper.nativeLibrary(classDecl.name, classDecl.metadata) == null
			&& classDecl.typeParameters.length == 0
			&& !BodyTyper.isGeneric(method);

	static function typeInferredFunction(typer:ProgramTyper, fn:AstFunction, key:String,
			inference:DeclarationTypeTable.FunctionInference):DeclarationTypeTable.InferredFunction {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		var declared = session.signatures.get(key);
		if (declared != null)
			fn = declared;
		var selected = typer.selectedBodies == null || typer.selectedBodies.exists(key),
			info = session.methodInfoOf(key);
		if (info == null) {
			if (selected && fn.isExtern != true && !BodyTyper.isGeneric(fn))
				return {
					typed: bodyTyper.typeFunction(fn, null, false, null, null, null, null, null, inference),
					kept: true
				};
			return signatureOnly(session, key,
				() -> bodyTyper.typeFunction(fn, null, false, BodyTyper.ownSubstitutions(key, [], key, fn), null,
				null, null, null, inference));
		}
		// Finding the owner is no read of its members: only `fn` is typed, and the body records what it names.
		var owner = info.owner, classDecl = session.classDecls.header(owner);
		if (classDecl != null) {
			if (selected && hasOwnSlot(typer, classDecl, fn))
				return {
					typed: bodyTyper.typeFunction(fn, owner, fn.isStatic,
						session.representation.erasedNominalSubstitutions(owner), null, null, null, null, inference),
					kept: true
				};
			return signatureOnly(session, key, () -> bodyTyper.typeFunction(fn, owner, fn.isStatic,
				BodyTyper.ownSubstitutions(owner, classDecl.typeParameters, key, fn), null, null, null, null,
				inference));
		}
		var abstractDecl = session.declarations.abstracts.header(owner);
		if (abstractDecl == null)
			throw new InternalError('Unannotated function "$key" has no declaration the typer can type');
		var isConstructor = fn.name == "new";
		if (selected && abstractDecl.isExtern != true && fn.isStatic && !isConstructor && !BodyTyper.isGeneric(fn))
			return {
				typed: bodyTyper.typeFunction(fn, owner, true, null, null, null, null, null, inference),
				kept: true
			};
		// An abstract's constructor is typed as each construction inlines it: as a function that returns the representation
		// `this` is assigned (`AbstractConstructorNormalizer`).
		if (isConstructor)
			fn = session.constructorFunction(fn, abstractDecl.underlying);
		return signatureOnly(session, key, () -> typeAbstractBodyUnspecialized(typer, abstractDecl, fn, key,
			inference));
	}

	/**
	 * Types the body of `fn`, an instance method of `abstractDecl` or its constructor (normalized), whose code is typed per call,
	 * with its own and the abstract's type parameters as themselves, the way Haxe types every member once.
	 */
	static function typeAbstractBodyUnspecialized(typer:ProgramTyper, abstractDecl:AstAbstract, fn:AstFunction,
			key:String, ?inference:DeclarationTypeTable.FunctionInference):TypedFunction {
		// The signature table's abstract method has the abstract's type parameters among its own.
		var session = typer.session,
			owner = abstractDecl.name,
			substitutions = BodyTyper.ownSubstitutions(owner, [], key, fn),
			receiver = fn.isStatic || fn.name == "new" ? null : TAbstract(DeclarationId.of(owner), [
				for (parameter in abstractDecl.typeParameters)
					BodyTyper.requiredMapValue(substitutions, parameter)
			], session.representation.semanticType(abstractDecl.underlying, abstractDecl.span, substitutions));
		return typer.bodyTyper.typeFunction(fn, owner, true, substitutions, null, receiver, null, null, inference);
	}

	/**
	 * Checks the body of an abstract's instance method or constructor, whose code is made per call (specialized), so an error in
	 * one nothing calls is reported as Haxe reports it. A member of a non-generic abstract is typed once, as the one specialization
	 * every call makes (`GenericInstantiation.typeMemberBody`), merged only if something calls it. Any other is checked by its body
	 * typed once, which each call's specialization is made from (`checkGenericBody`).
	 */
	static function checkAbstractMember(typer:ProgramTyper, abstractDecl:AstAbstract, fn:AstFunction,
			key:String):Void {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		if (typer.requiredTypes().isInferred(fn)) {
			// An unannotated member's body is typed for its signature, which records its error.
			typer.requiredTypes().resultType(fn);
			return;
		}
		// A constructor is typed as each construction types it (`ConstructionCalls.typeAbstractConstruction`).
		var isConstructor = fn.name == "new",
			body = isConstructor ? session.constructorFunction(fn, abstractDecl.underlying) : fn;
		function reword(error:CompileError):CompileError
			return isConstructor ? AbstractConstructorNormalizer.constructorError(error, key) : error;
		// A member of a non-generic abstract has one body, which every call specializes to: it is typed once, as that body.
		if (abstractDecl.typeParameters.length == 0 && !BodyTyper.isGeneric(fn)) {
			var mark = session.checkpoint();
			try {
				bodyTyper.genericInstantiation.typeMemberBody(key, body, abstractDecl.name, !isConstructor);
			} catch (error:CompileError) {
				session.recover(mark, reword(error));
			}
			return;
		}
		checkGenericBody(typer, key, body, abstractDecl.name, true, !isConstructor, true,
			isConstructor ? reword : null);
	}

	/**
	 * Checks the body of `fn` (`key`, a member of `owner` if not null), whose code is made per representation from its body typed
	 * once (`GenericInstantiation.genericBody`, with `isStatic` and `receiver` as its representations take them): that typing is
	 * its check, so an error in a body nothing calls is reported as Haxe reports it. With `checksOnce`, what is checked once per
	 * source is checked too (`GenericBody.check`), as no function made from it is the declaration itself. What the body read is
	 * recorded as a unit typed for its errors alone (`TypingSession.recordCheckUnit`), and the editor keeps the body
	 * (`TypingSession.keepChecked`). An error is recorded, passed through `reword` when given, and typing goes on.
	 */
	static function checkGenericBody(typer:ProgramTyper, key:String, fn:AstFunction, owner:Null<String>, isStatic:Bool,
			receiver:Bool, checksOnce:Bool, ?reword:(CompileError) -> CompileError):Void {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		if (typer.requiredTypes().isInferred(fn)) {
			// An unannotated function's body is typed for its signature, which records its error.
			typer.requiredTypes().resultType(fn);
			return;
		}
		var mark = session.checkpoint();
		try {
			var body = bodyTyper.genericInstantiation.genericBody(fn, owner, isStatic, receiver);
			session.recordCheckUnit(key, body.reads);
			body.requireTyped();
			if (checksOnce)
				body.check(bodyTyper, session);
			var output = body.output;
			if ((session.keepsCheckedBodies || session.recordsUnitLintFacts) && output != null)
				session.keepChecked(key, Class, bodyTyper.checkedFunction(body), output);
		} catch (error:CompileError) {
			session.recover(mark, reword == null ? error : reword(error));
		}
	}

	/**
	 * Types a body no code is made from for its errors alone (`TypingSession.typeCheckUnit`): its unit is dropped but for what the
	 * editor keeps (`TypingSession.keepChecked`), and an error is recorded and typing goes on.
	 */
	static function checkBody(typer:ProgramTyper, key:String, type:() -> TypedFunction):Void {
		var session = typer.session, mark = session.checkpoint();
		try {
			var checked = session.typeCheckUnit(key, () -> signatureOnly(session, key, type).typed);
			session.keepChecked(key, Class, checked.typed, checked.output);
		} catch (error:CompileError) {
			session.recover(mark, error);
		}
	}

	/**
	 * Checks each of `defaults` in its interface's own terms (ADR 0007 section 10): `this` is the interface, and its type
	 * parameters stand for themselves, so a default may use what the interface declares and nothing a class adds. A default is
	 * typed for its errors alone (`TypingSession.typeCheckUnit`), as no code is made from it: each class's copy is its code
	 * (`compiler.semantic.InterfaceDefaults`). A default that fails is reported in the interface's terms, in place of what its
	 * copies report at the same places in the classes' terms. One that typed is kept for the editor (`TypingSession.keepChecked`).
	 */
	static function checkDefaults(typer:ProgramTyper, defaults:Array<SelectedDefault>):Void {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		for (selected in defaults) {
			var contract = selected.contract,
				method = selected.method,
				key = contract.name + "." + method.name,
				mark = session.checkpoint();
			try {
				var checked = session.typeCheckUnit(key, () -> signatureOnly(session, key,
					() -> bodyTyper.typeFunction(method, contract.name, false,
					BodyTyper.ownSubstitutions(contract.name, contract.typeParameters, key, method))).typed);
				session.keepChecked(key, Interface, checked.typed, checked.output);
			} catch (error:CompileError) {
				session.dropRecoveredWithin(method.span);
				session.recover(mark, error);
			}
		}
	}

	/**
	 * Checks the body of each function bound to a native by `@:hlNative` (`AstFunctions.bindingNative`): Haxe types it, though
	 * HashLink calls the native, so its errors are reported here and the native is the function's code.
	 */
	static function checkNativeBoundBodies(typer:ProgramTyper, program:AstProgram, selected:Null<Map<String, Bool>>,
			selectedOwners:Null<Map<String, Bool>>):Void {
		var bodyTyper = typer.bodyTyper;
		// Only an extern with a body is a candidate, so a member's key is made for those alone.
		function boundNative(fn:AstFunction):Bool
			return fn.isExtern == true && !fn.body.isEmpty() && AstFunctions.hasMetadata(fn, "hlNative");
		function selectedKey(key:String):Bool {
			var sel = selected;
			return sel == null || sel.exists(key);
		}
		var semantic = typer.typedProgram;
		if (semantic != null && semantic.program != program)
			semantic = null;
		var known = semantic == null ? null : semantic.warm.nativeBound,
			positions = known ?? nativeBoundPositions(program);
		if (semantic != null)
			semantic.warm.nativeBound = positions;
		for (position in positions.functions) {
			var fn = program.functions[position];
			if (boundNative(fn) && selectedKey(fn.name))
				checkBody(typer, fn.name, () -> bodyTyper.typeFunction(AstFunctions.withBody(fn)));
		}
		for (position in positions.classes) {
			var classDecl = program.classes[position];
			if (selectedOwners != null && !selectedOwners.exists(classDecl.name))
				continue;
			for (method in classDecl.methods) {
				if (!method.isStatic || !boundNative(method))
					continue;
				var key = classDecl.name + "." + method.name;
				if (selectedKey(key))
					checkBody(typer, key,
						() -> bodyTyper.typeFunction(AstFunctions.withBody(method), classDecl.name, true));
			}
		}
		for (position in positions.abstracts) {
			var abstractDecl = program.abstracts[position];
			if (selectedOwners != null && !selectedOwners.exists(abstractDecl.name))
				continue;
			for (method in abstractDecl.methods) {
				if (!boundNative(method))
					continue;
				var key = abstractDecl.name + "." + method.name;
				if (selectedKey(key))
					checkBody(typer, key, () -> method.isStatic ? bodyTyper.typeFunction(AstFunctions.withBody(method),
						abstractDecl.name, true) : typeAbstractBodyUnspecialized(typer, abstractDecl,
						AstFunctions.withBody(method), key));
			}
		}
	}

	/** Where `program` declares an extern bound to a native, which no body edit changes (`boundNative` also wants a body). */
	static function nativeBoundPositions(program:AstProgram):compiler.semantic.WarmLineage.NativeBoundPositions {
		function bound(fn:AstFunction):Bool
			return fn.isExtern == true && AstFunctions.hasMetadata(fn, "hlNative");
		function any(methods:Array<AstFunction>):Bool {
			for (method in methods)
				if (bound(method))
					return true;
			return false;
		}
		return {
			functions: [for (index in 0...program.functions.length) if (bound(program.functions[index])) index],
			classes: [for (index in 0...program.classes.length) if (any(program.classes[index].methods)) index],
			abstracts: [for (index in 0...program.abstracts.length) if (any(program.abstracts[index].methods)) index]
		};
	}

	/**
	 * Checks each enum method by its body typed once, with its enum's type parameters and its own as themselves, which its code for
	 * each enum instance a call asks for is made from (`EnumConformanceMethods`): without it a method nothing calls was never typed,
	 * and an error some instances hide (a `T` used as a `String`, fine in an `Opt<String>`) was never reported (ADR 0032).
	 */
	static function checkEnumMethods(typer:ProgramTyper, enums:Array<AstEnum>, selected:Null<Map<String, Bool>>,
			selectedOwners:Null<Map<String, Bool>>):Void
		for (index in typingOrder(typer, enums.length)) {
			var declaration = enums[index];
			if (declaration.methods == null || (selectedOwners != null && !selectedOwners.exists(declaration.name)))
				continue;
			for (method in declaration.methods) {
				var key = declaration.name + "." + method.name;
				// Every function made from it is an instance's, which checks nothing once per source.
				if (method.isExtern != true && (selected == null || selected.exists(key)))
					checkGenericBody(typer, key, method, declaration.name, true, method.isStatic != true, false);
			}
		}

	/**
	 * Types an unannotated function's body for its signature alone, in a unit the table drops: it is not the function's code, so it
	 * does not count as a unit this build typed.
	 */
	static function signatureOnly(session:TypingSession, key:String,
			type:() -> TypedFunction):DeclarationTypeTable.InferredFunction {
		var typedUnits = session.programOutput.records.typedUnits, wasTyped = typedUnits.exists(key);
		var typed = type();
		if (!wasTyped)
			typedUnits.remove(key);
		return {typed: typed, kept: false};
	}

	static function typeModuleFunctions(typer:ProgramTyper, functions:Array<AstFunction>,
			selected:Null<Map<String, Bool>>, units:Array<TypingOutput>):Array<TypedFunction> {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			typed:Array<Null<TypedFunction>> = [for (_ in functions) null],
			outputs:Array<Null<TypingOutput>> = [for (_ in functions) null];
		for (index in typingOrder(typer, functions.length)) {
			var fn = functions[index];
			if (fn.isExtern != true && BodyTyper.isGeneric(fn) && (selected == null || selected.exists(fn.name))) {
				checkGenericBody(typer, fn.name, fn, null, true, false, true);
				continue;
			}
			if (fn.isExtern != true && !BodyTyper.isGeneric(fn) && (selected == null || selected.exists(fn.name))) {
				// An unannotated function is typed in its own unit when its signature is first needed, and kept for here.
				if (typer.requiredTypes().isInferred(fn)) {
					var unit = typer.requiredTypes().functionUnit(fn);
					if (unit != null) {
						typed[index] = unit.typed;
						outputs[index] = unit.output;
					}
					continue;
				}
				// A body that fails is left out, with its output: its error is recorded and the next body is typed.
				var mark = session.checkpoint(), unit = session.beginUnit();
				try {
					typed[index] = bodyTyper.typeFunction(fn);
					session.endUnit(unit);
					outputs[index] = unit;
				} catch (error:CompileError) {
					session.recover(mark, error);
					typed[index] = session.standIn(fn.name, () -> functionSignature(typer, fn));
				}
			}
		}
		for (unit in outputs)
			if (unit != null)
				units.push(unit);
		return [for (fn in typed) if (fn != null) fn];
	}

	/** `selectedOwners` are the declarations `selected`'s functions are members of (`ProgramTyperReuse.selectedOwners`). */
	static function typeAbstractFunctions(typer:ProgramTyper, abstracts:Array<AstAbstract>,
			selected:Null<Map<String, Bool>>, selectedOwners:Null<Map<String, Bool>>,
			units:Array<TypingOutput>):Array<TypedFunction> {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			methods:Array<{owner:String, signature:AstFunction}> = [],
			unspecialized:Array<{owner:AstAbstract, signature:AstFunction, name:String}> = [],
			generic:Array<{owner:String, signature:AstFunction, name:String}> = [];
		for (abstractDecl in abstracts) {
			if (selectedOwners != null && !selectedOwners.exists(abstractDecl.name))
				continue;
			for (method in abstractDecl.methods) {
				var name = abstractDecl.name + "." + method.name;
				if (abstractDecl.isExtern == true || method.isExtern == true
					|| (selected != null && !selected.exists(name)))
					continue;
				var signature = session.signatures.required(name);
				if (method.isStatic && (!BodyTyper.isGeneric(signature) || signature.isDynamic == true))
					methods.push({owner: abstractDecl.name, signature: signature});
				else if (method.isStatic)
					generic.push({owner: abstractDecl.name, signature: signature, name: name});
				else
					unspecialized.push({owner: abstractDecl, signature: signature, name: name});
			}
		}
		var typed:Array<Null<TypedFunction>> = [for (_ in methods) null],
			outputs:Array<Null<TypingOutput>> = [for (_ in methods) null];
		for (index in typingOrder(typer, methods.length)) {
			if (!BodyTyper.isGeneric(methods[index].signature)
				&& typer.requiredTypes().isInferred(methods[index].signature)) {
				var unit = typer.requiredTypes().functionUnit(methods[index].signature);
				if (unit != null) {
					typed[index] = unit.typed;
					outputs[index] = unit.output;
				}
				continue;
			}
			var mark = session.checkpoint(), unit = session.beginUnit();
			try {
				var entry = methods[index];
				typed[index] = BodyTyper.isGeneric(entry.signature)
					? elaboratedMethod(bodyTyper, entry.owner, entry.signature,
					DynamicMethods.eraseParameters(entry.signature, []), null)
					: bodyTyper.typeFunction(entry.signature, entry.owner, true);
				session.endUnit(unit);
				outputs[index] = unit;
			} catch (error:CompileError) {
				session.recover(mark, error);
				session.leavesOutBodies = true;
			}
		}
		for (index in typingOrder(typer, unspecialized.length))
			checkAbstractMember(typer, unspecialized[index].owner, unspecialized[index].signature,
				unspecialized[index].name);
		for (index in typingOrder(typer, generic.length))
			checkGenericBody(typer, generic[index].name, generic[index].signature, generic[index].owner, true, false,
				true);
		for (unit in outputs)
			if (unit != null)
				units.push(unit);
		return [for (fn in typed) if (fn != null) fn];
	}

	static function preForceInferredDeclarations(typer:ProgramTyper, program:AstProgram,
			selected:Null<Map<String, Bool>>):Void {
		var types = typer.requiredTypes();
		for (classDecl in program.classes) {
			if (classDecl.isExtern == true || classDecl.typeParameters.length > 0)
				continue;
			for (field in classDecl.fields)
				if (field.isInline && field.type == null && field.initializer != null)
					types.fieldType(classDecl.name, field);
			for (method in classDecl.methods)
				if (method.isExtern != true && !BodyTyper.isGeneric(method) && types.isInferred(method)) {
					var key = classDecl.name + "." + method.name;
					if ((selected == null || selected.exists(key)) && hasOwnSlot(typer, classDecl, method))
						types.functionUnit(method);
					else {
						types.resultType(method);
						types.argumentTypes(method);
					}
				}
		}
		for (fn in program.functions)
			if (fn.isExtern != true && !BodyTyper.isGeneric(fn) && types.isInferred(fn)) {
				if (selected == null || selected.exists(fn.name))
					types.functionUnit(fn);
				else {
					types.resultType(fn);
					types.argumentTypes(fn);
				}
			}
		for (abstractDecl in program.abstracts)
			for (method in abstractDecl.methods)
				if (method.isExtern != true && types.isInferred(method)) {
					var key = abstractDecl.name + "." + method.name;
					if ((selected == null || selected.exists(key)) && abstractDecl.isExtern != true && method.isStatic
						&& method.name != "new" && !BodyTyper.isGeneric(method))
						types.functionUnit(method);
					else {
						types.resultType(method);
						types.argumentTypes(method);
					}
				}
	}

	static function typeSingleClassBody(typer:ProgramTyper, declaration:AstClass, typedClass:TypedClass,
			selected:Null<Map<String, Bool>>, classOutputs:Array<TypingOutput>):Null<Array<TypedFunction>> {
		var session = typer.session;
		if (selected != null && !hasSelectedMethod(declaration, selected)) {
			NullSafetyInitialization.check(session, declaration, typedClass.fields, null, false);
			return null;
		}
		var typedMethods = typeClassMethods(typer, declaration, typedClass.fields, selected, false,
			session.representation.erasedNominalSubstitutions(declaration.name), null, classOutputs,
			typedClass.methods);
		if (declaration.isExtern != true
			&& typer.externTyper.nativeLibrary(declaration.name, declaration.metadata) == null)
			for (method in declaration.methods) {
				var key = declaration.name + "." + method.name;
				if (BodyTyper.isGeneric(method) && !DynamicMethods.isDynamic(session, method, declaration.name)
					&& method.isExtern != true && (selected == null || selected.exists(key)))
					checkGenericBody(typer, key, method, declaration.name, true, !method.isStatic, true);
			}
		return typedMethods;
	}

	static function typeClassBodies(typer:ProgramTyper, program:AstProgram, classes:Array<TypedClass>,
			selected:Null<Map<String, Bool>>, units:Array<TypingOutput>):Array<TypedClass> {
		var session = typer.session,
			declarations = program.classes,
			byName = new SymbolMap<AstClass>(),
			methods:Array<Null<Array<TypedFunction>>> = [for (_ in classes) null],
			outputs:Array<Array<TypingOutput>> = [for (_ in classes) []],
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads(),
			parallelEligible = threads > 1 && !typer.reverseTypingOrder,
			workIndices:Null<Array<Int>> = null,
			workCount = classes.length;
		for (declaration in declarations)
			byName.set(SymbolTable.intern(declaration.name), declaration);
		if (selected != null && parallelEligible) {
			workIndices = [];
			for (index in 0...classes.length) {
				var classSym = SymbolTable.known(classes[index].name),
					declaration = classSym.isNone() ? null : byName.get(classSym);
				if (declaration != null && hasSelectedMethod(declaration, selected))
					workIndices.push(index);
			}
			workCount = workIndices.length;
		}
		var canParallel = parallelEligible && workCount >= 16;
		if (canParallel) {
			preForceInferredDeclarations(typer, program, selected);
			var classDeclarations:Array<Null<AstClass>> = [for (typed in classes) {
				var sym = SymbolTable.known(typed.name);
				sym.isNone() ? null : byName.get(sym);
			}];
			ProgramTyperReuse.typeClassBodiesParallel(session, classes, classDeclarations, workIndices, threads,
				typer.createClassBodyWorker, worker -> worker.session,
				(worker, declaration, typedClass, classOutputs) -> typeSingleClassBody(worker, declaration, typedClass,
				selected, classOutputs),
				methods, outputs);
		} else {
			for (index in typingOrder(typer, classes.length)) {
				var classSym = SymbolTable.known(classes[index].name),
					declaration = classSym.isNone() ? null : byName.get(classSym);
				if (declaration != null)
					methods[index] = typeSingleClassBody(typer, declaration, classes[index], selected, outputs[index]);
			}
		}
		for (classUnits in outputs)
			for (unit in classUnits)
				units.push(unit);
		return [for (index in 0...classes.length) {
			var typed = classes[index], typedMethods = methods[index];
			if (typedMethods == null) typed else {
				var nonNullMethods:Array<TypedFunction> = typedMethods;
				{
					name: typed.name,
					genericParameters: typed.genericParameters,
					isValue: typed.isValue,
					isFlat: typed.isFlat,
					isPortable: typed.isPortable,
					isNativeValue: typed.isNativeValue,
					isNullSafe: typed.isNullSafe,
					nativeLayouts: typed.nativeLayouts,
					base: typed.base,
					erasedStorage: typed.erasedStorage,
					interfaces: typed.interfaces,
					fields: typed.fields,
					methods: nonNullMethods,
					span: typed.span
				};
			}
		}];
	}

	static function hasSelectedMethod(declaration:AstClass, selected:Map<String, Bool>):Bool {
		var prefix = declaration.name + ".";
		if (selected.exists(prefix + "new"))
			return true;
		for (method in declaration.methods)
			if (selected.exists(prefix + method.name))
				return true;
		return false;
	}

	/**
	 * The methods of `classDecl`, their bodies typed unless `deferBodies` or `selected` leaves them out. With `declared`, the
	 * methods as the declaration pass typed them (`typeDeclaredClasses`), a method whose body is left out is that signature
	 * as it is, rather than one typed again in a unit of its own.
	 */
	static function typeClassMethods(typer:ProgramTyper, classDecl:AstClass, fields:Array<TypedField>,
			selected:Null<Map<String, Bool>>, deferBodies:Bool, substitutions:Map<String, CompilerType>,
			?specialization:GenericOwnerRepresentation, ?units:Array<TypingOutput>,
			?declared:Array<TypedFunction>):Array<TypedFunction> {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			typedMethods:Array<TypedFunction> = [],
			instanceInitializers:Array<TypedField> = [],
			hasConstructor = false,
			signatures:Null<SymbolMap<TypedFunction>> = null;
		var needsConstructorInitializers = !deferBodies
			&& (specialization != null || selected == null || selected.exists(classDecl.name + ".new"));
		if (needsConstructorInitializers)
			for (field in fields)
				if (!field.isStatic) {
					if (field.initializer != null)
						instanceInitializers.push(field);
					else if (compiler.types.TypedAst.TypedAstTools.hasStrippedInitializer(field)) {
						var astField:Null<AstField> = null;
						for (declaredField in classDecl.fields)
							if (!declaredField.isStatic && declaredField.name == field.name) {
								astField = declaredField;
								break;
							}
						if (astField != null && astField.initializer != null) {
							var initUnit = typer.requiredTypes().hydrateStoredFieldInitializer(classDecl, astField,
								field.type);
							if (initUnit.initializer != null) {
								if (initUnit.output != null && units != null)
									units.push(initUnit.output);
								instanceInitializers.push({
									name: field.name,
									metadata: field.metadata,
									type: field.type,
									initializer: initUnit.initializer,
									inlineValue: field.inlineValue,
									isDynamicMethod: field.isDynamicMethod,
									readAccess: field.readAccess,
									writeAccess: field.writeAccess,
									isStatic: field.isStatic,
									isInline: field.isInline,
									isFinal: field.isFinal,
									span: field.span,
									nullSafetyOff: field.nullSafetyOff,
									warnings: initUnit.warnings
								});
							}
						}
					}
				}
		// With `units`, each method is a unit, typed into an output kept in declaration order.
		var methodsTyped:Array<Null<TypedFunction>> = [for (_ in classDecl.methods) null],
			methodUnits:Null<Array<Null<TypingOutput>>> = units == null ? null : [for (_ in classDecl.methods) null];
		// A generic owner's methods are typed outside any unit, as its requests are drained, so always in declaration order.
		var methodCount = classDecl.methods.length,
			reverseMethods = units != null && typer.reverseTypingOrder;
		for (step in 0...methodCount) {
			var methodIndex = reverseMethods ? methodCount - 1 - step : step;
			var method = classDecl.methods[methodIndex];
			if (specialization != null && method.isStatic)
				continue;
			if (specialization == null && !method.isStatic && isConstrainedOwnerTemplate(session, classDecl.name))
				continue;
			// An `extern` method has no body: it is a native (`typeProgramPhases`).
			var genericDynamic = BodyTyper.isGeneric(method)
				&& DynamicMethods.isDynamic(session, method, classDecl.name);
			if ((BodyTyper.isGeneric(method) && !genericDynamic) || method.isExtern == true)
				continue;
			if (method.name == "new")
				hasConstructor = true;
			var qualified = classDecl.name + "." + method.name,
				typeBody = !deferBodies && (specialization != null || (selected == null || selected.exists(qualified)));
			if (!typeBody && declared != null) {
				if (signatures == null) {
					var sigMap = new SymbolMap<TypedFunction>();
					for (fn in declared)
						sigMap.set(SymbolTable.intern(fn.name), fn);
					signatures = sigMap;
				}
				var qualifiedSym = SymbolTable.known(qualified),
					signature = qualifiedSym.isNone() ? null : signatures.get(qualifiedSym);
				if (signature == null)
					throw new InternalError('The declaration pass typed no signature for method "$qualified"');
				methodsTyped[methodIndex] = signature;
				continue;
			}
			// An unannotated method of a declared class is typed in its own unit when its signature is first needed, and kept for
			// here. Its unit is merged in declaration order with the others, or at once without them.
			if (typeBody && specialization == null && hasOwnSlot(typer, classDecl, method)
				&& typer.requiredTypes().isInferred(method)) {
				var functionUnit = typer.requiredTypes().functionUnit(method),
					typedMethod = functionUnit == null ? null : functionUnit.typed;
				if (functionUnit != null && typedMethod != null) {
					if (method.name == "new" && instanceInitializers.length > 0
						&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
						typedMethod = prependInstanceInitializers(bodyTyper, typedMethod, classDecl.name,
							instanceInitializers);
					methodsTyped[methodIndex] = typedMethod;
					var output = functionUnit.output;
					if (output != null) {
						if (methodUnits != null)
							methodUnits[methodIndex] = output;
						else
							session.mergeUnits([output]);
					}
				}
				continue;
			}
			// A declared class's method body that fails is left out, with its output: its error is recorded and the next body is
			// typed. A specialization's fails the body that asked for it.
			var mark = session.checkpoint(), unit = units == null ? null : session.beginUnit();
			try {
				var physical = genericDynamic ? DynamicMethods.eraseParameters(method, substitutions) : substitutions,
					typedMethod = if (!typeBody)
						methodSignature(typer, method, classDecl.name, physical,
						specialization == null ? null : specialization.name);
				// A generic class's body is typed with its own type parameters, then elaborated to the representation: the erased
				// class, an owner specialization, or the layout a generic struct's references share (docs/design/STRUCTS.md). A class's
				// specialization for a constrained parameter is typed for its arguments, which reach their members on the
				// argument (ADR 0032).
				else if (genericDynamic || (classDecl.typeParameters.length > 0
					&& (specialization == null
					|| specialization.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0)))
					elaboratedMethod(bodyTyper, classDecl.name, method, physical, specialization);
				else
					bodyTyper.typeFunction(method, classDecl.name, method.isStatic, physical,
						specialization == null ? null : specialization.name + "." + method.name, null,
						specialization == null ? null : specialization.name,
						specialization == null ? null : specialization.typeArguments);
				// A struct's memberwise constructor stores every field, so it does not run their initializers.
				if (method.name == "new" && typeBody && instanceInitializers.length > 0
					&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
					typedMethod = prependInstanceInitializers(bodyTyper, typedMethod, classDecl.name,
						instanceInitializers,
						specialization == null ? null : session.representation.receiverType(classDecl.name,
						substitutions));
				methodsTyped[methodIndex] = typedMethod;
				if (unit != null)
					session.endUnit(unit);
				if (methodUnits != null)
					methodUnits[methodIndex] = unit;
			} catch (error:CompileError) {
				if (specialization != null || !typeBody)
					throw error;
				session.recover(mark, error);
				methodsTyped[methodIndex] = session.standIn(qualified,
					() -> methodSignature(typer, method, classDecl.name,
					genericDynamic ? DynamicMethods.eraseParameters(method, substitutions) : substitutions));
			}
		}
		// The constructor as this compile typed its body; one it did not type again is only its signature (`methodSignature`).
		var constructor:Null<TypedFunction> = null;
		for (methodIndex in 0...methodsTyped.length) {
			var typedMethod = methodsTyped[methodIndex];
			if (typedMethod != null) {
				typedMethods.push(typedMethod);
				if (typedMethod.isConstructor && !deferBodies && !session.standIns.exists(typedMethod.name)
					&& (specialization != null || (selected == null
					|| selected.exists(classDecl.name + "." + classDecl.methods[methodIndex].name))))
					constructor = typedMethod;
			}
		}
		if (units != null && methodUnits != null)
			for (unit in methodUnits)
				if (unit != null)
					units.push(unit);
		if (!hasConstructor
			&& classDecl.isStruct == true
			&& (specialization != null || !isConstrainedOwnerTemplate(session, classDecl.name))
			&& instanceInitializers.length > 0
			&& !deferBodies
			&& (specialization != null || (selected == null || selected.exists(classDecl.name + ".new")))) {
			if (specialization == null)
				session.recordComposedUnit(classDecl.name + ".new");
			var initBody = instanceInitializerBody(bodyTyper, instanceInitializers, classDecl.name,
				specialization == null ? null : session.representation.receiverType(classDecl.name, substitutions)),
				ctorSpan = compiler.semantic.ImplicitConstructors.constructorSpan(classDecl);
			if (specialization == null) {
				typedMethods.push({
					name: classDecl.name + ".new",
					role: UserFunction,
					origin: null,
					typeArguments: null,
					owner: classDecl.name,
					physicalOwner: null,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: ctorSpan,
					warnings: []
				});
			} else {
				typedMethods.push({
					name: specialization.name + ".new",
					role: GenericFunction,
					origin: classDecl.name + ".new",
					originKind: compiler.types.TypedAst.FunctionOriginKind.Specialization,
					typeArguments: specialization.typeArguments,
					owner: classDecl.name,
					physicalOwner: specialization.name,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: ctorSpan,
					warnings: []
				});
			}
		}
		if (specialization == null && !deferBodies) {
			if (!hasConstructor && typedMethods.length > 0 && typedMethods[typedMethods.length - 1].isConstructor)
				constructor = typedMethods[typedMethods.length - 1];
			NullSafetyInitialization.check(session, classDecl, fields, constructor, constructor != null);
		}
		return typedMethods;
	}

	/**
	 * The method `method` of the generic `owner` for `substitutions`: the erased class's, or `specialization`'s. It is made from the
	 * method's body typed once (`GenericInstantiation.genericBody`) by the elaboration pass, which substitutes the owner's type
	 * parameters and any of the method's own that share an erased callback slot.
	 */
	static function elaboratedMethod(bodyTyper:BodyTyper, owner:String, method:AstFunction,
			substitutions:Map<String, CompilerType>,
			specialization:Null<GenericOwnerRepresentation>):TypedFunction {
		var key = owner + "." + method.name,
			owners = BodyTyper.isGeneric(method) ? [owner, key] : [owner];
		return bodyTyper.elaborateFunction(bodyTyper.genericInstantiation.genericBody(method, owner, method.isStatic,
			false),
			specialization == null ? null : specialization.name + "." + method.name,
			specialization == null ? null : specialization.name,
			specialization == null ? null : specialization.typeArguments,
			new GenericElaboration(owners, substitutions, bodyTyper));
	}

	static function isConstrainedOwnerTemplate(session:TypingSession, name:String):Bool {
		var declaration = session.classDecls.header(name);
		// A generic struct's template is the body its instantiations of references share (docs/design/STRUCTS.md).
		return declaration != null
			&& declaration.isStruct != true
			&& declaration.typeParameters.length > 0
			&& declaration.typeConstraints != null
			&& declaration.typeConstraints.length > 0;
	}

	/** The signature of the module function `fn`. */
	static function functionSignature(typer:ProgramTyper, fn:AstFunction):TypedFunction {
		var bodyTyper = typer.bodyTyper,
			argumentTypes = bodyTyper.argumentTypesOf(fn);
		return {
			name: fn.name,
			role: UserFunction,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: [for (index in 0...fn.arguments.length)
				{local: new TypedLocal(fn.arguments[index].name), type: argumentTypes[index]}],
			result: bodyTyper.functionResultType(fn, fn.span),
			dispatchEntry: DefaultArguments.hasDispatchEntry(fn.arguments, argumentTypes, typer.session.relations)
				? DefaultArguments.dispatchName(fn.name) : null,
			cells: EMPTY_CELLS,
			cellCaptures: EMPTY_CAPTURES,
			span: fn.span
		};
	}

	/** The signature of `method` of `owner`, named after `physicalOwner` when it is a specialization's. */
	static function methodSignature(typer:ProgramTyper, method:AstFunction, owner:String,
			?substitutions:Map<String, CompilerType>, ?physicalOwner:String):TypedFunction {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			named = physicalOwner ?? owner;
		var argumentTypes = bodyTyper.argumentTypesOf(method, substitutions),
			arguments:Array<TypedArgument> = [for (index in 0...method.arguments.length)
				{
					local: new TypedLocal(method.arguments[index].name), type: argumentTypes[index]
				}],
			result = substitutions == null ? bodyTyper.functionResultType(method,
				method.span) : session.declarations.types.resultType(method, substitutions);
		for (argument in arguments)
			if (NativeLayout.containsNativeMemoryOnlyType(argument.type))
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'C types and native records cannot be passed by value in function "${owner}.${method.name}"',
					method.span);
		if (NativeLayout.containsNativeMemoryOnlyType(result))
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'C types and native records cannot be returned by value from function "${owner}.${method.name}"',
				method.span);
		return {
			name: named + "." + method.name,
			role: UserFunction,
			owner: owner,
			isStatic: method.isStatic,
			isConstructor: method.name == "new",
			arguments: arguments,
			result: result,
			dispatchEntry: (method.name == "new" || !DefaultArguments.hasDispatchEntry(method.arguments,
				argumentTypes, session.relations))
				? null : DefaultArguments.dispatchName(named + "." + method.name),
			cells: EMPTY_CELLS,
			cellCaptures: EMPTY_CAPTURES,
			span: method.span
		};
	}

	static function instanceInitializerBody(bodyTyper:BodyTyper, fields:Array<TypedField>, className:String,
			?receiverType:CompilerType):Null<TypedBody> {
		if (fields.length == 0)
			return null;
		var b = bodyTyper.bodyBuilder;
		b.begin();
		var rootMark = b.markStmts(),
			receiver = receiverType == null ? TInstance(NominalKind.Class, DeclarationId.of(className),
				[]) : receiverType;
		for (field in fields) {
			var initializer = field.initializer;
			if (initializer == null) {
				b.abort();
				throw new InternalError('Missing initializer for "$className.${field.name}"');
			}
			var receiverId = b.emitLocal(TypedLocal.RECEIVER, receiver, field.span),
				valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
			b.pushStmt(b.emitFieldAssignId(receiverId, field.name, valueId, field.span));
		}
		return b.finishDirect(b.commitStmts(rootMark), fields.length);
	}

	static function prependInstanceInitializers(bodyTyper:BodyTyper, method:TypedFunction, className:String,
			fields:Array<TypedField>, ?receiverType:CompilerType):TypedFunction {
		if (fields.length == 0)
			return method;
		var b = bodyTyper.bodyBuilder;
		b.begin();
		var rootMark = b.markStmts(),
			receiver = receiverType == null ? TInstance(NominalKind.Class, DeclarationId.of(className),
				[]) : receiverType;
		for (field in fields) {
			var initializer = field.initializer;
			if (initializer == null) {
				b.abort();
				throw new InternalError('Missing initializer for "$className.${field.name}"');
			}
			var receiverId = b.emitLocal(TypedLocal.RECEIVER, receiver, field.span),
				valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
			b.pushStmt(b.emitFieldAssignId(receiverId, field.name, valueId, field.span));
		}
		var existingBody = method.body;
		if (existingBody != null)
			for (i in 0...existingBody.rootCount)
				b.pushStmt(TypedTypeMap.copyRawStmt(existingBody, existingBody.poolAt(existingBody.rootStart + i), b));
		var count = b.stmtStack.length - rootMark,
			compactBody = b.finishDirect(b.commitStmts(rootMark), count);
		if (existingBody != null)
			existingBody.release();
		return {
			name: method.name,
			role: method.role,
			origin: method.origin,
			originKind: method.originKind,
			typeArguments: method.typeArguments,
			owner: method.owner,
			physicalOwner: method.physicalOwner,
			isStatic: method.isStatic,
			isConstructor: method.isConstructor,
			isInline: method.isInline,
			isKept: method.isKept,
			isExposed: method.isExposed,
			isNullSafe: method.isNullSafe,
			isNoGc: method.isNoGc,
			arguments: method.arguments,
			result: method.result,
			dispatchEntry: method.dispatchEntry,
			body: compactBody,
			cells: method.cells,
			cellCaptures: method.cellCaptures,
			span: method.span,
			warnings: method.warnings
		};
	}

	/**
	 * Types the bodies of the program's own declarations that typed code calls and this build left out
	 * (docs/design/DEMAND_TYPING.md): what demand selection did not foresee, such as a static a specialization calls or a class a
	 * generated codec constructs. A body an earlier build typed is kept, not typed again.
	 */
	static function typeReachedBodies(typer:ProgramTyper, reached:ReachedBodies, program:AstProgram,
			typedClasses:Array<TypedClass>, typedFunctions:Array<TypedFunction>,
			generated:Array<Map<String, TypedFunction>>, adapters:SymbolMap<TypedClass>):Void {
		var selected = typer.selectedBodies;
		if (selected == null || !typer.typesBodies || typer.leavesReachedBodies)
			return;
		var session = typer.session;
		final selectedMap:Map<String, Bool> = selected;
		while (true) {
			var keptFunction = typer.keptFunction;
			var missing = reached.missing(typedFunctions,
				generated,
				adapters,
				name -> {
					var keptFn = keptFunction;
					var checked = typer.checkedBody;
					!selectedMap.exists(name) && (keptFn == null || keptFn(name) == null)
						&& (checked == null || !checked(name));
				},
					fn -> {
				var keptFn = keptFunction;
				typer.keptSpecializationMethods.exists(fn.name) || (keptFn != null && keptFn(fn.name) == fn);
			},
				// Made from the same declarations, a generated function the last build had is the one it made.
				fn -> {
				var keptFn = keptFunction;
				typer.declarationsKept && keptFn != null && keptFn(fn.name) != null;
			});
			if (Maps.isEmpty(missing))
				return;
			for (name in missing.keys())
				selected.set(name, true);
			var units:Array<TypingOutput> = [], made:Array<TypedFunction> = [];
			for (fn in typeModuleFunctions(typer, program.functions, missing, units))
				made.push(fn);
			for (fn in typeAbstractFunctions(typer, program.abstracts, missing,
				ProgramTyperReuse.selectedOwners(missing),
				units))
				made.push(fn);
			// A missing method is named under its class, so only the classes those names are under are asked about their methods.
			var changedClasses:Array<TypedClass> = [],
				owners = [for (name in missing.keys()) compiler.core.QualifiedName.parentOrEmpty(name) => true];
			for (index in 0...typedClasses.length) {
				var typed = typedClasses[index];
				if (!owners.exists(typed.name) || typed.specializationOrigin != null)
					continue;
				var declaration = reached.classNamed(typed.name);
				if (declaration == null || !reached.declaresAny(declaration, missing))
					continue;
				var methods = typeClassMethods(typer, declaration, typed.fields, missing, false,
					session.representation.erasedNominalSubstitutions(declaration.name), null, units, typed.methods);
				for (method in methods)
					if (missing.exists(method.name))
						made.push(method);
				var replaced:TypedClass = {
					name: typed.name,
					genericParameters: typed.genericParameters,
					isValue: typed.isValue,
					isFlat: typed.isFlat,
					isPortable: typed.isPortable,
					isNativeValue: typed.isNativeValue,
					isNullSafe: typed.isNullSafe,
					nativeLayouts: typed.nativeLayouts,
					base: typed.base,
					erasedStorage: typed.erasedStorage,
					interfaces: typed.interfaces,
					fields: typed.fields,
					methods: methods,
					span: typed.span
				};
				typedClasses[index] = replaced;
				changedClasses.push(replaced);
			}
			session.mergeUnits(units);
			if (session.recoveredErrors.length > 0)
				session.failIfRecovered(typedFunctions.concat(made));
			for (fn in made)
				typedFunctions.push(fn);
			typer.assembler.registerProgramTypes(made, changedClasses, [], [], []);
		}
	}
}
