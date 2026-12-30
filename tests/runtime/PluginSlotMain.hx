import compiler.core.InternalError;
import std.bytes.Bytes;
import std.code.PluginSlot;
import std.code.PluginSlot.PluginSlotStatus;
import std.code.PluginState;
import std.code.ReloadablePlugin;

class PluginSlotMain {
	static function main():Void {
		testStateEnvelope();
		var events:Array<String> = [], domain = new PluginSlot("search");
		var first = new TestPlugin("first", events),
			second = new TestPlugin("second", events);
		first.state = "cursor:4";
		domain.activate(first);
		if (!domain.active || domain.generation != 1 || events.join(",") != "first.activate")
			throw "plugin slot did not activate the first generation";
		var threw = false;
		try
			domain.activate(second)
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "plugin slot accepted a second activation";
		domain.reload(second);
		if (!domain.active
			|| domain.generation != 2
			|| second.state != "cursor:4"
			|| events.join(",") != "first.activate,first.save,first.deactivate,second.activate,second.restore")
			throw "plugin slot did not migrate state in order";
		var failing = new TestPlugin("failing", events);
		failing.failActivation = true;
		var accepted = false;
		try {
			domain.reload(failing);
			accepted = true;
		} catch (_:Exception) {}
		if (accepted)
			throw "plugin slot accepted a failed generation";
		if (domain.generation != 2 || !domain.active || events[events.length - 1] != "second.activate")
			throw "plugin slot did not recover the previous generation";
		if (events.indexOf("failing.deactivate") >= 0)
			throw "plugin slot deactivated a candidate that never activated";
		var liveFailure = new TestPlugin("live-failure", events);
		liveFailure.failSaveState = true;
		var saveFailure = new TestPlugin("save-candidate", events);
		var saveFailureModule:Dynamic = {};
		var saveFailureDisposed = false,
			ownedFailure = new PluginSlot("owned-failure", function(module:Dynamic):Void {
				if (module == saveFailureModule)
					saveFailureDisposed = true;
			});
		ownedFailure.activate(liveFailure, {});
		var accepted2 = false;
		try {
			ownedFailure.reload(saveFailure, saveFailureModule);
			accepted2 = true;
		} catch (_:Exception) {}
		if (accepted2)
			throw "plugin slot accepted a state-save failure";
		if (!ownedFailure.active
			|| ownedFailure.generation != 1
			|| !saveFailureDisposed
			|| count(events, "live-failure.activate") != 1
			|| events.indexOf("live-failure.deactivate") >= 0)
			throw "plugin slot did not dispose a candidate after state-save failure";
		domain.deactivate();
		if (domain.active || domain.generation != 2)
			throw "plugin slot did not deactivate cleanly";
		var disposed = 0,
			owned = new PluginSlot("owned", _ -> disposed++),
			firstModule:Dynamic = {},
			secondModule:Dynamic = {};
		owned.activate(new TestPlugin("owned-first", events), firstModule);
		owned.reload(new TestPlugin("owned-second", events), secondModule);
		if (disposed != 1)
			throw "plugin slot did not dispose the previous module after commit";
		owned.deactivate();
		if (disposed != 2)
			throw "plugin slot did not dispose the active module on deactivate";
		testPostPublicationCleanup(events);
		testRestoreFailure(events);
		testCandidateCleanupFailure(events);
		testRecoveryFailure(events);
		println("PASS: plugin slot lifecycle and state migration contract");
	}

	static function testStateEnvelope():Void {
		var encoded = new PluginState("cursor:4").encode();
		if (PluginState.decode(encoded).payload != "cursor:4"
			|| encoded.compare(new PluginState("cursor:4").encode()) != 0)
			throw "plugin state did not round trip deterministically";
		var unsupported = encoded.sub(0, encoded.length);
		unsupported.set(3, PluginState.VERSION + 1);
		var rejected = false;
		try
			PluginState.decode(unsupported)
		catch (error:Exception)
			rejected = error.message == "not plugin state of this version";
		if (!rejected)
			throw "plugin state of an unknown version was accepted";
	}

	static function testRestoreFailure(events:Array<String>):Void {
		var domain = new PluginSlot("restore"),
			previous = new TestPlugin("restore-first", events),
			candidate = new TestPlugin("restore-candidate", events);
		previous.state = "cursor:8";
		candidate.failRestoreState = true;
		domain.activate(previous);
		var accepted3 = false;
		try {
			domain.reload(candidate);
			accepted3 = true;
		} catch (_:Exception) {}
		if (accepted3)
			throw "plugin slot accepted failed state restoration";
		var suffix = events.slice(events.length - 6).join(",");
		if (!domain.active
			|| domain.generation != 1
			|| suffix
			!= "restore-first.save,restore-first.deactivate,restore-candidate.activate,restore-candidate.restore,restore-candidate.deactivate,restore-first.activate")
			throw "plugin slot did not recover in order after restore failure";
		domain.deactivate();
	}

	static function testPostPublicationCleanup(events:Array<String>):Void {
		var firstModule:Dynamic = {},
			secondModule:Dynamic = {},
			failFirstDisposal = true;
		var domain = new PluginSlot("cleanup", function(module:Dynamic):Void {
			if (module == firstModule && failFirstDisposal) {
				failFirstDisposal = false;
				throw "retirement failed";
			}
		});
		var first = new TestPlugin("cleanup-first", events),
			second = new TestPlugin("cleanup-second", events);
		domain.activate(first, firstModule);
		var threw = false;
		try
			domain.reload(second, secondModule)
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "plugin slot hid a retirement failure";
		if (!domain.active
			|| domain.generation != 2
			|| domain.retainedModuleCount != 1
			|| domain.lastCleanupError == null
			|| events.indexOf("cleanup-second.deactivate") >= 0)
			throw "post-publication cleanup failure rolled back the published generation";
		domain.deactivate();
		if (domain.status != Inactive || domain.retainedModuleCount != 0)
			throw "plugin slot did not retry retained module cleanup";
	}

	static function testCandidateCleanupFailure(events:Array<String>):Void {
		var disposed = 0,
			domain = new PluginSlot("candidate-cleanup", _ -> disposed++),
			previous = new TestPlugin("candidate-cleanup-first", events),
			candidate = new TestPlugin("candidate-cleanup-second", events);
		previous.state = "cursor:9";
		candidate.failRestoreState = true;
		candidate.failDeactivationCount = 1;
		domain.activate(previous, {});
		var threw = false;
		try
			domain.reload(candidate, {})
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "plugin slot accepted a candidate whose cleanup failed";
		if (domain.active
			|| domain.retainedModuleCount != 1
			|| disposed != 0
			|| count(events, "candidate-cleanup-second.deactivate") != 1)
			throw "plugin slot disposed or forgot a partially active candidate";
		domain.deactivate();
		if (domain.status != Inactive
			|| domain.retainedModuleCount != 0
			|| disposed != 2
			|| count(events, "candidate-cleanup-second.deactivate") != 2)
			throw "plugin slot did not retry candidate deactivation before disposal";
	}

	static function testRecoveryFailure(events:Array<String>):Void {
		var disposed = 0, domain = new PluginSlot("recovery", _ -> disposed++);
		var previous = new TestPlugin("recovery-first", events),
			candidate = new TestPlugin("recovery-candidate", events);
		domain.activate(previous, {});
		previous.failActivation = true;
		candidate.failActivation = true;
		var threw = false;
		try
			domain.reload(candidate, {})
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "plugin slot accepted failed candidate and recovery";
		switch domain.status {
			case Failed(_):
			case _:
				throw "plugin slot claimed failed recovery was active";
		}
		if (domain.active || domain.generation != 1 || disposed != 1)
			throw "failed recovery changed generation or candidate ownership";
		domain.deactivate();
		if (domain.status != Inactive || disposed != 2)
			throw "failed plugin slot could not be shut down";
	}

	static function count(events:Array<String>, expected:String):Int {
		var found = 0;
		for (event in events)
			if (event == expected)
				found++;
		return found;
	}
}

private class TestPlugin implements ReloadablePlugin {
	public final name:String;

	final events:Array<String>;

	public var state:String = "";
	public var failActivation:Bool = false;
	public var failSaveState:Bool = false;
	public var failRestoreState:Bool = false;
	public var failDeactivationCount:Int = 0;

	public function new(name:String, events:Array<String>) {
		this.name = name;
		this.events = events;
	}

	public function activate():Void {
		events.push('$name.activate');
		if (failActivation)
			throw 'activation failed for $name';
	}

	public function deactivate():Void {
		events.push('$name.deactivate');
		if (failDeactivationCount > 0) {
			failDeactivationCount--;
			throw 'deactivation failed for $name';
		}
	}

	public function saveState():Bytes {
		events.push('$name.save');
		if (failSaveState)
			throw 'state save failed for $name';
		return new PluginState(state).encode();
	}

	public function restoreState(value:Bytes):Void {
		events.push('$name.restore');
		if (failRestoreState)
			throw 'state restore failed for $name';
		state = PluginState.decode(value).payload;
	}
}
