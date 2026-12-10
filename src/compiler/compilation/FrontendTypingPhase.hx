package compiler.compilation;

import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.IrSymbol;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer;
import compiler.types.typing.EnumRuntimeType;
import compiler.types.typing.RetainedFromPrevious;
import compiler.types.typing.TypingFailure;

/** Pre-computed line starts, ends and texts of one `SourceFile`, built once per file during `carryTolerated`. */
private typedef SourceLineIndex = {
	final file:compiler.core.Source.SourceFile;
	final starts:Array<Int>;
	final ends:Array<Int>;
	final texts:Array<String>;
	final byText:Map<String, Array<Int>>;
}

/**
 * Typing phase of the frontend: semantic analysis reuse and lazy/settled store restoration,
 * program typing, retained generated types from previous builds, tolerated diagnostics relocation,
 * and semantic index rebuilding / recovery indexing.
 */
class FrontendTypingPhase {
	/**
	 * Semantic analysis (or the previous build's, with the new bodies, when no declaration changed) and typing of the selected
	 * functions. A compile error is recorded on the module it names before it propagates.
	 */
	public static function typeProgram(build:FrontendBuild):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly,
			canonicalProgram = semanticAssembly.canonicalProgram,
			selected = semanticAssembly.selected;
		if (build.indexSemantics)
			selectReleasedIndexedBodies(build, selected);
		build.allocationAfterAnalysis = build.allocationAfterSemantic;
		build.analysisDoneAt = build.frontendDoneAt;
		build.typingDoneAt = build.frontendDoneAt;
		build.allocationAfterProgramTyping = build.allocationAfterSemantic;
		build.runtimeDependencies = [];
		var toleratedFrom:Null<SemanticProgram> = null;
		try {
			checkCancelled(build.token);
			var previousSemantic = context.state.semanticProgram;
			var canReuseSemantic = previousSemantic != null
				&& !previousSemantic.isLazy
				&& (previousSemantic.tolerated != null) == context.tolerateUnresolved
				&& context.state.declarationFacts.declarationsChangedAt <= context.state.semanticProgramAt
				&& sameDeclarations(previousSemantic.program, canonicalProgram);
			var semantic:SemanticProgram = null, leftOut = leftOutDeclarations(context, names);
			var lazyRestart = semanticAssembly.lazyRestart == true && !canReuseSemantic && !context.tolerateUnresolved;
			// Reused declarations are the same declarations, from the same modules, so what they left out is the same too.
			if (canReuseSemantic && previousSemantic != null) {
				semantic = previousSemantic.replaceBodies(canonicalProgram, selected);
				carryTolerated(context, semantic, selected);
			} else if (lazyRestart) {
				var onMiss = semanticAssembly.materializeName;
				var onAll = semanticAssembly.materializeAll;
				var fallbackSpan = semanticAssembly.entrySpan;
				if (fallbackSpan == null)
					for (name in names) {
						var state = context.state.modules.get(name);
						if (state != null) {
							fallbackSpan = state.source.span(0, 0);
							break;
						}
					}
				semantic = SemanticProgram.forLazy(canonicalProgram,
					onMiss == null ? null : name -> onMiss(semantic, name),
					onAll == null ? null : () -> onAll(semantic),
					leftOut, context.tolerateUnresolved, fallbackSpan);
				for (name => group in context.state.lifetimeGroups)
					if (!semantic.lifetimeGroups.exists(name))
						semantic.lifetimeGroups.set(name, group);
			} else {
				semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved);
				// The new index records again what the declarations name that there is not; the bodies that had a name there is
				// not are typed again with the selected ones, so what they still miss is recorded, and nothing else is kept.
				if (previousSemantic != null && context.tolerateUnresolved)
					reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
			}
			toleratedFrom = semantic;
			semantic.staticExtensions = semanticAssembly.staticExtensions;
			// What each unit typed now reads is recorded while it is typed, and published with it (`publishUnitReads`); a compile
			// that keeps no session records only the units it uses, as nothing invalidates by the rest.
			var reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
				!context.options.keepSession && !context.options.checkReuse),
				typeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [];
			build.reads = reads;
			semantic.declarations.bindReads(reads);
			semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
			build.allocationAfterAnalysis = AllocationMeter.sample();
			build.analysisDoneAt = now();
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
			var keptTyped:Null<compiler.types.TypedDeclarations> = canReuseSemantic
				? context.state.typedDeclarations : null;
			var unkeptSources:Null<Map<String, Bool>> = null;
			var nativeOrder:Null<Array<String>> = null;
			var lazySlots:Null<compiler.types.typing.ProgramTyper.LazyDeclarationSlots> = null;
			if (keptTyped == null && !context.tolerateUnresolved
				&& semanticAssembly.restoredDeclarationsValid == true && context.state.typedDeclarations != null
				&& !(context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))) {
				var assembled = assembleRestoredKeptDeclarations(build);
				keptTyped = assembled.declarations;
				unkeptSources = assembled.unkeptSources;
				nativeOrder = context.state.lastBuildNativeOrder;
				if (lazyRestart)
					lazySlots = assembled.lazySlots;
			}
			var settledLazy = lazyRestart && keptTyped != null && unkeptSources != null
				&& Maps.isEmpty(unkeptSources) && Maps.isEmpty(selected);
			var typedResult:compiler.types.Typer.MeasuredTypedProgram = settledLazy ? {
				program: settledTypedProgram(build, keptTyped),
				metrics: {
					allocationPhases: [],
					declarationMs: 0.0,
					shapeConnectionMs: 0.0,
					signatureTypingMs: 0.0,
					setupMs: 0.0,
					noReturnMs: 0.0,
					metadataMs: 0.0,
					classBodiesMs: 0.0,
					functionBodiesMs: 0.0,
					generatedMs: 0.0,
					bodyTransitionMs: 0.0,
					assemblyMs: 0.0,
					finalizationMs: 0.0
				},
				runtimeDependencies: [],
				keyPathUses: [],
				typedUnits: [],
				anonymousUnits: [],
				ownerSpecializations: [],
				inferredSignatures: [],
				checkedBodies: []
			} : try Typer.type(semantic, {
				selected: selected,
				externals: context.natives.signatures(),
				entryPoint: semanticAssembly.entryPoint,
				entrySpan: semanticAssembly.entrySpan,
				requireMain: build.lowerToIr || context.requireEntry,
				specializations: context.state.genericSpecializations,
				nativeAbiTarget: context.nativeLayoutTarget(),
				keptTyped: keptTyped,
				unkeptSources: unkeptSources,
				nativeOrder: nativeOrder,
				lazySlots: lazySlots,
				facts: semanticAssembly.facts,
				retained: retainedFromPrevious(context, names, selected, semanticAssembly.invalidated,
					semanticAssembly.owners, build.lowerToIr),
				kept: keptDeclarations(context, names, semanticAssembly.owners, typeUses),
				reverseTypingOrder: context.options.reverseTypingOrder,
				nullSafety: context.options.nullSafety,
				lambdaTrailingValues: context.options.lambdaTrailingValues,
				defaults: selectedDefaults(build),
				// The editor indexes the bodies checked alone, and lint reads them.
				keepCheckedBodies: build.indexSemantics
			}) catch (error:Dynamic) {
				semantic.declarations.bindTolerated(null, null);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				semantic.declarations.bindReads(null);
				throw error;
			};
			semantic.declarations.bindTolerated(null, null);
			semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
			build.allocationAfterProgramTyping = AllocationMeter.sample();
			build.typingDoneAt = now();
			var typedNew = typedResult.program;
			if (lazyRestart && !settledLazy && context.state.lastBuildAnonymousTypes.length > 0) {
				var existingAnon:Map<String, Bool> = [for (a in typedNew.anonymousTypes) a.name => true];
				var addedAnon = false;
				for (a in context.state.lastBuildAnonymousTypes)
					if (!existingAnon.exists(a.name)) {
						typedNew.anonymousTypes.push(a);
						existingAnon.set(a.name, true);
						addedAnon = true;
					}
				if (addedAnon)
					typedNew.anonymousTypes.sort((left, right) -> Reflect.compare(left.name, right.name));
			}
			build.typedNew = typedNew;
			context.state.lastBuildAnonymousTypes = typedNew.anonymousTypes;
			if (context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))
				verifyRestoredDeclarations(build, typedNew);
			build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
			context.frontendTypedFunctions = typedNew.functions.length;
			var previousDeclarations = context.state.typedDeclarations,
				previousFacts = context.state.lastProgramFacts,
				programFacts:compiler.ir.pipeline.ProgramFacts;
			if (previousDeclarations != null && previousFacts != null
				&& previousFacts.holdsFor(previousDeclarations, typedNew)) {
				if (context.options.checkReuse) {
					var fresh = compiler.ir.pipeline.ProgramFacts.of(typedNew),
						diff = previousFacts.difference(fresh);
					if (diff != null)
						throw new InternalError('--check-reuse: reused ProgramFacts differs in $diff');
				}
				programFacts = previousFacts;
			} else
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew);
			build.generator = new IrGenerator(programFacts, context.targetProfile());
			build.typerMetrics = typedResult.metrics;
			var runtimeDependencies = typedResult.runtimeDependencies;
			build.runtimeDependencies = runtimeDependencies;
			build.keyPathUses = typedResult.keyPathUses;
			build.typedUnits = typedResult.typedUnits;
			build.anonymousUnits = typedResult.anonymousUnits;
			if (!settledLazy && context.options.keepSession)
				context.state.programTypeUses = typeUses;
			if (context.options.keepSession)
				for (specialization in typedResult.ownerSpecializations)
					context.state.ownerSpecializations.put(context.state.queries,
						IrSymbol.of(specialization.typed.name).id, specialization);
			build.inferredSignatures = typedResult.inferredSignatures;
			build.checkedBodies = typedResult.checkedBodies;
			checkTypedRuntimeDependencies(context, runtimeDependencies, names);
			context.state.semanticProgram = semantic;
			context.state.semanticProgramAt = context.state.declarationFacts.revision;
			semantic.declarations.bindReads(null);
			reportTolerated(build, toleratedFrom, names);
		} catch (error:CompileError) {
			reportTolerated(build, toleratedFrom, names);
			context.moduleAnalyzer.suggestImports(error.diagnostics);
			// Typing recovers from a failed body and goes on, so the error can carry one diagnostic per failed body: each goes to
			// the module of its file.
			for (diagnostic in error.diagnostics)
				for (name in names) {
					var state:compiler.modules.ModuleState = context.state.modules.get(name);
					if (state.source.path == diagnostic.span.file.path)
						context.state.writableState(name, build.rollbackModules).diagnostics.push(diagnostic);
				}
			if (build.indexSemantics && (error is TypingFailure)) {
				var failure:TypingFailure = cast error;
				indexRecoveredTyping(build, failure);
				for (module in build.reindexedModules.keys())
					failure.indexedModules.set(module, true);
			}
			throw error;
		}
	}

	static function verifyRestoredDeclarations(build:FrontendBuild, typedNew:TypedProgram):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly;
		var freshDeclarations = compiler.types.TypedDeclarations.of(typedNew);
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var restored = state.typedDeclarations;
			if (restored == null)
				continue;
			var fresh = compiler.types.TypedDeclarations.ModuleTypedDeclarations.forModule(name, state.outline,
				freshDeclarations);
			if (fresh == null || !compiler.modules.StoredModules.sameModuleDeclarations(restored, fresh))
				throw new InternalError('--check-reuse: restored ModuleTypedDeclarations for $name differs from fresh typing');
		}
		if (context.state.typedDeclarations != null
			&& context.state.lastBuildModuleOrder.length == names.length) {
			var settledTyped = settledTypedProgram(build, assembleRestoredKeptDeclarations(build).declarations);
			function checkSet(label:String, expected:Array<String>, actual:Array<String>):Void {
				if (expected.length != actual.length) {
					var inActual:Map<String, Bool> = [for (n in actual) n => true],
						inExpected:Map<String, Bool> = [for (n in expected) n => true];
					var missing = [for (n in expected) if (!inActual.exists(n)) n],
						extra = [for (n in actual) if (!inExpected.exists(n)) n];
					throw new InternalError('--check-reuse: settled $label count ${actual.length} != ${expected.length} (missing: ${missing.slice(0, 5)}, extra: ${extra.slice(0, 5)})');
				}
				for (i in 0...expected.length)
					if (expected[i] != actual[i])
						throw new InternalError('--check-reuse: settled $label[$i] "${actual[i]}" != "${expected[i]}"');
			}
			checkSet("classes", [for (c in typedNew.classes) c.name],
				[for (c in settledTyped.classes) c.name]);
			checkSet("enums", [for (e in typedNew.enums) e.name], [for (e in settledTyped.enums) e.name]);
			checkSet("interfaces", [for (i in typedNew.interfaces) i.name],
				[for (i in settledTyped.interfaces) i.name]);
			checkSet("natives", [for (n in typedNew.natives) n.name],
				[for (n in settledTyped.natives) n.name]);
			var expectedAnon:Map<String, Bool> = [for (a in typedNew.anonymousTypes) a.name => true];
			for (name in names) {
				var state = context.state.modules.get(name);
				if (state != null && state.structures != null)
					for (entry in ModuleStructures.listed(state, semanticAssembly.owners))
						expectedAnon.set(entry.name, true);
			}
			var expectedAnonNames = [for (k in expectedAnon.keys()) k];
			expectedAnonNames.sort(Reflect.compare);
			checkSet("anonymousTypes", expectedAnonNames, [for (a in settledTyped.anonymousTypes) a.name]);
			var settledFacts = compiler.ir.pipeline.ProgramFacts.of(settledTyped),
				freshFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew),
				factsDiff = settledFacts.difference(freshFacts);
			if (factsDiff != null)
				throw new InternalError('--check-reuse: settled ProgramFacts differs in $factsDiff');
		}
	}

	static function appendModuleDeclarations(decls:compiler.types.TypedDeclarations.ModuleTypedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass>, enums:Array<compiler.types.TypedAst.TypedEnum>,
			interfaces:Array<compiler.types.TypedAst.TypedInterface>,
			natives:Array<compiler.types.TypedAst.TypedNative>):Void {
		for (entry in decls.classes)
			classes.push(entry);
		for (entry in decls.enums)
			enums.push(entry);
		for (entry in decls.interfaces)
			interfaces.push(entry);
		for (entry in decls.natives)
			natives.push(entry);
	}

	/** Reorders restored native declarations to match the previous build's emission order, preserving any new natives at the end. */
	static function orderNatives(natives:Array<compiler.types.TypedAst.TypedNative>,
			lastBuildNativeOrder:Array<String>):Array<compiler.types.TypedAst.TypedNative> {
		if (lastBuildNativeOrder.length == 0 || natives.length == 0)
			return natives;
		var byName:Map<String, compiler.types.TypedAst.TypedNative> = [for (n in natives) n.name => n];
		var ordered:Array<compiler.types.TypedAst.TypedNative> = [];
		for (nName in lastBuildNativeOrder) {
			var found = byName.get(nName);
			if (found != null) {
				ordered.push(found);
				byName.remove(nName);
			}
		}
		for (n in natives)
			if (byName.exists(n.name))
				ordered.push(n);
		return ordered;
	}

	static function assembleRestoredKeptDeclarations(build:FrontendBuild):{
		declarations:compiler.types.TypedDeclarations,
		unkeptSources:Map<String, Bool>,
		lazySlots:compiler.types.typing.ProgramTyper.LazyDeclarationSlots
	} {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass> = [],
			enums:Array<compiler.types.TypedAst.TypedEnum> = [],
			interfaces:Array<compiler.types.TypedAst.TypedInterface> = [],
			natives:Array<compiler.types.TypedAst.TypedNative> = [],
			unkeptSources:Map<String, Bool> = [],
			classBefore:Map<String, Int> = [],
			enumBefore:Map<String, Int> = [],
			interfaceBefore:Map<String, Int> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var decls = state.lastGoodRevision == state.revision ? state.typedDeclarations : null;
			if (decls == null) {
				unkeptSources.set(state.source.path, true);
				classBefore.set(state.source.path, classes.length);
				enumBefore.set(state.source.path, enums.length);
				interfaceBefore.set(state.source.path, interfaces.length);
				continue;
			}
			appendModuleDeclarations(decls, classes, enums, interfaces, natives);
		}
		natives = orderNatives(natives, context.state.lastBuildNativeOrder);
		return {
			declarations: new compiler.types.TypedDeclarations(classes, enums, interfaces, natives,
				stored == null ? [] : stored.genericOwnerAliases),
			unkeptSources: unkeptSources,
			lazySlots: {
				classBefore: classBefore,
				enumBefore: enumBefore,
				interfaceBefore: interfaceBefore
			}
		};
	}

	static function settledTypedProgram(build:FrontendBuild, kept:compiler.types.TypedDeclarations):TypedProgram {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations;
		if (stored == null)
			throw new InternalError("settled restart requires restored TypedDeclarations");
		var classes = kept.classes.concat(stored.classes),
			enums = kept.enums.concat(stored.enums);
		var anonymousByName:Map<String, compiler.types.TypedAst.TypedAnonymous> = [];
		for (entry in context.state.lastBuildAnonymousTypes)
			anonymousByName.set(entry.name, entry);
		var owners = build.semanticAssembly.owners;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures != null)
				for (entry in ModuleStructures.listed(state, owners))
					if (!anonymousByName.exists(entry.name))
						anonymousByName.set(entry.name, entry);
		}
		var anonymousNames = [for (key in anonymousByName.keys()) key];
		anonymousNames.sort(Reflect.compare);
		return {
			nativeAbiTarget: context.nativeLayoutTarget(),
			genericOwnerAliases: stored.genericOwnerAliases,
			nativeTypeDescriptors: [],
			enums: enums,
			interfaces: kept.interfaces,
			classes: classes,
			functions: [],
			closurePlan: {storage: [], environments: []},
			anonymousTypes: [for (key in anonymousNames) anonymousByName.get(key)],
			natives: kept.natives,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: []
		};
	}

	/**
	 * Gives each module of `names` the unknown types its declarations named that an editor's analysis typed as `Dynamic`
	 * (`DeclarationIndex.tolerated`), once: the analysis goes on, and they are its diagnostics.
	 */
	static function reportTolerated(build:FrontendBuild, semantic:Null<SemanticProgram>, names:Array<String>):Void {
		var tolerated = semantic == null ? null : semantic.tolerated;
		if (tolerated == null || tolerated.length == 0)
			return;
		var context = build.context;
		var reported:Array<compiler.core.Diagnostic> = [];
		for (name in names) {
			var state:compiler.modules.ModuleState = context.state.modules.get(name);
			if (state == null)
				continue;
			for (diagnostic in tolerated)
				if (diagnostic.span.file.origin == state.source) {
					var writable = context.state.writableState(name, build.rollbackModules), known = false;
					for (existing in writable.diagnostics)
						if (existing.message == diagnostic.message && existing.span.start == diagnostic.span.start)
							known = true;
					if (!known) {
						writable.diagnostics.push(diagnostic);
						reported.push(diagnostic);
					}
				}
		}
		if (reported.length > 0)
			context.moduleAnalyzer.suggestImports(reported);
	}

	/**
		Before an analysis types the `selected` bodies again over the kept declarations: what an earlier typing tolerated in one
		of them goes (typing it again records what is still unknown there), and the rest are moved to their module's current text,
		found as the body is (by its line's text, nearest where it was), so no older text is kept.
	**/
	static function carryTolerated(context:CompilationContext, semantic:SemanticProgram,
			selected:Map<String, Bool>):Void {
		var tolerated = semantic.tolerated, functions = semantic.toleratedIn;
		if (tolerated == null || functions == null || tolerated.length == 0)
			return;
		var byPath:Map<String, compiler.core.Source.SourceFile> = [];
		for (state in context.state.modules)
			byPath.set(state.source.path, state.source);
		var selectedOwners:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var dot = name.indexOf(".");
			while (dot >= 0) {
				selectedOwners.set(name.substr(0, dot), true);
				dot = name.indexOf(".", dot + 1);
			}
		}
		var lineCache:Array<SourceLineIndex> = [],
			index = tolerated.length;
		while (index-- > 0) {
			var fn = functions[index],
				diagnostic = tolerated[index],
				current = byPath.get(diagnostic.span.file.path),
				drop = current == null;
			if (!drop && fn != null) {
				if (selected.exists(fn))
					drop = true;
				else {
					var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
					if (initOwner != null) {
						var classDecl = semantic.declarations.classes.header(initOwner);
						if (classDecl == null || selectedOwners.exists(initOwner)
							|| diagnostic.span.file.origin != current
							|| (classDecl.typeParameters.length > 0 && hasInferredField(classDecl)))
							drop = true;
					}
				}
			}
			var moved = drop || current == null ? null : relocated(diagnostic, current, lineCache);
			if (moved == null) {
				tolerated.splice(index, 1);
				functions.splice(index, 1);
			} else
				tolerated[index] = moved;
		}
	}

	/** Matches `ProgramTyper.hasInferredField`: only cached generic classes with inferred fields are refreshed. */
	static function hasInferredField(declaration:compiler.syntax.Ast.AstClass):Bool {
		for (field in declaration.fields)
			if (field.type == null && !field.isInline)
				return true;
		return false;
	}

	static function reselectTolerating(previous:SemanticProgram, semantic:SemanticProgram, program:AstProgram,
			selected:Map<String, Bool>):Void {
		var functions = previous.toleratedIn;
		if (functions == null)
			return;
		var moduleFunctions:Null<Map<String, Bool>> = null;
		for (fn in functions)
			if (fn != null && !selected.exists(fn)) {
				var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
				if (initOwner != null) {
					var constructor = initOwner + ".new";
					if (semantic.methodInfo.exists(constructor))
						selected.set(constructor, true);
					continue;
				}
				if (semantic.methodInfo.exists(fn)) {
					selected.set(fn, true);
					continue;
				}
				if (moduleFunctions == null)
					moduleFunctions = [for (declared in program.functions) declared.name => true];
				// A function renamed or removed since has nothing to type again.
				if (moduleFunctions.exists(fn))
					selected.set(fn, true);
			}
	}

	static function buildLineIndex(file:compiler.core.Source.SourceFile):SourceLineIndex {
		var bytes = file.bytes,
			length = bytes.length,
			starts:Array<Int> = [],
			ends:Array<Int> = [],
			texts:Array<String> = [],
			byText:Map<String, Array<Int>> = [],
			start = 0;
		while (start <= length) {
			var end = start;
			while (end < length && bytes.get(end) != 10)
				end++;
			var text = bytes.getString(start, end - start);
			starts.push(start);
			ends.push(end);
			texts.push(text);
			var group = byText.get(text);
			if (group == null) {
				group = [];
				byText.set(text, group);
			}
			group.push(start);
			if (end == length)
				break;
			start = end + 1;
		}
		return {
			file: file,
			starts: starts,
			ends: ends,
			texts: texts,
			byText: byText
		};
	}

	static function lineIndexFor(file:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):SourceLineIndex {
		for (entry in cache)
			if (entry.file == file)
				return entry;
		var built = buildLineIndex(file);
		cache.push(built);
		return built;
	}

	static function findLineRow(starts:Array<Int>, offset:Int):Int {
		var low = 0, high = starts.length - 1;
		while (low < high) {
			var mid = low + ((high - low + 1) >> 1);
			if (starts[mid] <= offset)
				low = mid;
			else
				high = mid - 1;
		}
		return low;
	}

	static function matchingMultiLines(bytes:haxe.io.Bytes, candidates:Null<Array<Int>>, line:haxe.io.Bytes,
			lineStart:Int, length:Int):Array<Int> {
		var result:Array<Int> = [];
		if (candidates == null)
			return result;
		for (start in candidates)
			if (start + length <= bytes.length
				&& (start + length == bytes.length || bytes.get(start + length) == 10)
				&& sameBytes(bytes, start, line, lineStart, length))
				result.push(start);
		return result;
	}

	static function sameBytes(left:haxe.io.Bytes, leftStart:Int, right:haxe.io.Bytes, rightStart:Int, length:Int):Bool {
		for (offset in 0...length)
			if (left.get(leftStart + offset) != right.get(rightStart + offset))
				return false;
		return true;
	}

	static function relocated(diagnostic:compiler.core.Diagnostic, current:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):Null<compiler.core.Diagnostic> {
		var span = diagnostic.span, old = span.file;
		if (old == current)
			return diagnostic;
		var oldIndex = lineIndexFor(old, cache),
			currentIndex = lineIndexFor(current, cache),
			row = findLineRow(oldIndex.starts, span.start),
			lineStart = oldIndex.starts[row],
			lineEnd = oldIndex.ends[row],
			oldLines:Null<Array<Int>>,
			lines:Null<Array<Int>>;
		// The line is found again among the lines written the same: the same one of them when there are as many, else the
		// nearest.
		if (span.end <= lineEnd) {
			var text = oldIndex.texts[row];
			oldLines = oldIndex.byText.get(text);
			lines = currentIndex.byText.get(text);
		} else {
			var endRow = findLineRow(oldIndex.starts, span.end),
				spanLineEnd = oldIndex.ends[endRow],
				spanLength = spanLineEnd - lineStart,
				firstText = oldIndex.texts[row];
			oldLines = matchingMultiLines(old.bytes, oldIndex.byText.get(firstText), old.bytes, lineStart, spanLength);
			lines = matchingMultiLines(current.bytes, currentIndex.byText.get(firstText), old.bytes, lineStart,
				spanLength);
		}
		if (lines == null || lines.length == 0)
			return null;
		var best = -1;
		if (oldLines != null && lines.length == oldLines.length) {
			var position = oldLines.indexOf(lineStart);
			best = position >= 0 ? lines[position] : -1;
		}
		if (best < 0)
			for (start in lines)
				if (best < 0 || Math.abs(start - lineStart) < Math.abs(best - lineStart))
					best = start;
		var shift = best - lineStart,
			moved = new compiler.core.Diagnostic(diagnostic.code, diagnostic.message,
				current.span(span.start + shift, span.end + shift),
				diagnostic.severity, diagnostic.fixes, diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			moved.notes.push(note);
		return moved;
	}

	/**
	 * After a typing that recovered from failed bodies, the selected modules get new semantic models with the bodies that typed
	 * indexed, as a successful build would index them, and the bodies that failed indexed from their syntax: an editor then has the
	 * types the typer found everywhere but in a failed body. The build still fails; the models are only what the editor reads.
	 */
	static function indexRecoveredTyping(build:FrontendBuild, failure:TypingFailure):Void {
		rebuildSemanticIndex(build, failure.inferredFieldTypes);
		var typed = failure.typed,
			context = build.context,
			owners = build.semanticAssembly.owners,
			typedByName = [for (fn in typed) fn.name => fn],
			indexedBodies = context.indexedBodyModules,
			indexedSpans:Map<String, Map<Int, Bool>> = [];
		for (fn in typed) {
			var module = recoveredFunctionModule(fn, owners, typedByName, 0);
			if (module == null || !build.reindexedModules.exists(module))
				continue;
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			if (indexedBodies == null || indexedBodies.exists(module)) {
				model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
					context.state.semanticWorkspace.resolveEnumCaseId, build.token);
				var spans = indexedSpans.get(module);
				if (spans == null) {
					spans = [];
					indexedSpans.set(module, spans);
				}
				spans.set(fn.span.start, true);
			} else
				model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
		}
		indexCheckedBodies(build, failure.checkedBodies);
		for (module in build.reindexedModules.keys()) {
			if (indexedBodies != null && !indexedBodies.exists(module))
				continue;
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model != null && state != null) {
				var spans = indexedSpans.get(module);
				model.index.indexRecoveredSyntax(state.parsedAst(), spans == null ? [] : spans);
			}
		}
		// The unannotated declarations that typed keep the types the table gave them, beside the error.
		for (key => signature in failure.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && build.reindexedModules.exists(module))
				recordInferredSignature(context, module, key, signature);
		}
		var models = modelsByClass(context, build.reindexedModules);
		for (key => type in failure.inferredFieldTypes) {
			var owning = models.get(QualifiedName.parentOrEmpty(key));
			if (owning != null)
				for (model in owning)
					model.index.recordInferredField(key, type);
		}
	}

	static function recordInferredSignature(context:CompilationContext, module:String, key:String,
			signature:compiler.types.DeclarationTypes.InferredSignature):Void {
		var state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel;
		if (model != null)
			model.index.recordInferredSignature(key, signature);
	}

	/** The module of a function a failed typing made, as `resolveFunctionModule` finds it, or null when its origin is not known. */
	static function recoveredFunctionModule(fn:compiler.types.TypedAst.TypedFunction, owners:Map<String, String>,
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction>, depth:Int):Null<String> {
		if (owners.exists(fn.name))
			return owners.get(fn.name);
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return null;
		if (owners.exists(origin))
			return owners.get(origin);
		var initializer = FrontendCompilation.initializerModule(origin, owners);
		if (initializer != null)
			return initializer;
		var parent = typedByName.get(origin);
		return parent == null ? null : recoveredFunctionModule(parent, owners, typedByName, depth + 1);
	}

	/** The types typing gave the unannotated fields of the typed program, by key. */
	public static function typedFieldTypes(build:FrontendBuild):Map<String, CompilerType> {
		var inferred = build.semanticAssembly.inferredDeclarations, result:Map<String, CompilerType> = [];
		for (classDecl in build.typed().classes)
			for (field in classDecl.fields)
				if (inferred.exists(classDecl.name + "." + field.name))
					result.set(classDecl.name + "." + field.name, field.type);
		return result;
	}

	/**
	 * New semantic models for the modules whose functions were selected, and for those whose model shows an unannotated field with
	 * another type than `fieldTypes` (the types typing gave, by key), with their type references indexed.
	 */
	public static function rebuildSemanticIndex(build:FrontendBuild, fieldTypes:Null<Map<String, CompilerType>>):Void {
		if (!build.indexSemantics) {
			build.reindexedModules = [];
			build.allocationAfterIndexRebuild = AllocationMeter.sample();
			return;
		}
		var context = build.context;
		var reindexedModules = indexedModules(build);
		if (build.indexSemantics && fieldTypes != null) {
			var classModules:Map<String, String> = [];
			for (name in build.names) {
				var state = context.state.modules.get(name), ast = state == null ? null : state.ast;
				if (ast != null)
					for (classDecl in ast.classes)
						classModules.set(ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name,
							classDecl.visibility), name);
			}
			for (key => type in fieldTypes) {
				var module = classModules.get(QualifiedName.parentOrEmpty(key));
				if (module == null || reindexedModules.exists(module))
					continue;
				var state = context.state.modules.get(module),
					model = state == null ? null : state.semanticModel,
					shown = model == null ? null : model.index.inferredFieldTypes.get(key);
				if (shown == null || SemanticSignature.type(shown) != SemanticSignature.type(type))
					reindexedModules.set(module, true);
			}
		}
		build.reindexedModules = reindexedModules;
		if (build.indexSemantics) {
			for (module in reindexedModules.keys()) {
				var state = context.state.writableState(module, build.rollbackModules);
				state.semanticModel = new compiler.semantic.SemanticModel(state.parsedAst(), state.source, state.name,
					state.revision, state.keptTokens());
				state.unindexedBodies.clear();
			}
			context.state.semanticWorkspace.invalidateResolutionCache();
			for (module in reindexedModules.keys()) {
				var state = context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						model.index.indexTypeReferences(context.state.semanticWorkspace.resolveTypeSymbolId,
							build.token);
				}
			}
		}
		build.allocationAfterIndexRebuild = AllocationMeter.sample();
	}

	/**
	 * The modules whose semantic models this build rebuilds before typing tells it of more (`rebuildSemanticIndex`): those that own
	 * a function or an interface default it selects; in a build that indexes semantics, also the program's own (not package code)
	 * whose snapshot is stale (`SemanticAssemblyResult.staleModules`), which may declare only types.
	 */
	static function indexedModules(build:FrontendBuild):Map<String, Bool> {
		var assembly = build.semanticAssembly, owners = assembly.owners, modules:Map<String, Bool> = [];
		for (name in assembly.selected.keys()) {
			var module = owners.get(name) ?? assembly.defaultUnits.get(name);
			if (module != null)
				modules.set(module, true);
		}
		if (build.indexSemantics) {
			for (module in assembly.staleModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null && !state.packageCode)
					modules.set(module, true);
			}
			// Modules restored from a disk build cache have no SemanticModel yet: build their declaration/type index
			// without re-typing their bodies so cross-module hover, completion and go-to-definition resolve them.
			for (name in build.names) {
				var state = build.context.state.modules.get(name);
				if (state != null && state.semanticModel == null)
					modules.set(name, true);
			}
		}
		return modules;
	}

	/**
	 * When an indexing analysis (such as `LanguageService`) warm-boots from a disk build cache, restored units carry released
	 * headers (`TypedFunction.releasedReaches != null`) without body expressions. Select those units for modules whose bodies
	 * must be indexed now so their locals and expressions are typed and indexed, while leaving untouched dependency and stdlib
	 * modules restored without re-typing.
	 */
	static function selectReleasedIndexedBodies(build:FrontendBuild, selected:Map<String, Bool>):Void {
		var context = build.context,
			indexedBodies = context.indexedBodyModules,
			owners = build.semanticAssembly.owners;
		for (name in build.names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			if (indexedBodies != null) {
				if (!indexedBodies.exists(name))
					continue;
			} else if (state.source.isStandardLibrarySource || state.packageCode)
				continue;
			for (unitName => unit in state.units.all)
				if (unit.typed != null && unit.typed.releasedReaches != null
					&& owners.exists(unitName)
					&& !selected.exists(unitName))
					selected.set(unitName, true);
		}
	}

	/**
	 * The interface defaults this build selects (`SemanticAssemblyResult.defaultUnits`), from its own declarations of them: a program
	 * kept from the last build (`SemanticProgram.replaceBodies`) keeps the bodies its interfaces had.
	 */
	static function selectedDefaults(build:FrontendBuild):Array<compiler.types.typing.ProgramTyper.SelectedDefault> {
		var assembly = build.semanticAssembly, result:Array<compiler.types.typing.ProgramTyper.SelectedDefault> = [];
		for (declaration in assembly.canonicalProgram.interfaces)
			for (method in declaration.methods)
				if (method.isDefault == true && assembly.selected.exists(declaration.name + "." + method.name))
					result.push({contract: declaration, method: method});
		return result;
	}

	/** What `@:only` left out of the modules `names` for the build's target, by type and by `Type.member`. */
	static function leftOutDeclarations(context:CompilationContext,
			names:Array<String>):Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> {
		var result:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null)
				for (declaration in state.leftOut)
					result.set(declaration.member == null
						? declaration.type : declaration.type + "." + declaration.member,
						declaration);
		}
		return result;
	}

	/**
	 * What the typer takes of the build's declarations from the session: the declaration keys of each module, put in the session's
	 * database, the kept ones for a module that keeps its canonical declarations (`SessionState.declarationKeys`); and the signatures
	 * of the unannotated functions earlier builds typed (`ModuleState.inferredSignatures`), read from the module that owns each, which
	 * the typer gives the functions it does not type again.
	 */
	static function keptDeclarations(context:CompilationContext, names:Array<String>, owners:Map<String, String>,
			typeUses:Map<String, compiler.types.typing.ProgramTypeUses>):compiler.types.typing.ProgramTyper
		.KeptDeclarations {
		var state = context.state, kind = state.declarationKeys, moduleKeys = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null)
				continue;
			var id = state.inputs.moduleId(name), kept = kind.kept(id);
			if (kept == null
				|| !kept.madeFrom(module.canonicalClasses, module.canonicalAbstracts, module.canonicalEnums,
				module.canonicalInterfaces, module.canonicalProgramFunctions))
				kept = new compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys(module.canonicalClasses,
					module.canonicalAbstracts, module.canonicalEnums, module.canonicalInterfaces,
					module.canonicalProgramFunctions);
			moduleKeys.push(kind.put(state.queries, id, kept));
		}
		var modules = state.modules;
		function signature(key:String):Null<compiler.types.DeclarationTypes.InferredSignature> {
			var owner = owners.get(key), module = owner == null ? null : modules.get(owner);
			return module == null ? null : module.inferredSignatures.get(key);
		}
		var previous = state.programTypeUses, keepsSession = context.options.keepSession;
		return {moduleKeys: moduleKeys,
			signature: signature,
			check: context.options.checkReuse,
			typeUses: keepsSession ? name -> previous.get(name) : null,
			keepTypeUses: keepsSession ? (name, uses) -> typeUses.set(name, uses) : null,
			keptFunction: name -> {
				var owner = owners.get(name), module = owner == null ? null : modules.get(owner);
				module == null ? null : module.units.typed(name);
			},
				declares: name -> owners.exists(name)};
	}

	/** Indexes the bodies this build checked alone (`FrontendBuild.checkedBodies`) in their modules. */
	static function indexCheckedBodies(build:FrontendBuild,
			bodies:Array<compiler.types.typing.TypingMetrics.CheckedBody>):Void {
		var context = build.context,
			assembly = build.semanticAssembly,
			indexedBodies = context.indexedBodyModules;
		for (body in bodies) {
			var module = assembly.owners.get(body.unit) ?? assembly.defaultUnits.get(body.unit);
			if (module == null || !build.reindexedModules.exists(module))
				continue;
			var state = context.state.modules.get(module), model = state == null ? null : state.semanticModel;
			if (model != null) {
				if (indexedBodies == null || indexedBodies.exists(module))
					model.index.indexTypedFunction(body.typed, context.state.semanticWorkspace.resolveSymbolId,
						context.state.semanticWorkspace.resolveEnumCaseId, build.token, body.ownerKind);
				else
					model.index.indexTypedSignature(body.typed, context.state.semanticWorkspace.resolveSymbolId);
			}
		}
	}

	public static function publishIndex(build:FrontendBuild):Void {
		if (build.indexSemantics) {
			indexTypedInitializers(build.context, build.typed(), build.reindexedModules);
			indexCheckedBodies(build, build.checkedBodies);
			// An unannotated function's signature, as the table gave it, also where this build did not index its body.
			for (module in build.reindexedModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						for (unit in state.units.all)
							if (unit.typed != null && unit.typed.releasedReaches != null)
								model.index.indexTypedSignature(unit.typed,
									build.context.state.semanticWorkspace.resolveSymbolId);
					for (key => signature in state.inferredSignatures)
						recordInferredSignature(build.context, module, key, signature);
				}
			}
		}
		build.allocationAfterIndexPublication = AllocationMeter.sample();
	}

	/**
	 * What unchanged cached functions, and the generated functions they call, still take from the previous typed program:
	 * generic owners and the other generated classes (no source declares them) they refer to, and the static fields they read.
	 */
	static function retainedFromPrevious(context:CompilationContext, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>, lowerToIr:Bool):Null<RetainedFromPrevious> {
		var result:Map<String, Bool> = [],
			retainedEnums:Map<String, Bool> = [],
			previous = context.state.typedDeclarations;
		if (previous == null)
			return null;
		// As pruning keeps them (`pruneModule`): not typed again, and neither the helper nor its origin invalidated.
		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [],
			facts = context.state.declarationFacts;
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
					var fn = state.units.typed(name);
					if (fn != null && !selected.exists(name) && !invalidated.exists(name)
						&& (fn.origin == null || !invalidated.exists(fn.origin))) {
						var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
							name));
						if (record != null && record.standalone)
							helpers.set(name, fn);
					}
				}
		}
		// A generic owner specialization is a unit like a helper: the last build's is kept while nothing it read changed since. It
		// is typed as a whole, its methods with it, and each method keeps a record of its own: one of them invalidated (a function
		// specialization it calls was) types the owner again, which asks again for what its methods call.
		var specializations:Map<String, compiler.types.typing.RetainedFromPrevious.OwnerSpecialization> = [],
			kept = context.state.ownerSpecializations;
		function methodInvalidated(entry:compiler.types.TypedAst.TypedClass):Bool {
			for (method in entry.methods)
				if (invalidated.exists(method.name))
					return true;
			return false;
		}
		for (entry in previous.classes)
			if (entry.specializationOrigin != null) {
				var specialization = kept.kept(IrSymbol.of(entry.name).id),
					record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
						entry.name));
				if (specialization != null && specialization.typed == entry && record != null
					&& !invalidated.exists(entry.name) && !methodInvalidated(entry))
					specializations.set(entry.name, specialization);
			}
		// A generated class is named as one (`ModuleFunctionEdges.generatedTypeName`): a source declaration removed by this edit is
		// absent from the new program too, and is not one.
		var known:Map<String, Bool> = [
			for (entry in previous.classes)
				if (entry.specializationOrigin != null
				|| ModuleFunctionEdges.generatedTypeName(entry.name)) entry.name => true
		],
			knownEnums:Map<String, Bool> = [
				for (entry in previous.enums)
					if (entry.specializationOrigin != null) entry.name => true
			];
		if (Maps.isEmpty(known) && Maps.isEmpty(knownEnums))
			return {
				declarations: previous,
				classes: result,
				enums: retainedEnums,
				helpers: helpers,
				specializations: specializations
			};
		// A type-only request has no complete IR graph to inspect.
		if (!lowerToIr)
			return {
				declarations: previous,
				classes: known,
				enums: knownEnums,
				helpers: helpers,
				specializations: specializations
			};
		if (context.options.checkReuse)
			for (names in [known, knownEnums])
				for (name in names.keys())
					if (!ModuleFunctionEdges.generatedTypeName(name))
						throw new InternalError('generated type "$name" is not named as one');
		// Every function that stays in the program counts, not only those a source function reaches: later IR passes rewrite
		// the cached bodies (a call to a key path helper is inlined into its callers), so the helpers and generated bodies
		// left behind are the ones that still name the classes and static fields they need. The methods of a generated class
		// and the helpers of an enum specialization are the exception: they name their own type, so they count only once
		// something else retains it. So is a generic function's specialization, with what was made inside it: it stays only
		// while a caller that stays asks for it (`programUnits`), so it counts once the record of a unit that is kept
		// names it. A function that belongs to none of these and names no generated type has nothing to retain, so only the
		// functions a module's edges list are read (`ModuleFunctionEdges`).
		var membersByOwner:Map<String, Array<RetentionEntry>> = [],
			membersByEnum:Map<String, Array<RetentionEntry>> = [],
			membersBySpecialization:Map<String, Array<RetentionEntry>> = [],
			enumsByHash:Map<String, String> = [];
		function addMember(table:Map<String, Array<RetentionEntry>>, owner:String, member:RetentionEntry):Void {
			var members = table.get(owner);
			if (members == null) {
				members = [];
				table.set(owner, members);
			}
			members.push(member);
		}
		for (name in knownEnums.keys()) {
			var hash = EnumRuntimeType.specializationHash(name);
			if (hash != null)
				enumsByHash.set(hash, name);
		}
		var anySelected = !Maps.isEmpty(selected),
			calledAgain = helpersMadeAgain(context.state, modules, selected, invalidated, owners);
		var pending:Array<RetentionEntry> = [];
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => entry in ModuleFunctionEdges.retention(state, context.state.unitIrFacts)) {
					if (anySelected && typedAgainIn(state, selected, name))
						continue;
					var helperOf = entry.enumHash == null ? null : enumsByHash.get(entry.enumHash);
					if (entry.owner != null)
						addMember(membersByOwner, entry.owner, entry);
					else if (helperOf != null)
						addMember(membersByEnum, helperOf, entry);
					else if (entry.specialization != null)
						addMember(membersBySpecialization, entry.specialization, entry);
					else if (entry.mentions != null && (!calledAgain.exists(name) || calledAgain.get(name)))
						pending.push(entry);
				}
		}
		var reachedUnits:Map<String, Bool> = [];
		function reach(record:Null<compiler.semantic.DeclarationFacts.UnitReads>):Void {
			var asked = record == null ? null : record.specializations;
			if (asked != null)
				for (fact in asked) {
					var unit = facts.name(fact);
					if (reachedUnits.exists(unit))
						continue;
					reachedUnits.set(unit, true);
					var members = membersBySpecialization.get(unit);
					if (members != null)
						for (member in members)
							pending.push(member);
					reach(facts.unitRecord(fact));
				}
		}
		function reachFrom(unit:String):Void
			reach(facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit)));
		// The kept units ask for the specializations their records name: a unit typed again asks while it is typed, a
		// specialization or a specialized owner's member only once it is reached, and a function its module no longer declares
		// not at all.
		var inBuild:Map<String, Bool> = [for (module in modules) module => true];
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record == null || record.specializations == null || !inBuild.exists(record.module))
				continue;
			var unit = facts.name(id),
				holder = context.state.modules.get(record.module),
				fn = holder == null ? null : holder.units.typed(unit);
			if (selected.exists(unit) || invalidated.exists(unit)
				|| compiler.semantic.GeneratedNames.isOwnerSpecialization(unit)
				|| fn != null && (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				|| fn.originKind == null && !owners.exists(unit)))
				continue;
			reach(record);
		}
		function retain(className:String):Void {
			if (result.exists(className))
				return;
			result.set(className, true);
			var members = membersByOwner.get(className);
			if (members != null)
				for (member in members)
					pending.push(member);
			reachFrom(className);
		}
		function retainEnum(enumName:String):Void {
			if (retainedEnums.exists(enumName))
				return;
			retainedEnums.set(enumName, true);
			var members = membersByEnum.get(enumName);
			if (members != null)
				for (member in members)
					pending.push(member);
		}
		while (true) {
			var entry = pending.pop();
			if (entry == null)
				break;
			// A specialized owner's member asks for what its body calls once the owner is retained.
			if (entry.owner != null)
				reachFrom(entry.name);
			var named = entry.mentions;
			if (named == null)
				continue;
			for (target in named.classes)
				if (known.exists(target))
					retain(target);
			for (target in named.enums)
				if (knownEnums.exists(target))
					retainEnum(target);
		}
		return {
			declarations: previous,
			classes: result,
			enums: retainedEnums,
			helpers: helpers,
			specializations: specializations
		};
	}

	/**
	 * The helpers made for a function this build types again, directly or for such a helper, each with whether it still counts
	 * for `retainedFromPrevious`. Typing the function makes the helper again if it still asks for it, and asks then for what the
	 * helper names; otherwise the prune keeps the helper only for a unit that stays and asked for it (`ProgramUnits`, after typing),
	 * which before typing `ModuleFunctionEdges.stillCalled` estimates from the calls, so only then does it count before typing. A helper is held by the module of its origin, so only
	 * the modules of the functions typed again are read.
	 */
	static function helpersMadeAgain(session:SessionState, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>):Map<String, Bool> {
		var result:Map<String, Bool> = [], holders:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var module = owners.get(name) ?? FrontendCompilation.initializerModule(name, owners);
			if (module != null)
				holders.set(module, true);
		}
		for (module in holders.keys()) {
			var state = session.modules.get(module);
			if (state == null)
				continue;
			function madeAgain(fn:compiler.types.TypedAst.TypedFunction):Bool {
				var origin = fn.origin;
				if (fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Helper || origin == null)
					return false;
				if (typedAgainIn(state, selected, origin))
					return true;
				var parent = state.units.typed(origin);
				return parent != null && madeAgain(parent);
			}
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (madeAgain(fn))
					result.set(name, false);
			}
		}
		if (!Maps.isEmpty(result)) {
			var called = ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
				(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated, session.declarationFacts,
				session.unitIrFacts);
			for (name in called.keys())
				if (result.exists(name))
					result.set(name, true);
		}
		return result;
	}

	/**
	 * Whether `name`, a function `state` holds, is typed again before retention's question is answered: it is selected, or it is
	 * made with a body that is (a dispatch entry, a lambda), so that what it names is asked for while that body is typed.
	 */
	static function typedAgainIn(state:ModuleState, selected:Map<String, Bool>, name:String):Bool {
		if (selected.exists(name))
			return true;
		var target = compiler.types.typing.DefaultArguments.dispatchTarget(name);
		if (target != null)
			return typedAgainIn(state, selected, target);
		var fn = state.units.typed(name);
		return fn != null && fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda && fn.origin != null
			&& typedAgainIn(state, selected, fn.origin);
	}

	/** Body-only semantic reuse keeps every previous declaration, so it is valid only for an identical declaration set. */
	static function sameDeclarations(previous:AstProgram, current:AstProgram):Bool {
		// Structural type signatures ignore field order and metadata, which the codec reads from the declaration.
		if (previous.aliases.length != current.aliases.length)
			return false;
		for (index in 0...current.aliases.length)
			if (previous.aliases[index] != current.aliases[index]
				&& !compiler.syntax.CanonicalDigest.sameAliases(previous.aliases[index], current.aliases[index],
				PositionsCount.Ignored))
				return false;
		return sameNames([for (decl in previous.enums) decl.name], [for (decl in current.enums) decl.name])
			&& sameNames([for (decl in previous.abstracts) decl.name], [for (decl in current.abstracts) decl.name])
			&& sameNames([for (decl in previous.abstracts) if (decl.values != null) decl.name],
			[for (decl in current.abstracts) if (decl.values != null) decl.name])
			&& sameNames([for (decl in previous.interfaces) decl.name], [for (decl in current.interfaces) decl.name])
			&& sameNames([for (decl in previous.classes) decl.name], [for (decl in current.classes) decl.name])
			&& sameNames([for (decl in previous.functions) decl.name], [for (decl in current.functions) decl.name]);
	}

	static function sameNames(previous:Array<String>, current:Array<String>):Bool {
		if (previous.length != current.length)
			return false;
		var known = [for (name in previous) name => true];
		for (name in current)
			if (!known.exists(name))
				return false;
		return true;
	}

	/**
	 * Every module typing called into without the source naming it was in the graph before anything was typed (`RuntimeType`
	 * declares them; `seedRuntimeModules` and `ModuleAnalyzer.addTypeDependencies` add them). A module missing here is a typer
	 * rule whose module `RuntimeType` does not declare: fail, naming it, and compile nothing typed without it.
	 */
	static function checkTypedRuntimeDependencies(context:CompilationContext, dependencies:Array<{
		var functionName:String;
		var target:String;
	}>, names:Array<String>):Void {
		var program = [for (name in names) name => true];
		for (dependency in dependencies) {
			if (!compiler.runtime.RuntimeType.isTypedDependency(dependency.target))
				throw new InternalError('Typing made "${dependency.functionName}" call "${dependency.target}", which RuntimeType does not declare, so the graph does not add it');
			// Only targets without native dynamic objects (Wasm) call the stdlib's class; elsewhere the dependency is unused.
			if (dependency.target == StdlibNames.DYNAMIC_OBJECT && !context.isWasmTarget())
				continue;
			var module = context.moduleAnalyzer.loadSourceModuleDependency(dependency.target);
			if (module == null || !program.exists(module))
				throw new InternalError('Module "${dependency.target}", which typing made "${dependency.functionName}" call, is not in the program');
		}
	}

	static function indexTypedInitializers(context:CompilationContext, typed:TypedProgram,
			reindexedModules:Map<String, Bool>):Void {
		var models = modelsByClass(context, reindexedModules);
		for (classDecl in typed.classes) {
			var owning = models.get(classDecl.name);
			if (owning != null)
				for (model in owning)
					for (field in classDecl.fields)
						if (field.initializer != null)
							model.index.indexTypedInitializer(classDecl.name + "." + field.name, field.type,
								field.initializer,
								context.state.semanticWorkspace.resolveSymbolId,
								context.state.semanticWorkspace.resolveEnumCaseId);
		}
	}

	/** The semantic models of `modules`, by the qualified name of each class they declare: looked up per class, not searched. */
	static function modelsByClass(context:CompilationContext,
			modules:Map<String, Bool>):Map<String, Array<compiler.semantic.SemanticModel>> {
		var result:Map<String, Array<compiler.semantic.SemanticModel>> = [];
		for (module in modules.keys()) {
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			for (classDecl in model.program.classes) {
				var name = ModuleCanonicalizer.typePath(module, model.program.packageName, classDecl.name,
					classDecl.visibility),
					owning = result.get(name);
				if (owning == null)
					result.set(name, [model]);
				else if (owning.indexOf(model) < 0)
					owning.push(model);
			}
		}
		return result;
	}

	static inline function now():Float
		return Sys.time() * 1000.0;

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();
}
