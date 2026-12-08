package compiler.types.typing;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.types.analysis.AstScan;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.FlowPlace.FlowRegion;
import compiler.types.analysis.Scope;

/**
 * Flow facts hold where they are established, but a loop body runs again after itself: what one iteration changes is
 * gone by the next, and by the time the loop ends. Anything the body might change is therefore forgotten on entering
 * the loop, which is also where the facts leave it.
 */
class LoopFlow {
	/** The same for a comprehension, whose predicate and result expressions run once per item. */
	public static function enterExpressions(session:TypingSession, scope:Scope, expressions:Array<AstExpression>,
			span:SourceSpan,
			?loopVariables:Array<String>):Void
		enter(session, scope, [for (expression in expressions) Expression(expression, span)], loopVariables, span);

	/**
	 * The declarations the loop writes: from the body's resolution when it knows the loop at `loopSpan`, else, for syntax
	 * the typer built, by resolving `statements` within the locals visible in `scope`.
	 */
	static function assignedIn(session:TypingSession, scope:Scope, statements:Array<AstStatement>,
			loopSpan:Null<SourceSpan>):Map<String, Bool> {
		var resolution = session.currentContext.resolution,
			resolved = resolution == null || loopSpan == null ? null : resolution.writesInLoop(loopSpan.start);
		return resolved != null ? resolved : BodyResolution.of([], statements, scope.visibleDeclarations()).writes();
	}

	/**
	 * Forget, in `scope`, every fact the loop made of `statements` could invalidate. `loopVariables` are the names the
	 * loop itself binds (a for-in's element), which are locals of the body even though the loop scope is not open yet.
	 */
	public static function enter(session:TypingSession, scope:Scope, statements:Array<AstStatement>,
			?loopVariables:Array<String>, ?loopSpan:SourceSpan):Void {
		var assigned = assignedIn(session, scope, statements, loopSpan), visible = scope.loopLocals();
		for (binding in visible.innermost)
			if (assigned.exists(binding.declaration))
				scope.invalidateBinding(binding);
		var locals = visible.names,
			privateMaps = visible.privateMaps,
			arrays = visible.arrays,
			maps = visible.primitiveMaps;
		if (loopVariables != null)
			for (name in loopVariables)
				if (name != null) {
					locals.push(name);
					// The loop binding shadows an outer collection, even before its scope is opened.
					privateMaps.remove(name);
					arrays.remove(name);
					maps.remove(name);
				}
		var stores = session.bodyStores(statements, locals, session.currentContext.lexicalOwner, privateMaps, arrays,
			maps);
		if (stores == null)
			session.invalidateUnknownCall(scope);
		else {
			// Stores forget only what the same store forgets in straight-line code, and also map-entry facts, which a
			// later iteration's store could falsify, including facts about array elements reached through aliases.
			for (field in stores.fields)
				scope.invalidateField(field);
			if (stores.indexed) {
				scope.invalidateRegion(FlowRegion.MAP_ENTRIES);
				scope.invalidateRegion(FlowRegion.ARRAY_ENTRIES);
			}
		}
		if (AstScan.mayRemoveMapEntries(statements))
			scope.eraseRegion(FlowRegion.MAP_ENTRIES);
	}
}
