import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import std.reactive.Derived;
import std.reactive.Effect;
import std.reactive.ReactiveRuntime;
import std.test.Expect;

/**
 * Verifies in-place CommandRegistry storage preserves fine-grained Observable notifications,
 * snapshot isolation, reactive write guards, and atomic bulk registration.
 */
@:test function commandRegistryReactivityAndBulkRegistration():Void {
	var registry = new CommandRegistry();
	var commandEffectRuns = 0;
	var observedIds = "";
	var observedLabel = "";
	var observedScope = "";
	var commandEffect = new Effect(() -> {
		commandEffectRuns++;
		observedIds = registry.ids().join(",");
		var save = registry.get("file.save");
		observedLabel = save == null ? "" : save.label;
		observedScope = registry.scopeOf("file.save") ?? "";
	});

	var shortcutEffectRuns = 0;
	var observedShortcut = "";
	var observedHasCustom = false;
	var shortcutEffect = new Effect(() -> {
		shortcutEffectRuns++;
		var list = registry.shortcutsFor("file.save");
		observedShortcut = list.length == 0 ? "" : list[0].label();
		observedHasCustom = registry.hasCustomShortcuts("file.save");
	});

	var scopeEffectRuns = 0;
	var observedScopes = "";
	var scopeEffect = new Effect(() -> {
		scopeEffectRuns++;
		observedScopes = registry.activeScopes().join(",");
	});

	var commandCount = new Derived(() -> registry.ids().length);
	Expect.equal(commandCount.value, 0);
	Expect.equal(commandEffectRuns, 1);
	Expect.equal(shortcutEffectRuns, 1);
	Expect.equal(scopeEffectRuns, 1);

	// Register triggers command readers (and shortcut fallback reader when no custom binding exists),
	// without spuriously invalidating scope readers.
	registry.register(new Command("file.save", "Save", () -> {}, new Shortcut(UiKey.S, UiModifier.Control)));
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 2);
	Expect.equal(observedIds, "file.save");
	Expect.equal(observedLabel, "Save");
	Expect.equal(observedScope, CommandRegistry.GlobalScope);
	Expect.equal(commandCount.value, 1);
	Expect.equal(shortcutEffectRuns, 2);
	Expect.equal(observedShortcut, "Ctrl+S");
	Expect.equal(observedHasCustom, false);
	Expect.equal(scopeEffectRuns, 1);

	// Custom shortcut updates invalidate shortcut readers only, and no-op writes do not re-trigger.
	registry.setShortcuts("file.save", [new Shortcut(UiKey.S, UiModifier.Control)]);
	ReactiveRuntime.flushEffects();
	Expect.equal(shortcutEffectRuns, 2);

	registry.setShortcuts("file.save", [new Shortcut(UiKey.F2)]);
	ReactiveRuntime.flushEffects();
	Expect.equal(shortcutEffectRuns, 3);
	Expect.equal(observedShortcut, "F2");
	Expect.equal(observedHasCustom, true);
	Expect.equal(commandEffectRuns, 2);
	Expect.equal(scopeEffectRuns, 1);

	// Repeating the identical custom binding is a no-op.
	registry.setShortcuts("file.save", [new Shortcut(UiKey.F2)]);
	ReactiveRuntime.flushEffects();
	Expect.equal(shortcutEffectRuns, 3);

	// Resetting shortcuts notifies shortcut readers without disturbing command/scope readers.
	registry.resetShortcuts("file.save");
	ReactiveRuntime.flushEffects();
	Expect.equal(shortcutEffectRuns, 4);
	Expect.equal(observedShortcut, "Ctrl+S");
	Expect.equal(observedHasCustom, false);
	Expect.equal(commandEffectRuns, 2);
	Expect.equal(scopeEffectRuns, 1);

	// Scope changes notify scope readers only; no-op setActiveScopes does not invalidate.
	registry.pushScope("editor");
	ReactiveRuntime.flushEffects();
	Expect.equal(scopeEffectRuns, 2);
	Expect.equal(observedScopes, "global,editor");
	Expect.equal(commandEffectRuns, 2);
	Expect.equal(shortcutEffectRuns, 4);

	registry.setActiveScopes(["editor"]);
	ReactiveRuntime.flushEffects();
	Expect.equal(scopeEffectRuns, 2);

	Expect.that(registry.popScope("editor"), "popScope should remove active scope");
	ReactiveRuntime.flushEffects();
	Expect.equal(scopeEffectRuns, 3);
	Expect.equal(observedScopes, "global");

	// Replacing a command (unregister + register) updates readers cleanly.
	Expect.that(registry.unregister("file.save"), "unregister should remove existing command");
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 3);
	Expect.equal(observedIds, "");
	Expect.equal(observedLabel, "");
	Expect.equal(commandCount.value, 0);

	registry.register(new Command("file.save", "Save Document", () -> {}, new Shortcut(UiKey.S, UiModifier.Control)),
		"editor");
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 4);
	Expect.equal(observedLabel, "Save Document");
	Expect.equal(observedScope, "editor");
	Expect.equal(commandCount.value, 1);

	// Snapshot isolation: mutating the registry or the returned arrays does not alias internal storage.
	var idsSnapshot = registry.ids();
	var scopesSnapshot = registry.activeScopes();
	idsSnapshot.push("external.mutated");
	scopesSnapshot.push("external");
	Expect.equal(registry.ids().join(","), "file.save");
	Expect.equal(registry.activeScopes().join(","), "global");

	// Bulk registration adds all commands in order with a single reactive invalidation.
	var runs = 0;
	registry.registerAll([
		new Command("bulk.one", "Bulk One", () -> runs += 1, new Shortcut(UiKey.A, UiModifier.Control)),
		new Command("bulk.two", "Bulk Two", () -> runs += 10, new Shortcut(UiKey.B, UiModifier.Control)),
		new Command("bulk.three", "Bulk Three", () -> runs += 100)
	], "palette");
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 5);
	Expect.equal(observedIds, "file.save,bulk.one,bulk.two,bulk.three");
	Expect.equal(registry.scopeOf("bulk.two") ?? "", "palette");
	Expect.equal(commandCount.value, 4);
	Expect.equal(idsSnapshot.join(","), "file.save,external.mutated");

	registry.pushScope("palette");
	Expect.that(registry.dispatch(UiKey.A, UiModifier.Control), "first bulk command should dispatch");
	Expect.that(registry.dispatch(UiKey.B, UiModifier.Control), "second bulk command should dispatch");
	Expect.equal(runs, 11);
	ReactiveRuntime.flushEffects();

	// Empty and null registerAll calls are no-ops.
	registry.registerAll([]);
	registry.registerAll(null);
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 5);

	// Atomic validation in registerAll: duplicates or nulls throw without partial mutation or invalidation.
	var duplicateThrew = false;
	try {
		registry.registerAll([
			new Command("atomic.new", "Atomic New", () -> {}),
			new Command("bulk.one", "Duplicate Existing", () -> {})
		]);
	} catch (_:Exception) {
		duplicateThrew = true;
	}
	Expect.that(duplicateThrew, "registerAll should reject IDs already in the registry");
	Expect.that(registry.get("atomic.new") == null, "failed registerAll must not partially register commands");

	var internalDuplicateThrew = false;
	try {
		registry.registerAll([
			new Command("atomic.dup", "First", () -> {}),
			new Command("atomic.dup", "Second", () -> {})
		]);
	} catch (_:Exception) {
		internalDuplicateThrew = true;
	}
	Expect.that(internalDuplicateThrew, "registerAll should reject duplicate IDs within the batch");
	Expect.that(registry.get("atomic.dup") == null, "batch duplicate failure must not partially register commands");

	var nullThrew = false;
	try {
		registry.registerAll([
			new Command("atomic.null", "Before Null", () -> {}),
			null
		]);
	} catch (_:Exception) {
		nullThrew = true;
	}
	Expect.that(nullThrew, "registerAll should reject null commands");
	Expect.that(registry.get("atomic.null") == null, "null command failure must not partially register commands");
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 5);

	// Clear notifies both command and scope readers when both had state, and is a no-op once empty.
	var scopeRunsBeforeClear = scopeEffectRuns;
	registry.clear();
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 6);
	Expect.equal(scopeEffectRuns, scopeRunsBeforeClear + 1);
	Expect.equal(observedIds, "");
	Expect.equal(observedScopes, "global");
	Expect.equal(commandCount.value, 0);

	registry.clear();
	ReactiveRuntime.flushEffects();
	Expect.equal(commandEffectRuns, 6);
	Expect.equal(scopeEffectRuns, scopeRunsBeforeClear + 1);

	// Reactive write guard: mutating an existing registry inside a tracking scope throws without mutating.
	var writeGuardThrew = false;
	var guardedEffect:Null<Effect> = null;
	try {
		guardedEffect = new Effect(() -> {
			registry.register(new Command("illegal.tracked", "Illegal", () -> {}));
		});
	} catch (_:Exception) {
		writeGuardThrew = true;
	}
	Expect.that(writeGuardThrew, "register inside a tracking scope must throw");
	Expect.that(registry.get("illegal.tracked") == null, "rejected tracked register must not mutate storage");
	if (guardedEffect != null) guardedEffect.dispose();

	commandEffect.dispose();
	shortcutEffect.dispose();
	scopeEffect.dispose();
	commandCount.dispose();
}
