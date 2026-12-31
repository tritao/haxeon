package compiler.types.typing;

import compiler.core.StdlibNames;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.typing.calls.DefaultArguments;
import compiler.types.typing.generators.ValueEqualityGenerator;

/** Cached non-empty registration indices so pure body edits skip re-walking thousands of empty kept declarations. */
typedef KeptRegistrationSummary = {
	final classes:Array<TypedClass>;
	final interfaces:Array<TypedInterface>;
	final enums:Array<TypedEnum>;
	final natives:Array<TypedNative>;
	final activeClassIndices:Array<Int>;
	final activeInterfaceIndices:Array<Int>;
	final activeEnumIndices:Array<Int>;
	final reflectedClassIndices:Array<Int>;
}

/** Registers final anonymous types and assembles the typed program value. */
class TypedProgramAssembler {
	/** A diagnostics-only check retains the edges used by ReachedBodies and SpecializationMembers. */
	public var discardBodies = false;

	final session:TypingSession;

	public function new(session:TypingSession)
		this.session = session;

	/** The name the natives' uses are kept under, which no declaration has. */
	static inline final NATIVES = "$natives";

	/** The name the non-generic aliases' structure uses are kept under, keyed on the cached natives array identity. */
	static inline final ALIASES = "$aliases";

	/** The uses an earlier build made of a declaration, by its name, or null; see `KeptDeclarations.typeUses`. */
	var keptUses:Null<(String) -> Null<ProgramTypeUses>> = null;

	/** Keeps the uses this build registered for a declaration, by its name. */
	var keepUses:Null<(String, ProgramTypeUses) -> Void> = null;

	/** `--check-reuse`: kept uses are made again and compared. */
	var checkUses = false;

	/** Settled `ProgramTypeUses` recorded this build per class name (`registerClass`), used to fast-skip reflection scans. */
	final usesByClass:Map<String, ProgramTypeUses> = [];

	/** Settled `ProgramTypeUses` recorded this build for `typedNatives`. */
	var cachedNativesUses:Null<ProgramTypeUses> = null;

	public var activeClassIndices:Null<Array<Int>> = null;
	public var activeInterfaceIndices:Null<Array<Int>> = null;
	public var activeEnumIndices:Null<Array<Int>> = null;
	var trackingActive = false;

	public function beginRegistrationTracking():Void {
		trackingActive = true;
		activeClassIndices = [];
		activeInterfaceIndices = [];
		activeEnumIndices = [];
	}

	public function endRegistrationTracking():Void
		trackingActive = false;

	public function bindKeptUses(kept:Null<(String) -> Null<ProgramTypeUses>>,
			keep:Null<(String, ProgramTypeUses) -> Void>,
			check:Bool):Void {
		keptUses = kept;
		keepUses = keep;
		checkUses = check;
		usesByClass.clear();
		cachedNativesUses = null;
	}

	/** Settled uses of `className` matching `fields` if available and settled; null when unknown or open. */
	public function settledClassUses(className:String, ?fields:Any):Null<ProgramTypeUses> {
		if (checkUses)
			return null;
		var uses = usesByClass.get(className);
		if (uses != null)
			return uses;
		var find = keptUses;
		if (find != null && fields != null) {
			var prev = find(className);
			if (prev != null && prev.settled && prev.source == fields)
				return prev;
		}
		return null;
	}

	/** Settled uses of `typedNatives` matching `natives` by identity; null when unknown or open. */
	public function settledNativesUses(natives:Array<TypedNative>):Null<ProgramTypeUses> {
		var uses = checkUses ? null : cachedNativesUses;
		return uses != null && uses.source == natives && uses.settled ? uses : null;
	}

	/**
	 * Registers what the signatures of `functions` and the types of the declarations reach: the structures, enum specializations and
	 * generic owners (`ProgramTypeUses`). A declaration's uses are made once and kept while it is the same object; a function's
	 * structures are its unit's (`structureUnit`), recorded when its uses are made, so a kept function's stay in its module's
	 * record. The natives are
	 * one declaration: their array is the program's while no declaration changes, and they have no origin.
	 */
	/**
	 * The unit whose record keeps the structures function `name`'s signature meets: the function, unless it is made only as part of
	 * another unit's typing. A lambda is part of the function it is written in, as its body's structures are
	 * (`TypingSession.recordAnonymousUse`), and a dispatch entry part of the function it fills defaults for. Their structures go
	 * with that unit's, which a build typing it again replaces whole: under their own names they would be kept, and added to,
	 * after the signature that met them changed.
	 */
	static function structureUnit(name:String):String
		return compiler.semantic.LambdaName.outermost(DefaultArguments.dispatchTarget(name) ?? name);

	/**
	 * Registers what non-generic `aliases` reach (`ProgramTypeUses`), kept across builds while `source` (the cached declarations'
	 * identity) is unchanged. Every structure an alias reaches is an object of the program whose fields are lowered, so the
	 * maps, generic owners and enum specializations its fields hold are registered with it, used or not.
	 */
	public function registerAliasTypes(aliases:Array<compiler.syntax.Ast.AstTypeAlias>, source:Any,
			lower:(compiler.syntax.Ast.AstType, compiler.core.Source.SourceSpan) -> CompilerType):Void {
		if (aliases.length == 0)
			return;
		var keptUses = kept(ALIASES, source), uses = keptUses;
		if (uses == null || checkUses) {
			var made:Null<ProgramTypeUses> = null;
			for (alias in aliases)
				if (alias.typeParameters.length == 0)
					made = ProgramTypeUses.add(session, made, lower(alias.type, alias.span));
			uses = keptOrMade(ALIASES, source, keptUses, made ?? ProgramTypeUses.empty(), true);
		}
		if (uses != null)
			uses.register(session, null, checkUses);
	}

	/** The uses of `fn`'s signature, and the maps its body holds, or null for none. */
	public static function functionUses(session:TypingSession, fn:TypedFunction):Null<ProgramTypeUses> {
		var made:Null<ProgramTypeUses> = null, body = fn.body;
		for (argument in fn.arguments)
			made = ProgramTypeUses.add(session, made, argument.type);
		made = ProgramTypeUses.add(session, made, fn.result);
		if (body != null)
			for (type in body.types)
				made = ProgramTypeUses.addBodyMaps(session, made, type);
		return made;
	}

	/**
	 * Registers the uses of `fn`'s signature; returns them, or null when it has none to keep. With `isRead`, `read` is what
	 * `functionUses` gave for it.
	 */
	public function registerFunction(fn:TypedFunction, isRead:Bool = false,
			?read:ProgramTypeUses):Null<ProgramTypeUses> {
		// Only a generated class's method is registered again as the same function (a generic owner's specialization a build
		// keeps); the uses of any other would be kept for nothing.
		var keeps = fn.physicalOwner != null,
			kept = keeps ? kept(fn.name, fn) : null,
			uses = kept,
			body = fn.body;
		// A body a build let go of (`releasedReaches`) is not read again: what it gave is what was kept of it.
		if (uses == null || (checkUses && (body != null || fn.releasedReaches == null))) {
			var made = isRead ? read : functionUses(session, fn);
			uses = keptOrMade(fn.name, fn, kept, made, keeps);
			var structures = made == null ? null : made.structures;
			if (kept == null && structures != null)
				for (structure in structures)
					session.programOutput.records.recordAnonymousUse(structureUnit(fn.name), structure.name,
						structure.fields);
		}
		if (uses != null)
			uses.register(session, fn.name, checkUses, keeps);
		if (discardBodies)
			keepReaches(fn);
		return uses;
	}

	/** Once functionUses has read the types, the remaining walks need only names and constructions. */
	public static function keepReaches(fn:TypedFunction):Void {
		if (fn.body != null) {
			fn.releasedReaches = compiler.types.TypedAst.TypedReaches.ofFunction(fn);
			compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
		}
	}

	/**
	 * Registers a generic owner's specialization: each of its methods, then its class. `kept` is what registering the same
	 * specialization gave an earlier build (`OwnerSpecialization.registration`): for the same `TypedClass` its uses are kept and
	 * registered again as they are, rather than each method's and the class's found again by name. Returns what this
	 * registration gave, to keep with the specialization; null when some of it is not settled, which a later build makes again.
	 * `read` is what `functionUses` gave for each method, when a thread read them.
	 */
	public function registerSpecialization(specialized:TypedClass,
			kept:Null<SpecializationRegistration>,
			?read:Array<Null<ProgramTypeUses>>):Null<SpecializationRegistration> {
		var methods = specialized.methods, origin = methods.length > 0 ? methods[0].name : null;
		if (kept != null && kept.typed == specialized && !checkUses) {
			for (index in 0...methods.length) {
				var uses = kept.methodUses[index];
				keepAgain(methods[index].name, uses);
				uses.register(session, methods[index].name, checkUses);
			}
			requestValueEquality(specialized, origin);
			keepAgain(specialized.name, kept.classUses);
			registerClassUses(specialized, kept.classUses);
			return kept;
		}
		var methodUses:Array<ProgramTypeUses> = [], settled = true;
		for (index in 0...methods.length) {
			var method = methods[index],
				uses = read == null ? registerFunction(method) : registerFunction(method, true, read[index]);
			// A registration keeps each method's uses again (`keepAgain`), which `registerFunction` does only with a physical owner.
			settled = settled && method.physicalOwner != null && uses != null && uses.settled;
			if (uses != null)
				methodUses.push(uses);
		}
		var classUses = registerClass(specialized, origin);
		var made = settled && classUses != null && classUses.settled
			? new SpecializationRegistration(specialized, methodUses, classUses) : null;
		if (kept != null && kept.typed == specialized && (made == null || !kept.same(made)))
			throw new compiler.core.InternalError('--check-reuse: the registration kept for specialization "${specialized.name}" '
				+ 'is not the one its methods and class give');
		return made;
	}

	/** Keeps `uses` for later builds under `name`, as finding them again (`kept`) does. */
	function keepAgain(name:String, uses:ProgramTypeUses):Void {
		var keep = keepUses;
		if (keep != null)
			keep(name, uses);
	}

	/** Registers `classDecl`'s value equality and the uses of its fields; returns those uses, or null when it has none. */
	public function registerClass(classDecl:TypedClass, ?fallbackOrigin:String, index:Int = -1):Null<ProgramTypeUses> {
		var origin = classDecl.methods.length > 0 ? classDecl.methods[0].name : fallbackOrigin;
		var isEquatableValue = requestValueEquality(classDecl, origin);
		var kept = kept(classDecl.name, classDecl.fields), uses = kept;
		if (uses == null || checkUses) {
			var made:Null<ProgramTypeUses> = null;
			for (field in classDecl.fields)
				made = ProgramTypeUses.add(session, made, field.type);
			uses = keptOrMade(classDecl.name, classDecl.fields, kept, made, true);
		}
		var activeClasses = activeClassIndices;
		if (trackingActive && activeClasses != null && index >= 0
			&& (isEquatableValue || (uses != null && !uses.isEmpty())))
			activeClasses.push(index);
		registerClassUses(classDecl, uses);
		return uses;
	}

	/**
	 * Asks for the value equality of `classDecl` when it is a value class, whose `origin` asks for it; returns whether it is one.
	 * A struct can reach Dynamic through reflection or a shape-erased generic owner, without any source-level conversion naming its
	 * concrete type: its declared conformance is registered with its runtime type, independently of which escape the source
	 * happened to use. Unused helpers are pruned.
	 */
	function requestValueEquality(classDecl:TypedClass, origin:Null<String>):Bool {
		var isEquatableValue = classDecl.isValue && !classDecl.isNativeValue && origin != null;
		if (isEquatableValue) {
			// A generic struct's own declaration is of its own type parameters, and stands for the layout its instantiations
			// share when they store no argument in place: its equality is asked for at that erased instantiation, every
			// type argument Dynamic, even when no source comparison names one. A specialization asks for its own.
			var genericParameters = classDecl.genericParameters;
			var type = TInstance(NominalKind.Class,
				DeclarationId.of(classDecl.specializationOrigin ?? classDecl.name),
				classDecl.specializationArguments
				?? (genericParameters == null ? [] : [for (_ in genericParameters) TDynamic]));
			if (!session.representation.containsTypeParameter(type, [])
				&& DeclaredConformance.has(session, type, StdlibNames.EQUATABLE))
				ValueEqualityGenerator.request(session, type, classDecl.span);
		}
		return isEquatableValue;
	}

	/** Registers the uses of `classDecl`'s fields, and keeps them for its reflection (`settledClassUses`). */
	function registerClassUses(classDecl:TypedClass, uses:Null<ProgramTypeUses>):Void {
		if (uses != null) {
			uses.register(session, RuntimeDependencyTracker.TYPE_ORIGIN_PREFIX
				+ (classDecl.specializationOrigin == null ? classDecl.name : classDecl.specializationOrigin),
				checkUses);
			if (uses.settled && uses.source == classDecl.fields)
				usesByClass.set(classDecl.name, uses);
		} else
			usesByClass.set(classDecl.name, ProgramTypeUses.empty().madeOf(classDecl.fields));
	}

	public function registerEnum(enumDecl:TypedEnum, index:Int = -1):Void {
		var kept = kept(enumDecl.name, enumDecl.cases), uses = kept;
		if (uses == null || checkUses) {
			var made:Null<ProgramTypeUses> = null;
			for (enumCase in enumDecl.cases)
				for (parameter in enumCase.params)
					made = ProgramTypeUses.add(session, made, parameter);
			uses = keptOrMade(enumDecl.name, enumDecl.cases, kept, made, true);
		}
		var activeEnums = activeEnumIndices;
		if (trackingActive && activeEnums != null && index >= 0 && uses != null && !uses.isEmpty())
			activeEnums.push(index);
		if (uses != null)
			uses.register(session, RuntimeDependencyTracker.TYPE_ORIGIN_PREFIX + enumDecl.name, checkUses);
	}

	public function registerInterface(interfaceDecl:TypedInterface, index:Int = -1):Void {
		var kept = kept(interfaceDecl.name, interfaceDecl.methods), uses = kept;
		if (uses == null || checkUses) {
			var made:Null<ProgramTypeUses> = null;
			for (method in interfaceDecl.methods) {
				for (argument in method.arguments)
					made = ProgramTypeUses.add(session, made, argument);
				made = ProgramTypeUses.add(session, made, method.result);
			}
			uses = keptOrMade(interfaceDecl.name, interfaceDecl.methods, kept, made, true);
		}
		var activeInterfaces = activeInterfaceIndices;
		if (trackingActive && activeInterfaces != null && index >= 0 && uses != null && !uses.isEmpty())
			activeInterfaces.push(index);
		if (uses != null)
			uses.register(session, RuntimeDependencyTracker.TYPE_ORIGIN_PREFIX + interfaceDecl.name, checkUses);
	}

	public function registerNatives(natives:Array<TypedNative>):Void {
		if (natives.length > 0) {
			var kept = kept(NATIVES, natives), uses = kept;
			if (uses == null || checkUses) {
				var made:Null<ProgramTypeUses> = null;
				for (native in natives) {
					for (argument in native.arguments)
						made = ProgramTypeUses.add(session, made, argument);
					made = ProgramTypeUses.add(session, made, native.result);
				}
				uses = keptOrMade(NATIVES, natives, kept, made, true);
			}
			if (uses != null) {
				uses.register(session, null, checkUses);
				if (uses.settled && uses.source == natives)
					cachedNativesUses = uses;
			} else
				cachedNativesUses = ProgramTypeUses.empty().madeOf(natives);
		}
	}

	/** `registerFunction` for each of `functions`, in order; many functions' types are read on the threads first. */
	public function registerFunctions(functions:Array<TypedFunction>):Void {
		var count = functions.length, threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (threads <= 1 || count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS) {
			for (fn in functions)
				registerFunction(fn);
			return;
		}
		var read:Array<Null<ProgramTypeUses>> = [];
		read.resize(count);
		compiler.core.Parallel.forEachWith(count, threads, () -> 0, (index, _) -> {
			var fn = functions[index];
			// A specialization's method can have uses an earlier build kept, which are not made again.
			if (fn.physicalOwner == null)
				read[index] = functionUses(session, fn);
		});
		for (index in 0...count)
			registerFunction(functions[index], functions[index].physicalOwner == null, read[index]);
	}

	public function registerProgramTypes(functions:Array<TypedFunction>, classes:Array<TypedClass>,
			interfaces:Array<TypedInterface>, enums:Array<TypedEnum>,
			natives:Array<TypedNative>):Void {
		registerFunctions(functions);
		var fallbackOrigin = functions.length > 0 ? functions[0].name : null;
		for (i in 0...classes.length)
			registerClass(classes[i], fallbackOrigin, i);
		for (i in 0...interfaces.length)
			registerInterface(interfaces[i], i);
		for (i in 0...enums.length)
			registerEnum(enums[i], i);
		registerNatives(natives);
	}

	/** The uses an earlier build made of `source`, kept again for this build. */
	function kept(name:String, source:Any):Null<ProgramTypeUses> {
		var find = keptUses, keep = keepUses;
		if (find == null || keep == null)
			return null;
		var uses = find(name);
		if (uses == null || uses.source != source)
			return null;
		keep(name, uses);
		return uses;
	}

	/**
	 * The `kept` uses of `name`, which `--check-reuse` holds to those `made` now of `source`, or else `made` (null for none), kept
	 * for later builds when `keeps` and typing has settled them.
	 */
	function keptOrMade(name:String, source:Any, kept:Null<ProgramTypeUses>, made:Null<ProgramTypeUses>,
			keeps:Bool):Null<ProgramTypeUses> {
		if (kept != null) {
			if (!ProgramTypeUses.same(kept, made))
				throw new compiler.core.InternalError('--check-reuse: the program type uses kept for "$name" are not those its types give');
			return kept;
		}
		var result = made;
		var keep = keepUses;
		if (keep != null && keeps) {
			if (made == null) {
				result = ProgramTypeUses.empty().madeOf(source);
				keep(name, result);
			} else if (made.settled)
				keep(name, made.madeOf(source));
		} else if (result == null && keeps)
			result = ProgramTypeUses.empty().madeOf(source);
		return result;
	}

	public function assemble(enums:Array<TypedEnum>, interfaces:Array<TypedInterface>, classes:Array<TypedClass>,
			functions:Array<TypedFunction>,
			natives:Array<TypedNative>, nativeTypeDescriptors:Array<NativeTypeDescriptorData>):TypedProgram {
		var lint = session.programOutput.records.lintFacts();
		return {
			nativeAbiTarget: session.nativeAbiTarget,
			genericOwnerAliases: session.representation.genericOwnerAliases(),
			nativeTypeDescriptors: nativeTypeDescriptors,
			enums: enums,
			interfaces: interfaces,
			classes: classes,
			functions: functions,
			closurePlan: session.programOutput.closureConversion.plan(),
			anonymousTypes: orderedAnonymousTypes(),
			openStructures: session.programOutput.records.allOpenedStructures(),
			natives: natives,
			unboundLocals: lint.unboundLocals.copy(),
			nonExceptionThrows: lint.nonExceptionThrows.copy(),
			lambdaTrailingValues: lint.lambdaTrailingValues.copy(),
			typedefMutations: lint.typedefMutations.copy(),
			discardedResults: lint.discardedResults.copy(),
			unclosedDisposables: lint.unclosedDisposables.copy(),
			mutexDeferReleases: lint.mutexDeferReleases.copy()
		};
	}

	public function runtimeDependencies():Array<{
		var functionName:String;
		var target:String;
	}>
		return session.runtimeDependencyTracker.ordered();

	function orderedAnonymousTypes():Array<compiler.types.TypedAst.TypedAnonymous> {
		var names = [for (name in session.anonymousTypes.keys()) name];
		std.Comparison.sort(names);
		var result:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (name in names) {
			var fields = session.anonymousTypes.get(name);
			if (fields != null) {
				var nonNullFields:Array<compiler.types.Type.AnonymousField> = fields;
				result.push({name: name, fields: nonNullFields});
			}
		}
		return result;
	}
}

/**
 * What registering a generic owner's specialization gave the program (`TypedProgramAssembler.registerSpecialization`), kept with
 * it (`OwnerSpecialization.registration`): the uses of each of its methods, in order, and of its class's fields. All are settled, so
 * registering them again gives the program what registering the same `typed` gave it.
 */
class SpecializationRegistration {
	public final typed:TypedClass;
	public final methodUses:Array<ProgramTypeUses>;
	public final classUses:ProgramTypeUses;

	public function new(typed:TypedClass, methodUses:Array<ProgramTypeUses>, classUses:ProgramTypeUses) {
		this.typed = typed;
		this.methodUses = methodUses;
		this.classUses = classUses;
	}

	/** `--check-reuse`: whether `other`, made afresh for the same specialization, registers what this does, in the same order. */
	public function same(other:SpecializationRegistration):Bool {
		if (other.methodUses.length != methodUses.length || !ProgramTypeUses.same(classUses, other.classUses))
			return false;
		for (index in 0...methodUses.length)
			if (!ProgramTypeUses.same(methodUses[index], other.methodUses[index]))
				return false;
		return true;
	}
}
