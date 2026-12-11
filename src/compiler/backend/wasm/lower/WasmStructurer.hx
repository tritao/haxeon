package compiler.backend.wasm.lower;

import compiler.core.InternalError;
import compiler.ir.cfg.IrBodyGraph;

/**
 * The facts needed to emit a reducible CFG as structured Wasm control flow, after Ramsey, "Beyond Relooper" (ICFP
 * 2022). Every loop header becomes a `loop`, every node reached by two or more forward edges becomes the end of a
 * `block` that its immediate dominator opens, and a branch to either is a `br` to that frame. Any other target has a
 * single forward predecessor and is emitted inline at the branch. A try's handler is a merge node too: the graph
 * gives it an edge from every block it covers (`IrBodyGraph.reset` with handler edges), so all of them are laid out
 * inside its `block` and an exception reaches it with a `br`.
 *
 * Every function is laid out this way. Reducibility, with the handler edges, and one active handler per block are the
 * requirements, and the IR verifier holds every body to both (`IrVerifier.verifyHandlers`): any shape of nested loops,
 * early exits, `break`, `continue` and try regions structures.
 */
class WasmStructurer {
	public final functionName:String;

	/** The function's graph with handler edges (`IrBodyGraph.reset`). */
	public final graph:IrBodyGraph;

	final loopHeaders:Map<Int, Bool> = [];
	final mergeNodes:Map<Int, Bool> = [];
	final mergeChildren:Map<Int, Array<Int>> = [];

	public function new(functionName:String, graph:IrBodyGraph) {
		this.functionName = functionName;
		this.graph = graph;
		// The verifier rejects both, but a release build skips it, and either would lay the function out wrong.
		var from = graph.irreducibleSource();
		if (from >= 0)
			throw new InternalError('Wasm cannot structure $functionName: the edge from block $from to block ${graph.irreducibleTarget} '
				+ 'closes a cycle that block ${graph.irreducibleTarget} does not head');
		if (!graph.staticHandlers)
			throw new InternalError('Wasm cannot structure $functionName: the handler active in a try region differs by path');
		var handler = graph.handlerWithoutCatch();
		if (handler >= 0)
			throw new InternalError('Wasm cannot structure $functionName: handler block $handler does not begin with its Catch');
		plan();
	}

	/** Whether `to` dominates `from`, which for a reducible CFG is exactly when the edge returns to a loop header. */
	public function isBackEdge(from:Int, to:Int):Bool
		return graph.dominates(to, from);

	public function isLoopHeader(id:Int):Bool
		return loopHeaders.exists(id);

	/** Whether two or more forward edges enter the block, so its code is laid out after a `block` rather than inline. */
	public function isMergeNode(id:Int):Bool
		return mergeNodes.exists(id);

	/** The merge nodes the block immediately dominates, in reverse postorder (the order their code is laid out). */
	public function mergeChildrenOf(id:Int):Array<Int> {
		var children = mergeChildren.get(id);
		return children == null ? [] : children;
	}

	function plan():Void {
		var forwardEdges:Map<Int, Int> = [];
		for (to in graph.order) {
			for (edge in 0...graph.predecessorCount(to)) {
				var from = graph.predecessor(to, edge);
				if (isBackEdge(from, to))
					loopHeaders.set(to, true);
				else
					forwardEdges.set(to, (forwardEdges.exists(to) ? forwardEdges.get(to) : 0) + 1);
			}
		}
		// Reverse postorder, so each list below is already in layout order. A handler is entered by a branch from the code
		// it covers, never inline, so it always follows a `block`.
		for (id in graph.order)
			if (forwardEdges.exists(id) && forwardEdges.get(id) >= 2 || graph.isHandler(id)) {
				mergeNodes.set(id, true);
				var parent = graph.immediateDominator(id);
				if (parent < 0 || parent == id)
					continue;
				var siblings = mergeChildren.get(parent);
				if (siblings == null) {
					siblings = [];
					mergeChildren.set(parent, siblings);
				}
				siblings.push(id);
			}
	}
}
