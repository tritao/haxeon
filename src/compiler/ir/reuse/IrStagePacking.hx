package compiler.ir.reuse;

import compiler.core.ColdArena;
import compiler.ir.IrFunction;
import compiler.ir.passes.IrInliner.IrInlineQueries;

/**
 * The bodies the build holds decoded until it ends (`IrStageMemos.pack`): the forms its stages made, to be held packed, and the
 * functions held packed that a stage had decoded.
 */
@:access(compiler.ir.IrPackedBody)
class IrStagePacking {
	/** The forms the stages kept in their own kinds in this build (`IrStageMemos.kept`). */
	var madeToPack:Array<IrFunction> = [];

	/** Versions already queued in `madeToPack` this build so each function is packed at most once. */
	var packQueued:Null<Map<Int, Bool>> = null;

	/** The functions held packed that the build's thread holds decoded for a stage (`unpack`), which `pack` lets go again. */
	final unpacked:Array<IrFunction> = [];

	/** The functions the build's stages ended with, where every build reads them all (`ended`), until `pack`. */
	var endedWith:Array<IrFunction> = [];

	public function new() {}

	/** Notes the functions the build's stages ended with (`IrStageMemos.ended`): the forms among them stay decoded. */
	public function ended(functions:Array<IrFunction>):Void
		endedWith = functions;

	/** Queues `fn` when it currently holds a decoded body and is not already queued. */
	public inline function queue(fn:IrFunction):Void {
		if (fn.bodyDecoded()) {
			var queued = packQueued;
			if (queued == null) {
				queued = new Map<Int, Bool>();
				packQueued = queued;
			}
			if (!queued.exists(fn.version)) {
				queued.set(fn.version, true);
				madeToPack.push(fn);
			}
		}
	}

	/** `fn`'s body decoded for the workers of the stage about to run (`IrFunction.unpack`), until `pack`. The build's thread only. */
	public function unpack(fn:IrFunction):Void
		if (!fn.bodyDecoded()) {
			fn.unpack();
			unpacked.push(fn);
		}

	/** Takes out of `made` the forms the build ended with (`ended`): only those made as late as the earliest of `made` can be. */
	function leaveEnded(made:Array<IrFunction>):Void {
		if (made.length == 0)
			return;
		var earliest = made[0].version;
		for (fn in made)
			if (fn.version < earliest)
				earliest = fn.version;
		var ending:Null<runtime.ObjectMap<IrFunction, Bool>> = null;
		for (fn in endedWith)
			if (fn.version >= earliest) {
				if (ending == null)
					ending = new runtime.ObjectMap();
				ending.set(fn, true);
			}
		if (ending == null)
			return;
		var kept = 0;
		for (fn in made)
			if (!ending.exists(fn))
				made[kept++] = fn;
		made.truncate(kept);
	}

	/**
	 * Holds the forms queued, and the inliner's, packed (`IrFunction.holdPacked`), and lets go of the bodies decoded for a
	 * stage: what the session keeps for the next build, which reads few of them again, decoding each when it does. The forms are
	 * packed on the IR threads, which only read them; the calling thread then holds each, so it is the only thread that changes
	 * how a function holds its body. Called between builds, when no thread reads a function.
	 */
	public function pack(inlineQueries:IrInlineQueries):Void {
		var made = madeToPack;
		leaveEnded(made);
		endedWith = [];
		var bodies:Array<Null<compiler.ir.IrBody>> = [], keys:Array<Int> = [];
		for (fn in made) {
			bodies.push(fn.bodyToPack());
			keys.push(fn.symbol.functionKey());
		}
		inlineQueries.addToPack(bodies, keys);
		if (bodies.length > 0) {
			var forms = compiler.ir.IrPackedBody.packAll(bodies, keys,
				bodies.length < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? 1
				: compiler.ir.pipeline.IrFunctionStages.irThreads());
			// The workers have finished and no reader has seen the new buffers yet. Forms of one function
			// share their columns and names, including the inliner's forms. keep moves each buffer only once.
			if (ColdArena.active() != null)
				for (form in forms)
					if (form != null) {
						ColdArena.keep(form.columns);
						var strings = form.strings;
						if (strings != null)
							ColdArena.keep(strings.bytes);
					}
			for (index in 0...made.length)
				made[index].holdPacked(forms[index]);
			inlineQueries.holdPacked(forms, made.length);
			madeToPack = [];
		}
		for (fn in unpacked)
			fn.holdPacked(null);
		unpacked.truncate(0);
		packQueued = null;
	}

	/** Drops what a failed or rolled-back build queued, and holds the bodies it decoded packed again. */
	public function rollBack():Void {
		madeToPack.truncate(0);
		packQueued = null;
		for (fn in unpacked)
			fn.holdPacked(null);
		unpacked.truncate(0);
		endedWith = [];
	}

	/** Lets go of every function, for a session that ends. */
	public function clear():Void {
		madeToPack.truncate(0);
		packQueued = null;
		unpacked.truncate(0);
		endedWith = [];
	}

	/** Forgets which versions are queued, between requests. */
	public inline function releaseScratch():Void
		packQueued = null;

	public inline function pendingCount():Int
		return madeToPack.length + unpacked.length;

	/** Estimated scratch bytes retained. */
	public function scratchBytes():Int
		return (madeToPack.length + unpacked.length + endedWith.length) * 8 + (packQueued == null ? 0 : 64);
}
