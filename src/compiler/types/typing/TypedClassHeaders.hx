package compiler.types.typing;

import compiler.core.InternalError;
import compiler.semantic.GeneratedNames;
import compiler.semantic.WarmLineage;
import compiler.syntax.Ast.AstClass;
import compiler.types.TypedAst.TypedClass;

/** What an incremental refresh does to the kept classes (`TypedClassHeaders.plan`). */
typedef ClassRefreshPlan = {
	/** The classes typed again, by name. */
	final refreshing:Map<String, Bool>;

	/** The kept classes to visit, ascending: those typed again and those whose base specialization is asked for again. */
	final visits:Array<Int>;

	/** The replaced classes that stay as the kept ones have them, for a later build. */
	final stale:Array<Int>;
}

/**
 * The facts about the declared classes of a typed program that no body edit changes, by their index in the kept classes, so that
 * a warm build finds those it types again without reading every class (`ProgramTyperReuse.classesToRefresh`,
 * `ProgramTyperReuse.cachedDeclarations` find the same). The declarations themselves are read from the program being typed.
 */
class TypedClassHeaders {
	/** The classes these describe: the declared ones are first, in the program's order without the extern ones. */
	public final typed:Array<TypedClass>;

	/** How many declared classes there are. */
	final declared:Int;

	/** By kept index, the class's position in the program: ascending, so a position's kept index is found in it. */
	final positions:Array<Int>;

	/** A generic class with a field whose type depends on its initializer is typed again in every build. */
	final alwaysRefreshed:Array<Int>;

	/** The classes with a field whose type the source leaves out. */
	final unannotated:Array<Int>;

	/** The classes whose base is a specialization, which a build that keeps them asks for again. */
	final specializedBases:Array<Int>;

	/** The classes with native layouts. */
	final layouts:Array<Int>;

	function new(typed:Array<TypedClass>, positions:Array<Int>, alwaysRefreshed:Array<Int>, unannotated:Array<Int>,
			specializedBases:Array<Int>, layouts:Array<Int>) {
		this.typed = typed;
		this.declared = positions.length;
		this.positions = positions;
		this.alwaysRefreshed = alwaysRefreshed;
		this.unannotated = unannotated;
		this.specializedBases = specializedBases;
		this.layouts = layouts;
	}

	/** These headers for `classes`, which were made from the described ones with the same declared classes first. */
	public function forTyped(classes:Array<TypedClass>):TypedClassHeaders
		return new TypedClassHeaders(classes, positions, alwaysRefreshed, unannotated, specializedBases, layouts);

	/**
	 * The headers of `cached`, whose declarations are `declarations` (`ProgramTyperReuse.cachedDeclarations`); null when the
	 * declared classes are not its first, in `parsed`'s order.
	 */
	public static function of(parsed:Array<AstClass>, cached:Array<TypedClass>,
			declarations:Array<Null<AstClass>>):Null<TypedClassHeaders> {
		var positions:Array<Int> = [], next = 0, index = 0;
		while (index < cached.length && declarations[index] != null) {
			var declaration = declarations[index];
			while (next < parsed.length && parsed[next] != declaration)
				next++;
			if (next == parsed.length)
				return null;
			positions.push(next++);
			index++;
		}
		while (index < cached.length)
			if (declarations[index++] != null)
				return null;
		var headers = new TypedClassHeaders(cached, positions, [], [], [], []);
		for (kept in 0...positions.length) {
			var declaration = parsed[positions[kept]], cachedClass = cached[kept];
			if (ProgramTyperReuse.refreshesAlways(declaration))
				headers.alwaysRefreshed.push(kept);
			for (field in declaration.fields)
				if (field.type == null) {
					headers.unannotated.push(kept);
					break;
				}
			if (declaration.base != null
				&& (cachedClass.base == null || GeneratedNames.isOwnerSpecialization(cachedClass.base)))
				headers.specializedBases.push(kept);
			if (cachedClass.isNativeValue || cachedClass.isFlat)
				headers.layouts.push(kept);
		}
		return headers;
	}

	/** Registers the kept native layouts, as `ProgramTyperReuse.bindCachedNativeLayouts` does for every kept class. */
	public function bindNativeLayouts(session:TypingSession):Void {
		var classes = [for (index in layouts) typed[index]];
		for (index in declared...typed.length)
			classes.push(typed[index]);
		ProgramTyperReuse.bindCachedNativeLayouts(session, classes);
	}

	/**
	 * What refreshing the kept classes does when only the declarations at `stale` were replaced since they were typed; null when a
	 * method with an inferred signature is typed again, which the subclasses inheriting it are then checked for.
	 */
	public function plan(parsed:Array<AstClass>, selected:Null<Map<String, Bool>>, owners:Map<String, Bool>,
			stale:Array<Int>):Null<ClassRefreshPlan> {
		var candidates:Array<Int> = [], replaced:Array<Int> = [];
		for (position in stale) {
			var index = keptIndex(position);
			if (index >= 0)
				replaced.push(index);
		}
		WarmLineage.union(candidates, replaced, declaredAmong(owners));
		var all:Array<Int> = [];
		WarmLineage.union(all, candidates, alwaysRefreshed);
		var refreshing:Map<String, Bool> = [], refreshed:Array<Int> = [];
		for (index in all) {
			var declaration = parsed[positions[index]], cachedClass = typed[index];
			if (ProgramTyperReuse.refreshesAlways(declaration)
				|| (selected != null
				&& (owners.exists(cachedClass.name) || declaration.span.file.origin != cachedClass.span.file.origin))) {
				if (ProgramTyperReuse.hasSelectedInferredMethod(declaration, selected))
					return null;
				refreshing.set(cachedClass.name, true);
				refreshed.push(index);
			}
		}
		var visits:Array<Int> = [];
		WarmLineage.union(visits, refreshed, specializedBases);
		// Without selected bodies the files are not compared, so a replaced class still waits for that.
		var remaining = selected != null ? [] : [
			for (index in replaced)
				if (!refreshing.exists(typed[index].name)) positions[index]
		];
		return {refreshing: refreshing, visits: visits, stale: remaining};
	}

	/** Gives the unannotated fields of the classes `plan` keeps their types (`ProgramTyperReuse.seedFieldTypes`). */
	public function seedFieldTypes(parsed:Array<AstClass>, plan:ClassRefreshPlan, types:DeclarationTypeTable):Void
		for (index in unannotated)
			if (!plan.refreshing.exists(typed[index].name))
				ProgramTyperReuse.seedFieldTypes(parsed[positions[index]], typed[index], types);

	/** `ProgramTyperReuse.refreshCachedClasses` over the classes `plan` visits. */
	public function refresh(parsed:Array<AstClass>, selected:Null<Map<String, Bool>>, plan:ClassRefreshPlan,
			requestBaseOwner:(AstClass) -> Void,
			typeClass:(AstClass, Null<Map<String, Bool>>) -> TypedClass):Array<TypedClass> {
		var result = typed.copy();
		for (index in plan.visits) {
			var cachedClass = typed[index], declaration = parsed[positions[index]];
			if (cachedClass.name != declaration.name)
				throw new InternalError('Kept class "${cachedClass.name}" is at the place of "${declaration.name}"');
			if (plan.refreshing.exists(cachedClass.name))
				result[index] = ProgramTyperReuse.mergeRefreshedClass(typeClass(declaration, selected), cachedClass,
					selected);
			else
				requestBaseOwner(declaration);
		}
		return result;
	}

	/** The kept index of the declared class at `position` in the program, or -1 when the class there is not kept. */
	function keptIndex(position:Int):Int {
		var low = 0, high = declared;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (positions[middle] < position)
				low = middle + 1;
			else
				high = middle;
		}
		return low < declared && positions[low] == position ? low : -1;
	}

	/** The kept indices of the declared classes `names` holds, ascending. */
	function declaredAmong(names:Map<String, Bool>):Array<Int>
		return compiler.core.Maps.isEmpty(names)
			? [] : [for (index in 0...declared) if (names.exists(typed[index].name)) index];

	/** `classes`, made from these kept ones, without the specializations among those after the declared classes. */
	public function withoutSpecializations(classes:Array<TypedClass>):Array<TypedClass> {
		var result = classes.slice(0, declared);
		for (index in declared...classes.length)
			if (classes[index].specializationOrigin == null)
				result.push(classes[index]);
		return result;
	}

	/** The kept indices of the classes `selected` functions are members of, with those after the declared ones, ascending. */
	public function ownedIndices(owners:Map<String, Bool>, classes:Array<TypedClass>):Array<Int> {
		var result = declaredAmong(owners);
		for (index in declared...classes.length)
			result.push(index);
		return result;
	}
}
