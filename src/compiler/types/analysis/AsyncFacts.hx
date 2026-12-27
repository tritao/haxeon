package compiler.types.analysis;

import compiler.core.InternalError;
import compiler.syntax.AsyncPlan;
import compiler.syntax.AsyncPlan.AsyncSlot;
import compiler.syntax.AsyncPlan.AsyncState;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;

/** One fact a state of an `async` body begins with (`FlowFacts`). */
private typedef CarriedFact = {
	final place:FlowPlace;
	final type:CompilerType;
	final stable:Bool;
	final views:Null<Array<CompilerType>>;
}

/**
 * Carries flow facts between the states of a lowered `async` body (`AsyncPlan`), whose statements the typer meets as the cases
 * of one `switch`: a state begins with what every jump to it proved. Where other code may have run in between, after an `await`,
 * around a loop, or on the way to a handler, only a fact no other code can falsify is carried: one of a local that nothing
 * else writes, or of a place read from one through final fields. The lowerer orders the states so that but for the jumps back of
 * a loop, a state follows every state that jumps to it.
 */
final class AsyncFacts {
	public final plan:AsyncPlan;

	/** What every jump to a state seen so far proved; null for a state with none. */
	final carried:Array<Null<Array<CarriedFact>>> = [];

	/** What each state began with; null for one not typed yet. */
	final entered:Array<Null<Array<CarriedFact>>> = [];

	public function new(plan:AsyncPlan) {
		this.plan = plan;
		carried.resize(plan.states.length);
		entered.resize(plan.states.length);
	}

	/** The state is set to `state` in `scope`, which the step then leaves. */
	public function jump(state:Int, scope:Scope):Void {
		if (state < 0)
			return;
		if (entered[state] != null) {
			var target = plan.states[state];
			// What was carried into these holds whichever way control comes back.
			if (target.rewritten == null)
				throw new InternalError('State $state of an async body is typed before a state that jumps to it');
			return;
		}
		var facts:Array<CarriedFact> = [];
		scope.eachFact((place, type, stable, views) -> {
			facts.push({
				place: place,
				type: type,
				stable: stable,
				views: views
			});
		});
		var known = carried[state];
		carried[state] = known == null ? facts : common(known, facts);
	}

	static function common(left:Array<CarriedFact>, right:Array<CarriedFact>):Array<CarriedFact> {
		var others:Map<FlowPlace, CarriedFact> = [for (fact in right) fact.place => fact];
		var result:Array<CarriedFact> = [];
		for (fact in left) {
			var other = others.get(fact.place);
			if (other != null && TypeRelations.equals(fact.type, other.type))
				result.push({
					place: fact.place,
					type: fact.type,
					stable: fact.stable && other.stable,
					views: Scope.commonViews(fact.views, other.views)
				});
		}
		return result;
	}

	/** `scope`, new, is where the statements of `state` are typed. The exception dispatch's cases name states typed already. */
	public function enter(state:Int, scope:Scope):Void {
		if (entered[state] != null)
			return;
		var target = plan.states[state],
			facts = target.handles >= 0 ? entered[target.handles] : carried[state],
			begun:Array<CarriedFact> = [];
		if (facts != null)
			for (fact in facts)
				if (survives(fact, target, scope)) {
					scope.adoptFact(fact.place, fact.type, fact.stable, fact.views);
					begun.push(fact);
				}
		entered[state] = begun;
	}

	static function survives(fact:CarriedFact, target:AsyncState, scope:Scope):Bool {
		var interrupted = target.resumes || target.rewritten != null, place = fact.place, local = place.bindingLocal();
		if (local != null)
			return isSourceLocal(local, scope) && (!interrupted || isOwn(local, scope));
		if (interrupted && !fact.stable)
			return false;
		final rewritten = target.rewritten;
		return !place.passes(read -> switch read.step {
			case LocalRoot(root):
				scope.localBinding(root) == null || (interrupted && !isOwn(root, scope))
					|| (rewritten != null && writes(rewritten, root));
			case CapturedRoot(_): true;
			default: false;
		});
	}

	/** Whether `local` is visible in `scope` and no temporary of the lowering, whose states test those afresh. */
	static function isSourceLocal(local:TypedLocal, scope:Scope):Bool {
		var binding = scope.localBinding(local);
		return binding != null && (binding.receiver || binding.declaration >= 0);
	}

	/** Whether the step holds `local` by value, so that nothing writes it: a cell is shared with what else captures it. */
	static function isOwn(local:TypedLocal, scope:Scope):Bool {
		var binding = scope.localBinding(local);
		return binding != null && scope.isCaptured(binding) && !scope.isCellCaptured(binding);
	}

	static function writes(slots:Array<AsyncSlot>, local:TypedLocal):Bool {
		var slot = local.asyncSlot;
		return slot != null && slots.indexOf(slot) >= 0;
	}
}
