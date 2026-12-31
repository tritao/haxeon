package compiler.types.typing;

import compiler.core.Parallel;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.syntax.Ast.AstClass;
import compiler.types.TypedAst.TypedClass;
import compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;

/** What typing one unit of an owner specialization gave: its output, and what it added to the worker's session. */
private typedef OwnerPart = {
	/** Null when the unit recorded nothing. */
	final unit:Null<TypingOutput>;

	final delta:TypingSession.ClassBodyDelta;

	/** The method the unit typed, or null for the specialization's fields. */
	final method:Null<String>;
}

/** One owner specialization a thread types: what it is made from, then its units in the order they were typed. */
@:allow(compiler.types.typing)
class OwnerWork {
	final request:GenericOwnerRepresentation;
	final declaration:AstClass;
	final shape:TypedClass;
	final parts:Array<OwnerPart> = [];
	var typed:Null<TypedClass> = null;

	/** What the specialization's own unit read, which ends after its last part. */
	var last:Null<TypingSession.ClassBodyDelta> = null;

	/** What each method's signature and body use (`TypedProgramAssembler.functionUses`), or null when typing has yet to settle one. */
	var uses:Null<Array<Null<ProgramTypeUses>>> = null;

	var failure:Null<Exception> = null;

	function new(request:GenericOwnerRepresentation, declaration:AstClass, shape:TypedClass) {
		this.request = request;
		this.declaration = declaration;
		this.shape = shape;
	}

	/** Takes the unit just typed in the worker's `session`, with what it added there. */
	function take(session:TypingSession, unit:Null<TypingOutput>, method:Null<String>):Void
		parts.push({unit: unit, delta: session.drainClassDelta(), method: method});
}

/**
 * The generic owner specializations a drain has pending, typed on the threads (`ProgramOwnerSpecializer.completeOwner`), each
 * by a worker with a session of its own as class bodies are (`ProgramTyperReuse.typeClassBodiesParallel`). The drain then merges
 * each where it would have typed it: every unit's additions to the session, then its output, so that owners, helpers, closures
 * and structures are asked for in the order one thread asks for them.
 */
@:allow(compiler.types.typing)
class OwnerBatch {
	/** Fewer pending specializations than this are typed as the drain reaches them: a worker's session copies the program's. */
	static inline final LEAST = 24;

	final typer:ProgramTyper;

	/** The index of the first request, and what is made for each from there; null for one the drain types itself. */
	final first:Int;

	final works:Array<Null<OwnerWork>>;
	final workers:Array<ProgramTyper>;

	/** The `uses` of the specialization merged last. */
	var mergedUses:Null<Array<Null<ProgramTypeUses>>> = null;

	function new(typer:ProgramTyper, first:Int, works:Array<Null<OwnerWork>>, workers:Array<ProgramTyper>) {
		this.typer = typer;
		this.first = first;
		this.works = works;
		this.workers = workers;
	}

	/** The requests from index `first` on typed on the threads, or null when the drain is to type them: they are few, or it keeps what workers do not. */
	static function typed(typer:ProgramTyper, first:Int):Null<OwnerBatch> {
		var session = typer.session,
			count = session.representation.genericOwnerRequestCount() - first,
			threads = IrFunctionStages.irThreads();
		if (threads <= 1 || count < LEAST || typer.reverseTypingOrder || session.keepsCheckedBodies
			|| session.declarations.tolerated != null)
			return null;
		var works:Array<Null<OwnerWork>> = [for (index in first...first + count) {
			var request = session.representation.withSubstitutions(session.representation.genericOwnerRequest(index)),
				declaration = ProgramOwnerSpecializer.ownerDeclaration(typer, request.origin),
				shape = typer.requiredTypes().ownerShape(request.name);
			declaration == null || shape == null ? null : new OwnerWork(request, declaration, shape);
		}];
		session.prewarmForParallel();
		var workers = [for (_ in 0...threads) typer.createOwnerWorker()],
			nextWorker = 0,
			lock = new std.thread.Mutex();
		Parallel.forEachWith(count, threads, () -> {
			lock.acquire();
			var worker = workers[nextWorker++];
			lock.release();
			return new OwnerWorker(worker);
		}, (index, worker) -> {
			var work = works[index];
			if (work != null)
				worker.type(work);
		}, 2);
		return new OwnerBatch(typer, first, works, workers);
	}

	/** Whether the batch was made of request `index`. */
	function holds(index:Int):Bool
		return index >= first && index < first + works.length;

	/**
	 * Merges request `index` into the program, as typing it now would, and returns it; null when the drain is to type it. The error
	 * its typing met is thrown here, where one thread meets it.
	 */
	function merge(index:Int):Null<RetainedFromPrevious.OwnerSpecialization> {
		var work = works[index - first], last = index - first == works.length - 1, session = typer.session;
		works[index - first] = null;
		mergedUses = work == null ? null : work.uses;
		var merged = work == null ? null : mergeWork(session, work);
		if (last)
			for (worker in workers)
				session.mergeWorkerEndState(worker.session);
		return merged;
	}

	static function mergeWork(session:TypingSession, work:OwnerWork):Null<RetainedFromPrevious.OwnerSpecialization> {
		var failure = work.failure, typed = work.typed;
		if (failure == null && typed == null)
			return null;
		var output:Null<TypingOutput> = null,
			methodOutputs:Array<{name:String, output:TypingOutput}> = [],
			cacheable = true;
		for (part in work.parts) {
			var keyPaths = session.keyPathDefinitionCount(), unit = part.unit, method = part.method;
			session.mergeClassDelta(part.delta);
			// One that defines a key path is typed again by a later build (`completeOwner`).
			var keeps = session.keyPathDefinitionCount() == keyPaths;
			if (!keeps)
				cacheable = false;
			if (unit == null)
				continue;
			session.mergeUnits([unit]);
			if (method == null)
				output = unit;
			else if (keeps)
				methodOutputs.push({name: method, output: unit});
		}
		var last = work.last;
		if (last != null)
			session.mergeClassDelta(last);
		if (failure != null)
			throw failure;
		return typed == null ? null : {
			typed: typed,
			output: cacheable ? output : null,
			methodOutputs: cacheable ? methodOutputs : null
		};
	}
}

/** One thread's typer. An error leaves its session inside the body that met it, so it types nothing after one. */
private class OwnerWorker {
	final typer:ProgramTyper;
	var failed = false;

	public function new(typer:ProgramTyper)
		this.typer = typer;

	public function type(work:OwnerWork):Void {
		if (failed)
			return;
		var session = typer.session, request = work.request, declaration = work.declaration;
		try {
			var typed = session.typeOwnerSpecializationParts(request.name, declaration,
				() -> ProgramOwnerSpecializer.completeOwner(typer, declaration, request, null, null, work),
				ProgramOwnerSpecializer.demandsMembers(typer, declaration)
				? member -> SpecializationMembers.waits(declaration,
				member.utf8Bytes().drop(request.name.byteLength() + 1))
				: null).typed;
			work.uses = usesOf(session, typed);
			// A settled batch brings all its type uses to registration. Otherwise the drain reads the bodies again.
			if (typer.assembler.discardBodies && work.uses != null)
				for (method in typed.methods)
					TypedProgramAssembler.keepReaches(method);
			work.typed = typed;
		} catch (error:Exception) {
			failed = true;
			work.failure = error;
		}
		work.last = session.drainClassDelta();
	}

	static function usesOf(session:TypingSession, typed:TypedClass):Null<Array<Null<ProgramTypeUses>>> {
		var all:Array<Null<ProgramTypeUses>> = [];
		for (method in typed.methods) {
			var uses = TypedProgramAssembler.functionUses(session, method);
			if (uses != null && !uses.settled)
				return null;
			all.push(uses);
		}
		return all;
	}
}
