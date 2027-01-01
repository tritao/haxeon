package build.execution;

import compiler.core.InternalError;
import platform.HostFiles;

enum ActionKind {
	Process(command:String, arguments:Array<String>, cwd:String, environment:Map<String, String>);
	Compiler(command:String, arguments:Array<String>, cwd:String, environment:Map<String, String>, invoke:() -> Int);

	/**
	 * Work this process does itself, as it takes less time than starting another. `run` checks what is there and answers whether
	 * it changed anything, so the action runs on every build (`alwaysRun`); `arguments` tell it from other work with its id.
	 */
	InProcess(arguments:Array<String>, run:() -> Bool);
}

/** The fields `ExecutionAction.with` replaces; each one left out keeps the action's own. */
typedef ActionChanges = {
	final ?dependencies:Array<ActionId>;
	final ?inputs:Array<String>;
	final ?outputs:Array<String>;
	final ?description:String;
	final ?action:ActionKind;
	final ?fingerprintDependencies:Bool;
	final ?alwaysRun:Bool;
	final ?jobserverClient:Bool;
	final ?directoryOutputs:Array<String>;
	final ?shareable:Bool;
	final ?sharedLock:Bool;
	final ?lockFile:String;
	final ?contentInputs:Array<String>;
}

/** A concrete, executable node in the lowered build graph. */
class ExecutionAction {
	public final id:ActionId;
	public final dependencies:Array<ActionId>;
	public final inputs:Array<String>;

	/**
	 * What the action depends on beyond its file inputs, identified by content once by whoever made it, as `name:digest`
	 * (`compiler-sources:` and the compiler's `build.AotCompiler.SourcesDigest`): fingerprints take them as they are, where a
	 * file input is hashed, and a directory's every file, on each fingerprint.
	 */
	public final contentInputs:Array<String>;

	/**
	 * One more content input, `name:digest`, asked when the fingerprint takes it: whoever made the action can still be working it
	 * out while the fingerprint looks at the files.
	 */
	public final deferredContent:Null<() -> String>;

	public final outputs:Array<String>;

	/** Explicit directory outputs; all other declared outputs must be files. */
	public final directoryOutputs:Array<String>;

	public final description:String;
	public final action:ActionKind;

	/** Keep ordering/failure dependencies without invalidating independently compiled outputs. */
	public final fingerprintDependencies:Bool;

	/** Delegated build tools must check their own complete dependency graph on every build. */
	public final alwaysRun:Bool;

	/**
	 * The process schedules its own parallel jobs (Ninja, make). When the executor runs a jobserver it adds
	 * the pool to the process environment at launch, so the pool's per-run path never enters a fingerprint.
	 */
	public final jobserverClient:Bool;

	/**
	 * Whether the shared artifact cache may store the outputs and give them to another build with the same fingerprint. Not
	 * when they depend on more than the declared inputs (a CMake tree's state), or describe this checkout (a test result),
	 * or embed this project's paths (an executable's debug information).
	 */
	public final shareable:Bool;

	/**
	 * The process runs under the cross-process lock of a shared native tree (`cmake/haxeon-locked.cmake`), so much of its time
	 * can be spent waiting for another build. It holds one of the executor's worker slots while it runs, like any action, but
	 * not while it waits: the script reports a lock another build holds, and the executor gives the slot back for the wait
	 * (`Executor.runProcess`). At launch it learns when this build began (`HAXEON_BUILD_STARTED_MS`), so it can skip a step
	 * that another build ran after that.
	 */
	public final sharedLock:Bool;

	/**
	 * Optional OS file lock path acquired in-process via `std.fs.FileLock` before running this action (releasing the
	 * executor slot while waiting for another build), used by shared `native.hxon` cache trees without invoking CMake.
	 */
	public final lockFile:Null<String>;

	public function new(id:ActionId, dependencies:Array<ActionId>, inputs:Array<String>, outputs:Array<String>,
			description:String, action:ActionKind,
			fingerprintDependencies:Bool = true, alwaysRun:Bool = false, jobserverClient:Bool = false,
			?directoryOutputs:Array<String>, shareable:Bool = true, sharedLock:Bool = false,
			?contentInputs:Array<String>, ?lockFile:String, ?deferredContent:() -> String) {
		this.deferredContent = deferredContent;
		this.jobserverClient = jobserverClient;
		this.shareable = shareable;
		this.sharedLock = sharedLock;
		this.lockFile = lockFile;
		this.id = id;
		this.dependencies = dependencies.copy();
		this.dependencies.sort((left, right) -> std.Comparison.compare(left.key(), right.key()));
		this.inputs = inputs.copy();
		std.Comparison.sort(this.inputs);
		this.contentInputs = contentInputs == null ? [] : contentInputs.copy();
		std.Comparison.sort(this.contentInputs);
		this.outputs = outputs.copy();
		std.Comparison.sort(this.outputs);
		this.directoryOutputs = directoryOutputs == null ? [] : directoryOutputs.copy();
		std.Comparison.sort(this.directoryOutputs);
		for (directory in this.directoryOutputs)
			if (this.outputs.indexOf(directory) < 0)
				throw new InternalError('Directory output $directory is not a declared action output');
		this.description = description;
		this.action = action;
		this.fingerprintDependencies = fingerprintDependencies;
		this.alwaysRun = alwaysRun;
	}

	/** An action whose scheduling flags are named (`ActionFlags`) rather than passed as a run of booleans. */
	public static function create(id:ActionId, dependencies:Array<ActionId>, inputs:Array<String>,
			outputs:Array<String>,
			description:String, action:ActionKind, flags:ActionFlags):ExecutionAction
		return new ExecutionAction(id, dependencies, inputs, outputs, description, action,
			flags.fingerprintDependencies,
			flags.alwaysRun, flags.jobserverClient, flags.directoryOutputs, flags.shareable, flags.sharedLock,
			flags.contentInputs, flags.lockFile, flags.deferredContent);

	/** A copy of this action with the fields `changes` names replaced and every other field kept. */
	public function with(changes:ActionChanges):ExecutionAction
		return new ExecutionAction(id, changes.dependencies ?? dependencies, changes.inputs ?? inputs,
			changes.outputs ?? outputs, changes.description ?? description, changes.action ?? action,
			changes.fingerprintDependencies ?? fingerprintDependencies, changes.alwaysRun ?? alwaysRun,
			changes.jobserverClient ?? jobserverClient, changes.directoryOutputs ?? directoryOutputs,
			changes.shareable ?? shareable, changes.sharedLock ?? sharedLock, changes.contentInputs ?? contentInputs,
			changes.lockFile ?? lockFile, deferredContent);

	public function outputExists(output:String):Bool
		return HostFiles.exists(output)
			&& HostFiles.isDirectory(output) == (directoryOutputs.indexOf(output) >= 0);
}

/**
 * The scheduling flags of an `ExecutionAction`, set by name: `new ActionFlags().delegated().underSharedLock()`. Each setter
 * documents the field of `ExecutionAction` it sets.
 */
class ActionFlags {
	public var fingerprintDependencies(default, null) = true;
	public var alwaysRun(default, null) = false;
	public var jobserverClient(default, null) = false;
	public var sharedLock(default, null) = false;
	public var lockFile(default, null):Null<String> = null;
	public var shareable(default, null) = true;
	public var directoryOutputs(default, null):Null<Array<String>> = null;
	public var contentInputs(default, null):Null<Array<String>> = null;
	public var deferredContent(default, null):Null<() -> String> = null;

	public function new() {}

	/** Dependencies order the action and block it when they fail, but do not enter its fingerprint. */
	public function orderOnly():ActionFlags {
		fingerprintDependencies = false;
		return this;
	}

	/** A delegated build tool that checks its own dependency graph, so the action runs on every build (`alwaysRun`). */
	public function delegated():ActionFlags {
		alwaysRun = true;
		return this;
	}

	/** The process schedules its own parallel jobs and may share the executor's jobserver (`jobserverClient`). */
	public function jobserver(enabled:Bool = true):ActionFlags {
		jobserverClient = enabled;
		return this;
	}

	/** The process runs under a shared native tree's cross-process lock (`sharedLock`). */
	public function underSharedLock(enabled:Bool = true):ActionFlags {
		sharedLock = enabled;
		return this;
	}

	/** Acquires the OS file lock at `path` in-process while this action runs (`lockFile`). */
	public function lock(path:Null<String>):ActionFlags {
		lockFile = path;
		return this;
	}

	/** The shared artifact cache does not store or hand out the outputs (`shareable`). */
	public function local():ActionFlags {
		shareable = false;
		return this;
	}

	/** Inputs identified by content already, as `name:digest` (`contentInputs`). */
	public function content(inputs:Array<String>):ActionFlags {
		contentInputs = inputs;
		return this;
	}

	/** A content input asked only when the fingerprint takes it (`deferredContent`). */
	public function deferred(content:Null<() -> String>):ActionFlags {
		deferredContent = content;
		return this;
	}

	/** Outputs that are directories (`directoryOutputs`). */
	public function directories(outputs:Array<String>):ActionFlags {
		directoryOutputs = outputs;
		return this;
	}
}
