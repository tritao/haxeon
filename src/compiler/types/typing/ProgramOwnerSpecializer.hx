package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.semantic.UnitKind;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedErasedStorage;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.analysis.Scope;
import compiler.types.typing.OwnerBatch.OwnerWork;
import compiler.types.typing.ProgramTyper.DemandOwner;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;

/**
 * Generic owner specialization shaping, demand-driven member note tracking,
 * incremental per-method reuse, completion, and erased storage analysis for `ProgramTyper`.
 */
@:allow(compiler.types.typing)
class ProgramOwnerSpecializer {
	/** Whether the specializations of `declaration` type and keep only the members their program reaches. */
	static inline function demandsMembers(typer:ProgramTyper, declaration:AstClass):Bool
		return typer.demandDeclarations.has(declaration.name);

	/** Whether the program reaches member `method` of `owner`, a specialization of `declaration` (`SpecializationMembers.wanted`). */
	static inline function memberWanted(typer:ProgramTyper, declaration:AstClass, method:AstFunction,
			owner:String):Bool
		return SpecializationMembers.wanted(declaration, method, owner, note -> {
			var sym = SymbolTable.known(note);
			!sym.isNone() && typer.memberNotes.exists(sym);
		});

	/**
	 * Whether every member `typed`, specialization `owner` of `declaration`, has is one the program asks for: by what the code
	 * read so far asks for, or by what the members it asks for ask for in turn.
	 */
	static function hasOnlyWanted(typer:ProgramTyper, declaration:AstClass, owner:String, typed:TypedClass):Bool {
		var declared = new SymbolMap<AstFunction>();
		for (method in declaration.methods)
			if (!method.isStatic)
				declared.set(SymbolTable.intern(method.name), method);
		var asked = new SymbolMap<Bool>(),
			has = (note:String) -> {
				var sym = SymbolTable.known(note);
				!sym.isNone() && (typer.memberNotes.exists(sym) || asked.exists(sym));
			},
				wanted = new SymbolMap<Bool>(),
				found = true;
		while (found) {
			found = false;
			for (fn in typed.methods) {
				var fnSym = SymbolTable.intern(fn.name);
				if (wanted.exists(fnSym))
					continue;
				var methodSym = SymbolTable.known(fn.name.utf8Bytes().drop(owner.byteLength() + 1)),
					method = methodSym.isNone() ? null : declared.get(methodSym);
				if (method == null || SpecializationMembers.wanted(declaration, method, owner, has)) {
					wanted.set(fnSym, true);
					SpecializationMembers.notesOfFunction(fn, typer.demandDeclarations,
						note -> asked.set(SymbolTable.intern(note), true));
					found = true;
				}
			}
		}
		for (fn in typed.methods) {
			var fnSym = SymbolTable.known(fn.name);
			if (fnSym.isNone() || !wanted.exists(fnSym))
				return false;
		}
		return true;
	}

	/**
	 * Starts `memberNotes` from what the units of the last build's program reached (`KeptDeclarations.memberDemands`), but for the
	 * units this build types again, whose notes it reads as it types them, and the members of owner specializations, whose notes
	 * it reads as it keeps them (`readMemberNotes`), unless they are carried as they are.
	 */
	static function seedMemberNotes(typer:ProgramTyper, units:Map<String, Array<String>>,
			selected:Null<Map<String, Bool>>, carried:Null<Map<String, TypedClass>>,
			?noteSummary:compiler.compilation.ProgramUnits.MemberNoteSummary):Void {
		var invalidated:Map<String, Bool> = typer.invalidatedUnits ?? [], typedAgain:Map<String, Bool> = selected ?? [];
		if (noteSummary != null) {
			var excluded:Map<String, Bool> = [], excludedCount = 0;
			for (name in typedAgain.keys()) {
				if (!excluded.exists(name)) {
					excluded.set(name, true);
					excludedCount++;
				}
				var nested = noteSummary.lambdasByOuter.get(name);
				if (nested != null)
					for (lambdaUnit in nested)
						if (!excluded.exists(lambdaUnit)) {
							excluded.set(lambdaUnit, true);
							excludedCount++;
						}
			}
			for (name in invalidated.keys())
				if (!excluded.exists(name)) {
					excluded.set(name, true);
					excludedCount++;
				}
			if (excludedCount <= 512) {
				var subtracted = new SymbolMap<Int>();
				for (unit in excluded.keys()) {
					var notes = units.get(unit);
					if (notes != null && notes.length > 0) {
						var split = unit.findLast(">.");
						if (split == null || !compiler.semantic.GeneratedNames.inOwnerSpecialization(unit))
							for (note in notes) {
								var sym = SymbolTable.intern(note);
								subtracted.set(sym, (subtracted.get(sym) ?? 0) + 1);
							}
					}
				}
				for (sym => count in noteSummary.counts)
					if (count > (subtracted.get(sym) ?? 0))
						typer.memberNotes.set(sym, true);
				if (carried != null)
					for (unit in noteSummary.waitingUnits) {
						if (typedAgain.exists(unit) || invalidated.exists(unit)
							|| (compiler.semantic.LambdaName.is(unit)
							&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit))))
							continue;
						var split = unit.findLast(">.");
						if (split == null || !carried.exists(unit.slice(unit.startIndex(), unit.indexAfter(split))))
							continue;
						var notes = units.get(unit);
						if (notes != null)
							for (note in notes)
								typer.memberNotes.set(SymbolTable.intern(note), true);
					}
				return;
			}
		}
		for (unit => notes in units) {
			if (typedAgain.exists(unit) || invalidated.exists(unit)
				|| (compiler.semantic.LambdaName.is(unit)
				&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit))))
				continue;
			var split = unit.findLast(">.");
			if (split != null && compiler.semantic.GeneratedNames.inOwnerSpecialization(unit)
				&& (carried == null || !carried.exists(unit.slice(unit.startIndex(), unit.indexAfter(split)))))
				continue;
			for (note in notes)
				typer.memberNotes.set(SymbolTable.intern(note), true);
		}
	}

	/**
	 * Seeds `memberNotes` from functions restored from disk (`StoredModules`) when a session restarted without an in-memory
	 * `ProgramUnitsMark.unitNotes`, skipping units selected or invalidated for this build and uncarried specialization members.
	 */
	static function seedRestoredMemberNotes(typer:ProgramTyper, forEach:(TypedFunction -> Void) -> Void,
			selected:Null<Map<String, Bool>>, carried:Null<Map<String, TypedClass>>):Void {
		var invalidated:Map<String, Bool> = typer.invalidatedUnits ?? [],
			typedAgain:Map<String, Bool> = selected ?? [],
			declarations = typer.demandDeclarations;
		function note(name:String):Void
			typer.memberNotes.set(SymbolTable.intern(name), true);
		forEach(fn -> {
			var unit = fn.name, origin = fn.origin;
			if (typedAgain.exists(unit) || invalidated.exists(unit)
				|| (compiler.semantic.LambdaName.is(unit)
				&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit)))
				|| (origin != null && fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Specialization
				&& typedAgain.exists(origin)))
				return;
			var owner = fn.physicalOwner;
			if (owner != null) {
				var carriedSpecs = carried;
				if (carriedSpecs == null || !carriedSpecs.exists(owner))
					return;
			}
			SpecializationMembers.notesOfFunction(fn, declarations, note);
		});
	}

	/**
	 * Reads what the code this build typed since the last read reaches of owner specializations' members into `memberNotes`: its
	 * functions, the generated ones, the adapters' methods and the classes' static initializers. Code an earlier build typed as
	 * it is gave its notes to `memberNotes` when `skipsKept` (`seedMemberNotes`), and is not read again, but for the members of
	 * owner specializations, which are read as they are kept; without those notes, all of it is read.
	 */
	static function readMemberNotes(typer:ProgramTyper, typedClasses:Array<TypedClass>,
			typedFunctions:Array<TypedFunction>, generated:Array<Map<String, TypedFunction>>,
			adapters:SymbolMap<TypedClass>, skipsKept:Bool):Void {
		var keptFn = typer.keptFunction, declarations = typer.demandDeclarations;
		function note(name:String):Void
			typer.memberNotes.set(SymbolTable.intern(name), true);
		var unread:Array<TypedFunction> = [];
		while (typer.memberWalked < typedFunctions.length) {
			var fn = typedFunctions[typer.memberWalked++];
			if (!skipsKept || fn.physicalOwner != null
				|| !(typer.keptSpecializationMethods.exists(fn.name) || (keptFn != null && keptFn(fn.name) == fn)))
				unread.push(fn);
		}
		for (name in ReachedNames.of(unread,
			(fn, noted, _) -> SpecializationMembers.notesOfFunction(fn, declarations, noted)).noted.keys())
			note(name);
		for (made in generated)
			for (name => fn in made) {
				var nameSym = SymbolTable.intern(name);
				if (!typer.memberWalkedGenerated.exists(nameSym)) {
					typer.memberWalkedGenerated.set(nameSym, true);
					if (!skipsKept || !(typer.declarationsKept && keptFn != null && keptFn(fn.name) != null))
						SpecializationMembers.notesOfFunction(fn, declarations, note);
				}
			}
		for (nameSym => adapter in adapters)
			if (!typer.memberWalkedGenerated.exists(nameSym)) {
				typer.memberWalkedGenerated.set(nameSym, true);
				for (method in adapter.methods)
					SpecializationMembers.notesOfFunction(method, declarations, note);
			}
		var previous = typer.previousClasses;
		while (typer.memberClassesWalked < typedClasses.length) {
			var typed = typedClasses[typer.memberClassesWalked++];
			if (skipsKept && previous != null && previous.get(typed.name) == typed)
				continue;
			for (field in typed.fields) {
				var initializer = field.initializer;
				if (field.isStatic && initializer != null)
					SpecializationMembers.notesOfInitializer(initializer, declarations, note);
			}
		}
	}

	/** Whether code this build typed has not been read for `memberNotes` yet (`readMemberNotes`). */
	static function membersPending(typer:ProgramTyper, typedClasses:Array<TypedClass>,
			typedFunctions:Array<TypedFunction>, generated:Array<Map<String, TypedFunction>>,
			adapters:SymbolMap<TypedClass>):Bool {
		if (typer.demandOwners.isEmpty())
			return false;
		if (typer.memberWalked < typedFunctions.length || typer.memberClassesWalked < typedClasses.length)
			return true;
		for (made in generated)
			for (name in made.keys()) {
				var nameSym = SymbolTable.known(name);
				if (nameSym.isNone() || !typer.memberWalkedGenerated.exists(nameSym))
					return true;
			}
		for (nameSym in adapters.keys())
			if (!typer.memberWalkedGenerated.exists(nameSym))
				return true;
		return false;
	}

	/**
	 * Types the members of this build's owner specializations that the code typed so far reaches and that they do not have yet
	 * (`SpecializationMembers`), and gives each specialization its members in declaration order; true when it typed one.
	 */
	static function typeDemandedMembers(typer:ProgramTyper, typedClasses:Array<TypedClass>,
			typedFunctions:Array<TypedFunction>, generated:Array<Map<String, TypedFunction>>,
			adapters:SymbolMap<TypedClass>,
			ownerSpecializations:Array<RetainedFromPrevious.OwnerSpecialization>):Bool {
		if (typer.demandOwners.isEmpty())
			return false;
		readMemberNotes(typer, typedClasses, typedFunctions, generated, adapters,
			typer.keptFunction != null && typer.memberNotesSeeded);
		var typedAny = false,
			names = [for (sym in typer.demandOwners.keys()) sym.name()];
		std.Comparison.sort(names);
		for (name in names) {
			var owner = typer.demandOwners.get(SymbolTable.intern(name));
			if (owner == null)
				continue;
			var declaration = owner.declaration,
				made = new SymbolMap<TypedFunction>(),
				madeList:Array<TypedFunction> = [],
				outputs:Array<{name:String, output:TypingOutput}> = [],
				cacheable = true;
			for (method in declaration.methods) {
				var methodSym = SymbolTable.intern(method.name);
				if (method.isStatic || owner.members.exists(methodSym) || method.isExtern == true
					|| BodyTyper.isGeneric(method) || !memberWanted(typer, declaration, method, name))
					continue;
				var typed = typeOwnerMember(typer, owner, method);
				made.set(methodSym, typed.fn);
				madeList.push(typed.fn);
				owner.members.set(methodSym, true);
				var output = typed.output;
				if (output != null)
					outputs.push({name: typed.fn.name, output: output});
				if (!typed.cacheable)
					cacheable = false;
			}
			if (madeList.length == 0)
				continue;
			typedAny = true;
			var current = typedClasses[owner.index],
				methods:Array<TypedFunction> = [],
				existing = new SymbolMap<TypedFunction>(),
				placed = new SymbolMap<Bool>();
			for (fn in current.methods)
				existing.set(SymbolTable.intern(fn.name), fn);
			for (method in declaration.methods) {
				var fn = made.get(SymbolTable.intern(method.name));
				if (fn == null) {
					var existingSym = SymbolTable.known(name + "." + method.name);
					if (!existingSym.isNone())
						fn = existing.get(existingSym);
				}
				if (fn != null) {
					var fnSym = SymbolTable.intern(fn.name);
					if (!placed.exists(fnSym)) {
						placed.set(fnSym, true);
						methods.push(fn);
					}
				}
			}
			for (fn in current.methods) {
				var fnSym = SymbolTable.known(fn.name);
				if (fnSym.isNone() || !placed.exists(fnSym))
					methods.push(fn);
			}
			var replaced = SpecializationMembers.withMethods(current, methods);
			typedClasses[owner.index] = replaced;
			for (fn in madeList) {
				typedFunctions.push(fn);
				typer.assembler.registerFunction(fn);
			}
			if (owner.record >= 0) {
				var record = ownerSpecializations[owner.record], recordOutputs = record.methodOutputs;
				// One whose members' typing cannot be kept is completed again by the next build (`completeOwner`).
				ownerSpecializations[owner.record] = {
					typed: replaced,
					output: cacheable ? record.output : null,
					methodOutputs: cacheable && recordOutputs != null ? recordOutputs.concat(outputs) : null,
					registration: cacheable ? typer.assembler.registerSpecialization(replaced, null) : null
				};
			}
		}
		return typedAny;
	}

	/** Types member `method` of owner specialization `owner` in a unit of its own, as `completeOwner` types each member. */
	static function typeOwnerMember(typer:ProgramTyper, owner:DemandOwner, method:AstFunction):{
		fn:TypedFunction,
		output:Null<TypingOutput>,
		cacheable:Bool
	} {
		var session = typer.session,
			declaration = owner.declaration,
			request = session.representation.withSubstitutions(owner.request),
			methodName = request.name + "." + method.name,
			keyPaths = session.keyPathDefinitionCount(),
			unit = session.beginUnit(),
			typed:TypedFunction;
		try {
			typed = (declaration.typeParameters.length > 0
				&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0)
				? ProgramBodyTyping.elaboratedMethod(typer.bodyTyper, declaration.name, method, request.substitutions,
				request)
				: typer.bodyTyper.typeFunction(method, declaration.name, method.isStatic, request.substitutions,
				methodName, null, request.name, request.typeArguments);
		} catch (error:Exception) {
			session.endUnit(unit);
			throw error;
		}
		session.endUnit(unit);
		var cacheable = session.keyPathDefinitionCount() == keyPaths;
		if (unit.isEmpty())
			return {fn: typed, output: null, cacheable: cacheable};
		session.mergeUnits([unit]);
		return {fn: typed, output: cacheable ? unit : null, cacheable: cacheable};
	}

	/**
	 * The generic class `name` as the program has it now, not the declaration the index validated: its specializations are made
	 * from its current methods, by which their bodies are typed and their inferred signatures are found (`DeclarationKeys`).
	 */
	static function ownerDeclaration(typer:ProgramTyper, name:String):Null<AstClass> {
		var declaration = typer.session.classDecls.entry(name), program = typer.typedProgram;
		return declaration == null || program == null ? declaration : program.currentClass(declaration);
	}

	/**
	 * The shape of the owner specialization `request`, typed when the owner is first requested: its fields' types, base, interfaces
	 * and method signatures, without initializers or bodies, which the drain types later (ADR 0036).
	 */
	static function typeOwnerShape(typer:ProgramTyper, request:GenericOwnerRepresentation):TypedClass {
		// A kept specialization is its own shape; typing the shape again would write its unit's record over the one that typed it.
		var kept = ProgramTyperReuse.keptSpecialization(typer.retained, request);
		if (kept != null)
			return kept.typed;
		final declaration = ownerDeclaration(typer, request.origin);
		if (declaration == null)
			throw new InternalError('Missing generic owner declaration "${request.origin}"');
		return typer.session.typeOwnerShape(request.name, declaration,
			() -> typer.typeClass(declaration, null, true, request));
	}

	/**
	 * Whether the previous build's shape, fields, initializers and method signatures for owner specialization `request` still
	 * hold, so only invalidated methods need to be retyped while unchanged methods keep their previous `TypedFunction` and
	 * `TypingOutput`.
	 */
	static function canReuseOwnerShape(typer:ProgramTyper, declaration:AstClass,
			request:GenericOwnerRepresentation,
			previous:Null<RetainedFromPrevious.OwnerSpecialization>):Bool {
		if (previous == null || previous.output == null || previous.methodOutputs == null
			|| previous.typed.specializationOrigin != request.origin || typer.invalidatedUnits == null)
			return false;
		var recorder = typer.session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			ownerRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
				request.name));
		if (ownerRecord == null)
			return false;
		var methodUnits:Map<Int, Bool> = [];
		for (method in previous.typed.methods) {
			var id = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, method.name);
			if (id >= 0)
				methodUnits.set(id, true);
		}
		var methodBodies:Map<Int, Bool> = [];
		for (method in declaration.methods)
			if (!method.isStatic) {
				var id = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Body,
					declaration.name + "." + method.name);
				if (id >= 0)
					methodBodies.set(id, true);
			}
		for (i in 0...ownerRecord.readCount) {
			var fact = ownerRecord.readAt(i);
			if (methodUnits.exists(fact) || methodBodies.exists(fact))
				continue;
			if (facts.latestChange(fact) > ownerRecord.revision)
				return false;
		}
		return true;
	}

	/**
	 * Whether `previous` and `shape` have compatible class headers/representations for reusing unchanged specialized methods
	 * even when `canReuseOwnerShape` was false (e.g. a private field or method was added/removed on the generic class).
	 */
	static function compatibleOwnerForMethodReuse(previous:TypedClass, shape:TypedClass):Bool {
		if (previous.name != shape.name || previous.specializationOrigin != shape.specializationOrigin
			|| previous.base != shape.base || previous.isValue != shape.isValue || previous.isFlat != shape.isFlat
			|| previous.isPortable != shape.isPortable || previous.isNativeValue != shape.isNativeValue
			|| previous.isNullSafe != shape.isNullSafe
			|| previous.interfaces.length != shape.interfaces.length)
			return false;
		for (i in 0...shape.interfaces.length)
			if (previous.interfaces[i] != shape.interfaces[i])
				return false;
		var leftStorage = previous.erasedStorage, rightStorage = shape.erasedStorage;
		if ((leftStorage == null) != (rightStorage == null))
			return false;
		if (leftStorage != null && rightStorage != null) {
			if (leftStorage.parameters.length != rightStorage.parameters.length
				|| leftStorage.arrays.length != rightStorage.arrays.length
				|| leftStorage.baseArguments.length != rightStorage.baseArguments.length)
				return false;
			for (i in 0...leftStorage.parameters.length)
				if (leftStorage.parameters[i] != rightStorage.parameters[i])
					return false;
			for (i in 0...leftStorage.arrays.length)
				if (leftStorage.arrays[i].field != rightStorage.arrays[i].field
					|| !TypeRelations.equals(leftStorage.arrays[i].element, rightStorage.arrays[i].element))
					return false;
			for (i in 0...leftStorage.baseArguments.length)
				if (!TypeRelations.equals(leftStorage.baseArguments[i], rightStorage.baseArguments[i]))
					return false;
		}
		return true;
	}

	/**
	 * Whether `prevFields` and `nextFields` have the exact same non-static initialized fields (same names, types, and unchanged
	 * `Initializer` facts since the constructor's last typing) so a specialized constructor need not be retyped when only
	 * an uninitialized field or unrelated method changed.
	 */
	static function sameInstanceInitializers(session:TypingSession, prevFields:Array<TypedField>,
			nextFields:Array<TypedField>, originName:String, ctorName:String):Bool {
		var recorder = session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			ctorRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, ctorName));
		if (ctorRecord == null)
			return false;
		var pi = 0, ni = 0;
		while (true) {
			while (pi < prevFields.length && (prevFields[pi].isStatic || prevFields[pi].initializer == null))
				pi++;
			while (ni < nextFields.length && (nextFields[ni].isStatic || nextFields[ni].initializer == null))
				ni++;
			var pDone = pi >= prevFields.length, nDone = ni >= nextFields.length;
			if (pDone || nDone)
				return pDone == nDone;
			var pf = prevFields[pi++], nf = nextFields[ni++];
			if (pf.name != nf.name || !TypeRelations.equals(pf.type, nf.type))
				return false;
			var initFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Initializer, originName,
				nf.name);
			if (facts.latestChange(initFact) > ctorRecord.revision)
				return false;
		}
	}

	/** Whether specialized method `methodName` (from `originName.memberName`) can be reused unchanged from the previous build. */
	static function canReuseOwnerMethod(typer:ProgramTyper, originName:String, memberName:String,
			methodName:String):Bool {
		var invalidatedUnits = typer.invalidatedUnits;
		if (invalidatedUnits == null || invalidatedUnits.exists(methodName))
			return false;
		var recorder = typer.session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			methodRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
				methodName));
		if (methodRecord == null || facts.firstChanged(methodRecord) >= 0)
			return false;
		var bodyFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Body, originName, memberName),
			sigFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Signature, originName, memberName);
		return facts.latestChange(bodyFact) <= methodRecord.revision
			&& facts.latestChange(sigFact) <= methodRecord.revision;
	}

	static function completeOwnerFields(typer:ProgramTyper, declaration:AstClass,
			request:GenericOwnerRepresentation, shape:TypedClass):Array<TypedField> {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			substitutions = request.substitutions,
			declaredFields = [for (field in declaration.fields) field.name => field],
			fields:Array<TypedField> = [];
		for (field in shape.fields) {
			var declared = declaredFields.get(field.name),
				parsedInitializer = declared == null ? null : declared.initializer;
			if (declared == null || parsedInitializer == null || field.isDynamicMethod == true) {
				fields.push(field);
				continue;
			}
			var initializer:TypedBody, warnings:Array<Diagnostic>;
			// A specialization for a constrained parameter is typed for its arguments, as its methods are (ADR 0032).
			if (!field.isStatic
				&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0) {
				var typed = ProgramBodyTyping.elaboratedInitializer(typer, declaration, declared,
					UnitKind.initializer(request.name, field.name), substitutions,
					session.declarations.types.fieldType(declaration.name, declared,
					BodyTyper.declarationTypeSubstitutions(declaration.name, declaration.typeParameters)), _ -> {});
				initializer = typed.initializer;
				warnings = typed.warnings;
			} else {
				var initializerContext = bodyTyper.enterBody(UnitKind.initializer(request.name, field.name),
					substitutions, declaration.name),
					scope = new Scope();
				initializerContext.memberInitializer = !field.isStatic;
				if (!field.isStatic)
					scope.defineReceiver(session.representation.receiverType(declaration.name, substitutions),
						field.span);
				initializer = bodyTyper.typeFieldInitializer(declared, scope, field.type,
					ProgramBodyTyping.initializerLabel(declaration, declared));
				bodyTyper.leaveBody(initializerContext);
				warnings = initializerContext.warnings;
			}
			fields.push({
				name: field.name,
				metadata: field.metadata,
				type: field.type,
				initializer: initializer,
				inlineValue: field.inlineValue,
				readAccess: field.readAccess,
				writeAccess: field.writeAccess,
				isStatic: field.isStatic,
				isInline: field.isInline,
				isFinal: field.isFinal,
				span: field.span,
				nullSafetyOff: field.nullSafetyOff,
				warnings: warnings
			});
		}
		return fields;
	}

	/**
	 * The owner specialization `request` as the drain types it: its shape (`typeOwnerShape`), made now if this build has not asked
	 * for it, with its fields' initializers and its methods' bodies. Each method is typed in its own `TypingOutput`, so when only
	 * some methods are invalidated, unchanged methods are reused from `previous` along with their outputs. On a thread of an
	 * `OwnerBatch`, `worker` has the shape, and takes each output for the main thread to merge.
	 */
	static function completeOwner(typer:ProgramTyper, declaration:AstClass,
			request:GenericOwnerRepresentation,
			previous:Null<RetainedFromPrevious.OwnerSpecialization>,
			previousAliases:Null<Map<String, Array<String>>>,
			?worker:OwnerWork):RetainedFromPrevious.OwnerSpecialization {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			canReuseShape = previousAliases != null && canReuseOwnerShape(typer, declaration, request, previous);
		var shape:TypedClass, fields:Array<TypedField>, shapeOutput:Null<TypingOutput>;
		var prevOutput = previous == null ? null : previous.output;
		if (canReuseShape && previous != null && prevOutput != null && previousAliases != null) {
			typer.requiredTypes().requestOwnerShape(request);
			shape = previous.typed;
			fields = previous.typed.fields;
			shapeOutput = prevOutput;
			session.keepTypingOutput(prevOutput, previousAliases);
		} else {
			var shapeKeyPaths = session.keyPathDefinitionCount(),
				shapeUnit = session.beginUnit();
			try {
				if (worker == null)
					typer.requiredTypes().requestOwnerShape(request);
				var madeShape = worker == null ? typer.requiredTypes().ownerShape(request.name) : worker.shape;
				if (madeShape == null)
					throw new InternalError('No shape was made for owner specialization "${request.name}"');
				shape = madeShape;
				fields = completeOwnerFields(typer, declaration, request, shape);
			} catch (error:Exception) {
				session.endUnit(shapeUnit);
				throw error;
			}
			session.endUnit(shapeUnit);
			if (worker != null)
				worker.take(session, shapeUnit, null);
			else
				session.mergeUnits([shapeUnit]);
			shapeOutput = session.keyPathDefinitionCount() == shapeKeyPaths ? shapeUnit : null;
		}
		var instanceInitializers:Array<TypedField> = [];
		for (field in fields)
			if (!field.isStatic && field.initializer != null)
				instanceInitializers.push(field);
		var prevMethods:Null<SymbolMap<TypedFunction>> = null,
			prevOutputs:Null<SymbolMap<TypingOutput>> = null;
		var prevMethodOutputs = previous == null ? null : previous.methodOutputs;
		var canReuseCtor = canReuseShape;
		var canReuseMethods = previousAliases != null && previous != null && prevMethodOutputs != null
			&& (canReuseShape || compatibleOwnerForMethodReuse(previous.typed, shape));
		if (canReuseMethods && previous != null && prevMethodOutputs != null) {
			if (!canReuseCtor)
				canReuseCtor = sameInstanceInitializers(session, previous.typed.fields, fields, declaration.name,
					request.name + ".new");
			var methodsMap = new SymbolMap<TypedFunction>(), outputsMap = new SymbolMap<TypingOutput>();
			for (m in previous.typed.methods)
				methodsMap.set(SymbolTable.intern(m.name), m);
			for (entry in prevMethodOutputs)
				outputsMap.set(SymbolTable.intern(entry.name), entry.output);
			prevMethods = methodsMap;
			prevOutputs = outputsMap;
		}
		var typedMethods:Array<TypedFunction> = [],
			methodOutputs:Array<{name:String, output:TypingOutput}> = [],
			allMethodsCacheable = true,
			hasConstructor = false,
			substitutions = request.substitutions,
			onDemand = demandsMembers(typer, declaration);
		for (method in declaration.methods) {
			if (method.isStatic)
				continue;
			var genericDynamic = BodyTyper.isGeneric(method)
				&& DynamicMethods.isDynamic(session, method, declaration.name);
			if ((BodyTyper.isGeneric(method) && !genericDynamic) || method.isExtern == true)
				continue;
			if (method.name == "new")
				hasConstructor = true;
			if (onDemand && !memberWanted(typer, declaration, method, request.name))
				continue;
			var methodName = request.name + "." + method.name,
				methodNameSym = (prevMethods == null
					&& prevOutputs == null) ? SymbolId.NONE : SymbolTable.known(methodName),
				prevMethod = prevMethods == null || methodNameSym.isNone() ? null : prevMethods.get(methodNameSym),
				prevOut = prevOutputs == null || methodNameSym.isNone() ? null : prevOutputs.get(methodNameSym);
			if (prevMethod != null && previousAliases != null
				&& (method.name != "new" || canReuseCtor)
				&& canReuseOwnerMethod(typer, declaration.name, method.name, methodName)
				&& compiler.ir.IrPosition.ofSpan(prevMethod.span) == compiler.ir.IrPosition.ofSpan(method.span)) {
				typedMethods.push(prevMethod);
				typer.keptSpecializationMethods.set(prevMethod.name, true);
				if (prevOut != null) {
					for (index in 0...prevOut.closureConversion.generatedFunctionCount())
						typer.keptSpecializationMethods.set(prevOut.closureConversion.generatedFunction(index).name,
							true);
					session.keepTypingOutput(prevOut, previousAliases);
					methodOutputs.push({name: prevMethod.name, output: prevOut});
				}
				continue;
			}
			var methodKeyPaths = session.keyPathDefinitionCount(),
				methodUnit = if (typer.scratchOwnerMethodUnit != null) {
					var reused = typer.scratchOwnerMethodUnit;
					typer.scratchOwnerMethodUnit = null;
					session.beginUnitWith(reused);
				} else session.beginUnit(),
					typedMethod:TypedFunction;
			try {
				var physical = genericDynamic ? DynamicMethods.eraseParameters(method, substitutions) : substitutions;
				typedMethod = if (genericDynamic || (declaration.typeParameters.length > 0
					&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0))
					ProgramBodyTyping.elaboratedMethod(bodyTyper, declaration.name, method, physical, request);
				else
					bodyTyper.typeFunction(method, declaration.name, method.isStatic, physical, methodName, null,
						request.name, request.typeArguments);
				if (method.name == "new" && instanceInitializers.length > 0
					&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
					typedMethod = ProgramBodyTyping.prependInstanceInitializers(bodyTyper, typedMethod,
						declaration.name, instanceInitializers,
						session.representation.receiverType(declaration.name, substitutions));
			} catch (error:Exception) {
				session.endUnit(methodUnit);
				throw error;
			}
			session.endUnit(methodUnit);
			typedMethods.push(typedMethod);
			var cacheableMethod = session.keyPathDefinitionCount() == methodKeyPaths;
			if (!cacheableMethod)
				allMethodsCacheable = false;
			if (methodUnit.isEmpty()) {
				typer.scratchOwnerMethodUnit = methodUnit;
				if (worker != null)
					worker.take(session, null, typedMethod.name);
			} else {
				if (worker != null)
					worker.take(session, methodUnit, typedMethod.name);
				else
					session.mergeUnits([methodUnit]);
				if (cacheableMethod)
					methodOutputs.push({name: typedMethod.name, output: methodUnit});
			}
		}
		if (!hasConstructor && instanceInitializers.length > 0) {
			var synthName = request.name + ".new",
				prevSynth = canReuseCtor && prevMethods != null ? prevMethods.get(SymbolTable.intern(synthName)) : null;
			if (prevSynth != null && (typer.invalidatedUnits == null || !typer.invalidatedUnits.exists(synthName))) {
				typedMethods.push(prevSynth);
				typer.keptSpecializationMethods.set(prevSynth.name, true);
			} else {
				var initBody = ProgramBodyTyping.instanceInitializerBody(bodyTyper, instanceInitializers,
					declaration.name, session.representation.receiverType(declaration.name, substitutions));
				typedMethods.push({
					name: synthName,
					role: GenericFunction,
					origin: declaration.name + ".new",
					originKind: compiler.types.TypedAst.FunctionOriginKind.Specialization,
					typeArguments: request.typeArguments,
					owner: declaration.name,
					physicalOwner: request.name,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: declaration.span,
					warnings: []
				});
			}
		}
		var typed:TypedClass = {
			name: shape.name,
			genericParameters: shape.genericParameters,
			specializationOrigin: shape.specializationOrigin,
			specializationArguments: shape.specializationArguments,
			isValue: shape.isValue,
			isFlat: shape.isFlat,
			isPortable: shape.isPortable,
			isNativeValue: shape.isNativeValue,
			isNullSafe: shape.isNullSafe,
			nativeLayouts: shape.nativeLayouts,
			base: shape.base,
			erasedStorage: shape.erasedStorage,
			interfaces: shape.interfaces,
			fields: fields,
			methods: typedMethods,
			span: shape.span
		};
		var cacheable = shapeOutput != null && allMethodsCacheable;
		return {
			typed: typed,
			output: cacheable ? shapeOutput : null,
			methodOutputs: cacheable ? methodOutputs : null
		};
	}

	/**
	 * What the class `classDecl`, whose fields are typed as `fields`, does not say of its arrays (`TypedErasedStorage`), or null when
	 * it says all; `own` maps its type parameters to themselves. A `final` field is left out: an array in one is checked where it is
	 * read, so that an iterator or a view of an array carries no more than its array.
	 */
	static function erasedStorage(session:TypingSession, classDecl:AstClass, fields:Array<TypedField>,
			own:Map<String, CompilerType>):Null<TypedErasedStorage> {
		var arrays:Array<{field:String, element:CompilerType}> = [],
			baseArguments:Array<CompilerType> = [],
			base = classDecl.base;
		if (classDecl.typeParameters.length > 0)
			for (field in classDecl.fields) {
				if (field.isStatic || field.isFinal)
					continue;
				var typed = fields.find(entry -> entry.name == field.name),
					held = typed == null ? null : arrayElement(typed.type);
				if (held == null || !holdsErased(held))
					continue;
				var element = arrayElement(session.declarations.types.fieldType(classDecl.name, field, own));
				if (element != null && !holdsErased(element))
					arrays.push({field: field.name, element: element});
			}
		if (base != null)
			switch session.declarations.resolve(base, classDecl.span, own) {
				case TInstance(NominalKind.Class, _, arguments):
					baseArguments = arguments;
				default:
			}
		return arrays.length == 0 && baseArguments.length == 0 ? null : {
			parameters: classDecl.typeParameters,
			arrays: arrays,
			baseArguments: baseArguments
		};
	}

	/** The element type of the array `type`, or null when it is not one. */
	static function arrayElement(type:CompilerType):Null<CompilerType>
		return switch TypeRelations.abstractRepresentation(type) {
			case TArray(element): element;
			case TNullable(inner): arrayElement(inner);
			default: null;
		};

	/** Whether an element type is held as a `Dynamic`, or as an array of such. */
	static function holdsErased(element:CompilerType):Bool {
		var nested = arrayElement(element);
		return nested != null ? holdsErased(nested) : switch element {
			case TDynamic: true;
			default: compiler.semantic.GenericSpecializationPolicy.isSharedReferenceType(element);
		};
	}

	/**
	 * The name of the class `classDecl` extends, asked for as a generic owner specialization when its base is one (`class
	 * Stream extends Source<Failure>`), so its inherited methods are built at those arguments; null without a base.
	 */
	static function requestBaseOwner(session:TypingSession, classDecl:AstClass,
			substitutions:Map<String, CompilerType>):Null<String> {
		var parsedBase = classDecl.base;
		if (parsedBase == null)
			return null;
		var baseType = session.declarations.resolve(parsedBase, classDecl.span, substitutions);
		if (session.declarations.isToleratedSupertype(parsedBase, baseType))
			return null;
		var baseSpecialization = session.representation.genericOwner(baseType);
		return baseSpecialization != null ? baseSpecialization.name : BodyTyper.inheritanceName(parsedBase);
	}
}
