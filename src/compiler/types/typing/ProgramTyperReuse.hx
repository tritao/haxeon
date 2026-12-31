package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.UnitKind;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstInterface;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedDeclarations;
import compiler.types.typing.ProgramTyper.LazyDeclarationSlots;

/**
 * Incremental declaration reuse, `LazyDeclarationSlots` splicing, previous-build carry-over,
 * and parallel class-body worker-delta merging for `ProgramTyper`.
 */
class ProgramTyperReuse {
	/** Splices freshly typed unkept items into `keptList` at their exact module-order slots (ADR 0025, F5.3c). */
	public static function spliceLazy<T>(keptList:Array<T>, additions:Array<{at:Int, item:T}>):Array<T> {
		if (additions.length == 0)
			return keptList;
		var byPos:Map<Int, Array<T>> = [];
		for (entry in additions) {
			var bucket = byPos.get(entry.at);
			if (bucket == null) {
				bucket = [];
				byPos.set(entry.at, bucket);
			}
			bucket.push(entry.item);
		}
		var merged:Array<T> = [];
		for (i in 0...keptList.length) {
			var before = byPos.get(i);
			if (before != null)
				for (item in before)
					merged.push(item);
			merged.push(keptList[i]);
		}
		var tail = byPos.get(keptList.length);
		if (tail != null)
			for (item in tail)
				merged.push(item);
		return merged;
	}

	/** Reorders `typedNatives` to match `nativeOrder`, preserving any unlisted natives in their original order. */
	public static function orderNatives(typedNatives:Array<TypedNative>, nativeOrder:Array<String>):Array<TypedNative> {
		var byName:Map<String, TypedNative> = [for (n in typedNatives) n.name => n];
		var ordered:Array<TypedNative> = [];
		for (nName in nativeOrder) {
			var found = byName.get(nName);
			if (found != null) {
				ordered.push(found);
				byName.remove(nName);
			}
		}
		for (n in typedNatives)
			if (byName.exists(n.name))
				ordered.push(n);
		return ordered;
	}

	static inline function isUnkeptSource(unkeptSources:Null<Map<String, Bool>>, span:SourceSpan):Bool
		return unkeptSources != null && unkeptSources.exists(span.file.origin.path);

	/** Merges kept and newly typed enums across fresh, full-kept, eager-partial, and lazy-partial builds. */
	public static function mergeEnums(programEnums:Array<AstEnum>, keptTyped:Null<TypedDeclarations>,
			partialKept:Bool, lazyPartial:Bool, partialIndex:Null<PartialKeptIndex>,
			lazySlots:Null<LazyDeclarationSlots>, typeEnumDecl:(AstEnum) -> TypedEnum):Array<TypedEnum> {
		if (keptTyped == null)
			return [for (enumDecl in programEnums) typeEnumDecl(enumDecl)];
		if (!partialKept || partialIndex == null)
			return [
				for (declaration in keptTyped.enums)
					if (declaration.specializationOrigin == null) declaration
			];
		if (lazyPartial) {
			var keptEnums = [
				for (declaration in keptTyped.enums)
					if (declaration.specializationOrigin == null) declaration
			];
			var addedEnums:Array<{at:Int, item:TypedEnum}> = [];
			for (enumDecl in programEnums)
				if (partialIndex.needsEnum(enumDecl.name, enumDecl.span)) {
					var at = lazySlots != null ? (lazySlots.enumBefore.get(enumDecl.span.file.origin.path)
						?? keptEnums.length) : keptEnums.length;
					addedEnums.push({at: at, item: typeEnumDecl(enumDecl)});
				}
			return spliceLazy(keptEnums, addedEnums);
		}
		return [for (enumDecl in programEnums) {
			var cached = partialIndex.keptEnum(enumDecl.name, enumDecl.span);
			cached != null ? cached : typeEnumDecl(enumDecl);
		}];
	}

	/** Merges kept and newly typed interfaces, recording freshly typed unkept interfaces on lazy-partial builds. */
	public static function mergeInterfaces(programInterfaces:Array<AstInterface>, keptTyped:Null<TypedDeclarations>,
			partialKept:Bool, lazyPartial:Bool, partialIndex:Null<PartialKeptIndex>,
			lazySlots:Null<LazyDeclarationSlots>, unkeptInterfaces:Array<TypedInterface>,
			typeInterfaceDecl:(AstInterface) -> TypedInterface):Array<TypedInterface> {
		if (keptTyped == null)
			return [for (interfaceDecl in programInterfaces) typeInterfaceDecl(interfaceDecl)];
		if (!partialKept || partialIndex == null)
			return keptTyped.interfaces;
		if (lazyPartial) {
			var keptInterfaces = keptTyped.interfaces.copy();
			var addedInterfaces:Array<{at:Int, item:TypedInterface}> = [];
			for (interfaceDecl in programInterfaces)
				if (partialIndex.needsInterface(interfaceDecl.name, interfaceDecl.span)) {
					var at = lazySlots != null ? (lazySlots.interfaceBefore.get(interfaceDecl.span.file.origin.path)
						?? keptInterfaces.length) : keptInterfaces.length;
					var typedIface = typeInterfaceDecl(interfaceDecl);
					unkeptInterfaces.push(typedIface);
					addedInterfaces.push({at: at, item: typedIface});
				}
			return spliceLazy(keptInterfaces, addedInterfaces);
		}
		return [for (interfaceDecl in programInterfaces) {
			var cached = partialIndex.keptInterface(interfaceDecl.name, interfaceDecl.span);
			cached != null ? cached : typeInterfaceDecl(interfaceDecl);
		}];
	}

	/**
	 * Ask again for the enum and class specializations of the previous program and return its other retained generated
	 * classes. A class no source declares (a key path cache) keeps only the static fields retained code reads, so a cache
	 * does not collect fields for paths nothing uses any more.
	 *
	 * A retained owner specialization keeps the signatures the previous program named it by only while this build's decision
	 * gives it again: retained code names an owner because its IR was lowered over those signatures, and an edit that moves a type
	 * to another owner, or to none (a generic class's method body, `TypeRepresentation.genericOwner`), must not bring the old
	 * names back. The IR that read them is made again then (`compiler.compilation.LoweringFacts`).
	 */
	public static function takeFromPrevious(session:TypingSession, retained:RetainedFromPrevious, carryClasses:Bool,
			keptSpecializationMethods:Map<String, Bool>,
			?carriedSpecializations:Map<String, TypedClass>,
			?carriedEnumSpecializations:Map<String, Bool>,
			?typedEnums:Array<TypedEnum>):Array<TypedClass> {
		var previous = retained.declarations,
			carried:Array<TypedClass> = [],
			keptSpecializations = retained.specializations;
		if (carriedEnumSpecializations != null && typedEnums != null) {
			// On a lazy body-only restart (ADR 0025, F5.3c), no declaration changed: carry all restored
			// enum specializations directly without materializing their origin or type-argument modules.
			for (entry in previous.enums)
				if (entry.specializationOrigin != null) {
					carriedEnumSpecializations.set(entry.name, true);
					typedEnums.push(entry);
				}
		} else
			session.enumRepresentations.restore(previous.enums, retained.enums);
		if (carriedSpecializations != null)
			session.representation.restoreGenericOwnerAliases(previous.genericOwnerAliases,
				[for (c in previous.classes) c.name => true], retained.releasedAliases);
		var named:Map<String, Bool> = [];
		for (cached in previous.classes) {
			if (carriedSpecializations != null && cached.specializationOrigin != null) {
				// On a lazy body-only restart (ADR 0025, F5.3c), no declaration changed: carry all restored
				// specializations directly without materializing their origin or type-argument modules.
				carriedSpecializations.set(cached.name, cached);
				carried.push(cached);
				for (method in cached.methods)
					keptSpecializationMethods.set(method.name, true);
				continue;
			}
			if (!carryClasses && cached.specializationOrigin == null)
				continue;
			if (!retained.classes.exists(cached.name))
				continue;
			var specializationOrigin = cached.specializationOrigin;
			if (specializationOrigin != null) {
				var specializationArguments = cached.specializationArguments;
				if (specializationArguments != null
					&& session.classDecls.exists(specializationOrigin)
					&& session.representation.typeNamesExist(specializationArguments)) {
					var kept = keptSpecializations.get(cached.name);
					if (kept != null && kept.output != null
						&& kept.typed.specializationOrigin == specializationOrigin) {
						session.representation.restoreKeptGenericOwner(cached.name, specializationOrigin,
							specializationArguments);
						named.set(cached.name, true);
					} else {
						var owner = session.representation.genericOwner(TInstance(NominalKind.Class,
							DeclarationId.of(specializationOrigin), specializationArguments));
						if (owner != null && owner.name == cached.name)
							named.set(cached.name, true);
					}
				}
			} else if (carryClasses && (carriedSpecializations != null || !session.classDecls.exists(cached.name))) {
				if (cached.name.startsWith("$keypath:"))
					carried.push({
						name: cached.name,
						genericParameters: cached.genericParameters,
						isValue: cached.isValue,
						isFlat: cached.isFlat,
						isPortable: cached.isPortable,
						isNativeValue: cached.isNativeValue,
						isNullSafe: cached.isNullSafe,
						nativeLayouts: cached.nativeLayouts,
						base: cached.base,
						erasedStorage: cached.erasedStorage,
						interfaces: cached.interfaces,
						fields: cached.fields.copy(),
						methods: cached.methods,
						span: cached.span
					});
				else
					carried.push(cached);
			}
		}
		if (carriedSpecializations == null)
			session.representation.restoreGenericOwnerAliases(previous.genericOwnerAliases, named,
				retained.releasedAliases);
		return carried;
	}

	/**
	 * The specialization the last build typed for `request`, which this build keeps with what typing it asked for: nothing it read
	 * changed since, and it specializes the same declaration. Null when this build types it.
	 */
	public static function keptSpecialization(retained:Null<RetainedFromPrevious>,
			request:TypeRepresentation.GenericOwnerRepresentation):Null<RetainedFromPrevious.OwnerSpecialization> {
		var kept = retained == null ? null : retained.specializations.get(request.name);
		return kept != null && kept.output != null && kept.typed.specializationOrigin == request.origin ? kept : null;
	}

	/**
	 * The declarations a selected function is named under: every dotted prefix of each selected name. Checking a declaration
	 * against every selected name would be quadratic (millions of string concatenations in a large program).
	 */
	public static function selectedOwners(selected:Null<Map<String, Bool>>):Map<String, Bool> {
		var owners:Map<String, Bool> = [];
		if (selected != null)
			for (name in selected.keys()) {
				// Longest prefix first: one recorded before had its own prefixes recorded with it.
				var owner = compiler.core.QualifiedName.parent(name);
				while (owner != null) {
					if (owners.exists(owner))
						break;
					owners.set(owner, true);
					owner = compiler.core.QualifiedName.parent(owner);
				}
			}
		return owners;
	}

	/**
	 * The declaration each of the cached program's classes is typed from, or null for a generated class. The cached program lists
	 * the declared classes first, in `parsed`'s order without the extern ones, so each is found by walking both; they are looked
	 * up by name only from where that does not hold.
	 */
	public static function cachedDeclarations(parsed:Array<AstClass>, cached:Array<TypedClass>,
			isExternClass:(AstClass) -> Bool):Array<Null<AstClass>> {
		var result:Array<Null<AstClass>> = [], next = 0;
		var parsedByName:Null<Map<String, AstClass>> = null;
		for (cachedClass in cached) {
			var byName = parsedByName;
			if (byName == null) {
				// Each name is compared once where the two are in step, which is nearly everywhere.
				var matches = next < parsed.length && parsed[next].name == cachedClass.name;
				while (!matches && next < parsed.length && isExternClass(parsed[next])) {
					next++;
					matches = next < parsed.length && parsed[next].name == cachedClass.name;
				}
				if (matches) {
					result.push(parsed[next++]);
					continue;
				}
				// Past the last declaration are the generated classes.
				if (next == parsed.length) {
					result.push(null);
					continue;
				}
				parsedByName = byName = [for (decl in parsed) decl.name => decl];
			}
			result.push(byName.get(cachedClass.name));
		}
		return result;
	}

	/**
	 * The cached classes this build types again: those a selected function is named under (`owners`), or whose file changed. The
	 * others' unannotated fields keep the types they were typed with (`seedFieldTypes`), given before anything reads them, except
	 * in `unkeptSources`, whose classes are typed with their initializers though their source is the same.
	 */
	public static function classesToRefresh(declarations:Array<Null<AstClass>>, cached:Array<TypedClass>,
			selected:Null<Map<String, Bool>>, owners:Map<String, Bool>, types:DeclarationTypeTable,
			unkeptSources:Null<Map<String, Bool>>):Map<String, Bool> {
		var refreshing:Map<String, Bool> = [];
		var inferredBases:Null<Map<String, Bool>> = null;
		for (index in 0...cached.length) {
			var declaration = declarations[index], cachedClass = cached[index];
			if (declaration == null)
				continue;
			// One pass over the fields, which every class of the program is asked for: most have no unannotated field.
			var inferred = false, unannotated = false;
			for (field in declaration.fields)
				if (field.type == null) {
					unannotated = true;
					if (!field.isInline)
						inferred = true;
				}
			// The typed class holds a generic class's field types erased, not in its type parameters, so it is typed again.
			if ((declaration.typeParameters.length > 0 && inferred)
				|| (selected != null
				&& (owners.exists(cachedClass.name) || declaration.span.file.origin != cachedClass.span.file.origin))) {
				refreshing.set(cachedClass.name, true);
				if (hasSelectedInferredMethod(declaration, selected)) {
					if (inferredBases == null)
						inferredBases = [];
					inferredBases.set(cachedClass.name, true);
				}
			} else if (unannotated && !isUnkeptSource(unkeptSources, declaration.span))
				seedFieldTypes(declaration, cachedClass, types);
		}
		// A subclass implementing an interface through an inherited inferred method must re-check its interface conformance
		// whenever that base method is retyped, as its inferred signature may have changed.
		if (inferredBases != null) {
			var baseByName:Map<String, Null<String>> = [for (entry in cached) entry.name => entry.base];
			for (cachedClass in cached) {
				if (cachedClass.interfaces.length == 0 || cachedClass.base == null
					|| refreshing.exists(cachedClass.name))
					continue;
				var ancestor:Null<String> = cachedClass.base, steps = 0;
				while (ancestor != null && steps < 64) {
					if (inferredBases.exists(ancestor)) {
						refreshing.set(cachedClass.name, true);
						break;
					}
					ancestor = baseByName.get(ancestor);
					steps++;
				}
			}
		}
		return refreshing;
	}

	/** Whether `declaration` is typed again in every build: a generic class with an inferred field. */
	public static function refreshesAlways(declaration:AstClass):Bool
		return declaration.typeParameters.length > 0 && hasInferredField(declaration);

	public static function hasSelectedInferredMethod(declaration:AstClass, selected:Null<Map<String, Bool>>):Bool {
		for (method in declaration.methods) {
			if (method.isStatic || method.name == "new")
				continue;
			if (selected != null && !selected.exists(declaration.name + "." + method.name))
				continue;
			if (method.result == null)
				return true;
			for (argument in method.arguments)
				if (argument.type == null)
					return true;
		}
		return false;
	}

	/** Whether `declaration` has a field whose type depends on typing its initializer, other than an inline constant. */
	public static function hasInferredField(declaration:AstClass):Bool {
		for (field in declaration.fields)
			if (field.type == null && !field.isInline)
				return true;
		return false;
	}

	/**
	 * Gives the unannotated fields of `declaration`, which this build does not type again, the types the previous build typed them
	 * with: the declaration is unchanged and, by the invalidation rule, so is every type its initializers read
	 * (docs/design/LAZY_DECLARATION_TYPING.md, "Warm builds: reused declarations"). Inline constants are among them: a build that
	 * types no body reading one never asks for its type, and what reads the table once typing ended (`ApiModelBuilder`) does.
	 */
	public static function seedFieldTypes(declaration:AstClass, cachedClass:TypedClass,
			types:DeclarationTypeTable):Void {
		var cachedList = cachedClass.fields,
			cachedFields:Null<Map<String, TypedField>> = null;
		for (index in 0...declaration.fields.length) {
			var field = declaration.fields[index];
			if (field.type == null) {
				var cachedField = index < cachedList.length && cachedList[index].name == field.name
					? cachedList[index] : {
					if (cachedFields == null)
					cachedFields = [for (entry in cachedList) entry.name => entry];
				cachedFields.get(field.name);
				};
				if (cachedField != null)
					types.seedField(DeclarationTypeTable.fieldKey(declaration.name, field), cachedField.type);
			}
		}
	}

	public static function mergeRefreshedClass(refreshed:TypedClass, cachedClass:TypedClass,
			selected:Null<Map<String, Bool>>):TypedClass {
		var cachedMethods = [for (method in cachedClass.methods) method.name => method];
		var methods:Array<TypedFunction> = [];
		for (method in refreshed.methods) {
			if (selected == null || selected.exists(method.name)) {
				methods.push(method);
			} else {
				var cachedMethod = cachedMethods.get(method.name);
				methods.push(cachedMethod != null ? cachedMethod : method);
			}
		}
		return {
			name: refreshed.name,
			genericParameters: refreshed.genericParameters,
			isValue: refreshed.isValue,
			isFlat: refreshed.isFlat,
			isPortable: refreshed.isPortable,
			isNativeValue: refreshed.isNativeValue,
			isNullSafe: refreshed.isNullSafe,
			nativeLayouts: cachedClass.nativeLayouts,
			base: refreshed.base,
			erasedStorage: refreshed.erasedStorage,
			interfaces: refreshed.interfaces,
			fields: refreshed.fields,
			methods: methods,
			span: refreshed.span
		};
	}

	public static function refreshCachedClasses(declarations:Array<Null<AstClass>>, cached:Array<TypedClass>,
			selected:Null<Map<String, Bool>>, refreshing:Map<String, Bool>,
			requestBaseOwner:(AstClass) -> Void,
			typeClass:(AstClass, Null<Map<String, Bool>>) -> TypedClass):Array<TypedClass> {
		return [for (index in 0...cached.length) {
			var cachedClass = cached[index], declaration = declarations[index];
			if (!refreshing.exists(cachedClass.name)) {
				// A kept class extends what it extended, so the base specialization it names is asked for again.
				if (declaration != null && declaration.base != null
					&& (cachedClass.base == null
					|| compiler.semantic.GeneratedNames.isOwnerSpecialization(cachedClass.base)))
					requestBaseOwner(declaration);
				cachedClass;
			} else {
				if (declaration == null)
					throw new InternalError('Missing declaration for refreshing class "${cachedClass.name}"');
				mergeRefreshedClass(typeClass(declaration, selected), cachedClass, selected);
			}
		}];
	}

	/**
	 * Refreshes classes when `keptTyped` holds restored source declarations for unchanged modules and `semantic` is lazily
	 * materialized (ADR 0025, F5.3c): keeps unchanged restored classes without parsing their modules, refreshes only classes
	 * with selected methods, and splices freshly typed unkept classes at their exact module-order positions.
	 */
	public static function refreshLazyPartialCachedClasses(session:TypingSession, parsed:Array<AstClass>,
			cached:Array<TypedClass>, selected:Null<Map<String, Bool>>, refreshing:Map<String, Bool>,
			owners:Map<String, Bool>, partialIndex:PartialKeptIndex, lazySlots:Null<LazyDeclarationSlots>,
			isExternClass:(AstClass) -> Bool,
			typeClass:(AstClass, Null<Map<String, Bool>>) -> TypedClass):Array<TypedClass> {
		var keptClasses:Array<TypedClass> = [];
		for (entry in cached) {
			if (entry.specializationOrigin != null)
				continue;
			if (refreshing.exists(entry.name) || (selected != null && owners.exists(entry.name))) {
				var declaration = session.classDecls.entry(entry.name);
				if (declaration == null) {
					keptClasses.push(entry);
					continue;
				}
				keptClasses.push(mergeRefreshedClass(typeClass(declaration, selected), entry, selected));
			} else
				keptClasses.push(entry);
		}
		var additions:Array<{at:Int, item:TypedClass}> = [];
		for (declaration in parsed) {
			if (isExternClass(declaration) || !partialIndex.needsClass(declaration.name, declaration.span))
				continue;
			var at = lazySlots != null ? (lazySlots.classBefore.get(declaration.span.file.origin.path)
				?? keptClasses.length) : keptClasses.length;
			additions.push({at: at, item: typeClass(declaration, selected)});
		}
		return spliceLazy(keptClasses, additions);
	}

	/**
	 * Refreshes classes when `keptTyped` holds restored source declarations for unchanged modules and `partialIndex` tracks
	 * edited sources and declarations pruned from `keptTyped` (ADR 0025, F5.3): keeps unchanged restored classes and types only
	 * edited, pruned, or refreshed classes in `program.classes` order.
	 */
	public static function refreshPartialCachedClasses(parsed:Array<AstClass>, cached:Array<TypedClass>,
			selected:Null<Map<String, Bool>>, refreshing:Map<String, Bool>,
			partialIndex:PartialKeptIndex, deferredBaseOwners:Array<AstClass>,
			isExternClass:(AstClass) -> Bool,
			typeClass:(AstClass, Null<Map<String, Bool>>) -> TypedClass):Array<TypedClass> {
		var result:Array<TypedClass> = [];
		for (declaration in parsed) {
			if (isExternClass(declaration))
				continue;
			var cachedClass = partialIndex.keptClass(declaration.name, declaration.span);
			if (cachedClass != null && !refreshing.exists(cachedClass.name)) {
				if (declaration.base != null
					&& (cachedClass.base == null
					|| compiler.semantic.GeneratedNames.isOwnerSpecialization(cachedClass.base)))
					deferredBaseOwners.push(declaration);
				result.push(cachedClass);
			} else {
				var refreshed = typeClass(declaration, selected);
				result.push(cachedClass == null ? refreshed : mergeRefreshedClass(refreshed, cachedClass, selected));
			}
		}
		return result;
	}

	public static function bindCachedNativeLayouts(session:TypingSession, classes:Array<TypedClass>):Void
		for (classDecl in classes)
			if (classDecl.isNativeValue || classDecl.isFlat)
				for (layout in classDecl.nativeLayouts)
					if (layout.target == session.nativeAbiTarget)
						session.registerNativeLayout(classDecl.name, layout);

	/** Indexes previous build's declared classes by name when no declarations are kept, for field-initializer reuse. */
	public static function indexPreviousClasses(keptTyped:Null<TypedDeclarations>,
			retained:Null<RetainedFromPrevious>, selected:Null<Map<String, Bool>>):Null<Map<String, TypedClass>> {
		if (keptTyped != null || retained == null || selected == null)
			return null;
		return [
			for (cached in retained.declarations.classes)
				if (cached.specializationOrigin == null) cached.name => cached
		];
	}

	static function matchesPreviousField(candidate:TypedField, field:AstField):Bool
		return candidate.initializer != null
			&& candidate.isStatic == field.isStatic
			&& candidate.isInline == field.isInline
			&& candidate.isFinal == field.isFinal
			&& candidate.readAccess == field.readAccess
			&& candidate.writeAccess == field.writeAccess
			&& candidate.span.file.origin == field.span.file.origin
			&& candidate.span.start == field.span.start
			&& candidate.span.end == field.span.end;

	/** Seeds unannotated, unchanged non-generic class field initializers from the previous build so signature edits skip re-typing them. */
	public static function seedUnchangedFields(declarations:Array<AstClass>, previous:Map<String, TypedClass>,
			selected:Map<String, Bool>, types:DeclarationTypeTable):Void {
		for (classDecl in declarations) {
			if (classDecl.isExtern == true || classDecl.typeParameters.length > 0)
				continue;
			var prevClass = previous.get(classDecl.name);
			if (prevClass == null)
				continue;
			for (field in classDecl.fields) {
				if (field.type != null || field.isInline || field.initializer == null)
					continue;
				if (selected.exists(UnitKind.initializer(classDecl.name, field.name)))
					continue;
				for (candidate in prevClass.fields)
					if (candidate.name == field.name) {
						if (matchesPreviousField(candidate, field))
							types.seedFieldUnit(classDecl.name, field, {
								type: candidate.type,
								initializer: candidate.initializer,
								warnings: candidate.warnings,
								output: null
							});
						break;
					}
			}
		}
	}

	/** Returns the matching typed field from `previousClass` if its initializer is unchanged and not selected for retyping. */
	public static function findReusableField(previousClass:Null<TypedClass>, className:String, field:AstField,
			type:CompilerType, selected:Null<Map<String, Bool>>):Null<TypedField> {
		if (previousClass == null || field.type == null || selected == null)
			return null;
		if (selected.exists(UnitKind.initializer(className, field.name)))
			return null;
		for (candidate in previousClass.fields)
			if (candidate.name == field.name)
				return matchesPreviousField(candidate, field) && TypeRelations.equals(candidate.type, type)
					? candidate : null;
		return null;
	}

	/**
	 * Types class bodies in parallel across worker typers, draining each class's `ClassBodyDelta` and merging
	 * deltas and worker end-state back into `session` in deterministic class declaration order.
	 */
	public static function typeClassBodiesParallel<TWorker>(session:TypingSession, classes:Array<TypedClass>,
			classDeclarations:Array<Null<AstClass>>, workIndices:Null<Array<Int>>, threads:Int,
			@:escaping createWorker:() -> TWorker, @:escaping workerSession:(TWorker) -> TypingSession,
			@:escaping typeSingle:(TWorker, AstClass, TypedClass, Array<TypingOutput>) -> Null<Array<TypedFunction>>,
			methods:Array<Null<Array<TypedFunction>>>, outputs:Array<Array<TypingOutput>>):Void {
		session.prewarmForParallel();
		var deltas:Array<Null<TypingSession.ClassBodyDelta>> = [for (_ in classes) null],
			workers:Array<TWorker> = [for (_ in 0...threads) createWorker()],
			nextWorker = 0,
			workersLock = new std.thread.Mutex(),
			workCount = workIndices == null ? classes.length : workIndices.length;
		compiler.core.Parallel.forEachWith(workCount, threads, () -> {
			workersLock.acquire();
			var worker = nextWorker < workers.length ? workers[nextWorker++] : createWorker();
			workersLock.release();
			return worker;
		}, (slot, worker) -> {
			var indices = workIndices,
				index = indices == null ? slot : indices[slot],
				declaration = classDeclarations[index];
			if (declaration != null) {
				var classOutputs:Array<TypingOutput> = [];
				methods[index] = typeSingle(worker, declaration, classes[index], classOutputs);
				outputs[index] = classOutputs;
				deltas[index] = workerSession(worker).drainClassDelta();
			}
		}, 4);
		for (index in 0...classes.length) {
			var delta = deltas[index];
			if (delta != null)
				session.mergeClassDelta(delta);
			else if (workIndices != null) {
				var declaration = classDeclarations[index];
				if (declaration != null)
					NullSafetyInitialization.check(session, declaration, classes[index].fields, null, false);
			}
		}
		for (worker in workers)
			session.mergeWorkerEndState(workerSession(worker));
	}
}

/**
 * Unified lookup of what a `partialKept` build must type, validate, or lay out: a declaration needs work whenever
 * its source file is in `unkeptSources` OR it was pruned from `keptTyped` in an earlier build (e.g. a cached unit
 * saved by a smaller entry point). Centralizing this prevents partial-cache sites from assuming `!isUnkept(span)`
 * implies presence in `keptTyped`.
 */
class PartialKeptIndex {
	final unkeptSources:Map<String, Bool>;
	final includeMissing:Bool;
	final keptClasses:Map<String, TypedClass> = [];
	final keptEnums:Map<String, TypedEnum> = [];
	final keptInterfaces:Map<String, TypedInterface> = [];
	final keptNatives:Map<String, Bool> = [];

	public function new(keptTyped:TypedDeclarations, unkeptSources:Map<String, Bool>, includeMissing:Bool) {
		this.unkeptSources = unkeptSources;
		this.includeMissing = includeMissing;
		for (cls in keptTyped.classes)
			if (cls.specializationOrigin == null)
				keptClasses.set(cls.name, cls);
		for (en in keptTyped.enums)
			if (en.specializationOrigin == null)
				keptEnums.set(en.name, en);
		for (iface in keptTyped.interfaces)
			keptInterfaces.set(iface.name, iface);
		for (native in keptTyped.natives)
			keptNatives.set(native.name, true);
	}

	public inline function isUnkeptSpan(span:SourceSpan):Bool
		return unkeptSources.exists(span.file.origin.path);

	public inline function hasKeptNative(name:String, span:SourceSpan):Bool
		return !isUnkeptSpan(span) && (!includeMissing || keptNatives.exists(name));

	public inline function keptClass(name:String, span:SourceSpan):Null<TypedClass>
		return isUnkeptSpan(span) ? null : keptClasses.get(name);

	public inline function keptEnum(name:String, span:SourceSpan):Null<TypedEnum>
		return isUnkeptSpan(span) ? null : keptEnums.get(name);

	public inline function keptInterface(name:String, span:SourceSpan):Null<TypedInterface>
		return isUnkeptSpan(span) ? null : keptInterfaces.get(name);

	public inline function needsClass(name:String, span:SourceSpan):Bool
		return isUnkeptSpan(span) || (includeMissing && !keptClasses.exists(name));

	public inline function needsEnum(name:String, span:SourceSpan):Bool
		return isUnkeptSpan(span) || (includeMissing && !keptEnums.exists(name));

	public inline function needsInterface(name:String, span:SourceSpan):Bool
		return isUnkeptSpan(span) || (includeMissing && !keptInterfaces.exists(name));
}
