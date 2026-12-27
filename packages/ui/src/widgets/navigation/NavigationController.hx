package haxeon.ui.widgets.navigation;

import haxeon.ui.core.View;

/**
 * The screens of a NavigationStack: the last entry is shown. Changes bump `revision`; the stack rebuilds when the
 * application's next frame builds it, and plays a 220 ms slide for pushes and pops.
 *
 * Back: the kit's build context cannot reach `UiHostContext`, so the application forwards a Back request with
 * `hostContext.onBack = controller.handleBack` (or calls it from its own handler after closing sheets and menus).
 */
class NavigationController implements Observable {
	/** The screens, the root first and the shown one last. */
	public private(set) var entries:Array<NavigationEntry>;

	/** Counts the changes, so the stack knows to rebuild. */
	public private(set) var revision:Int;

	/** Transition in flight: 1 push, -1 pop, 0 none. Read by NavigationStack. */
	public private(set) var transitionKind:Int;
	/** The screen that was on top before the change; it slides out on a pop and stays beneath on a push. */
	public private(set) var transitionFrom:Null<NavigationEntry>;
	/** Eased 0..1 progress of the transition in flight, written by the stack's slide. */
	public var transitionProgress:Float;

	/** A stack of one screen, `root`. Throws without a root. */
	public function new(root:NavigationEntry) {
		if (root == null) throw Exception("A navigation controller requires a root entry");
		check(root);
		entries = [root];
		revision = 0;
		transitionKind = 0;
		transitionFrom = null;
		transitionProgress = 1.0;
	}

	/** How many screens there are. */
	public var depth:Int {
		get return entries.length;
	}

	/** The shown screen. */
	public var top:NavigationEntry {
		get return entries[entries.length - 1];
	}

	/** Shows `entry` on top, sliding in from the right. */
	public function push(entry:NavigationEntry):Void {
		check(entry);
		beginTransition(1, top);
		entries.push(entry);
	}

	/** Removes the top screen; false at the root. */
	public function pop():Bool {
		if (entries.length <= 1) return false;
		beginTransition(-1, top);
		entries.pop();
		return true;
	}

	/** Back request: pops when there is more than one screen and reports whether it consumed the request. */
	public function handleBack():Bool return pop();

	/** Replaces every screen by `entry`, without a slide. */
	public function replaceRoot(entry:NavigationEntry):Void {
		check(entry);
		endTransition();
		entries = [entry];
		revision++;
	}

	/** Called by the stack when a slide ends. */
	public function endTransition():Void {
		transitionKind = 0;
		transitionFrom = null;
		transitionProgress = 1.0;
	}

	function beginTransition(kind:Int, from:NavigationEntry):Void {
		endTransition();
		transitionKind = kind;
		transitionFrom = from;
		transitionProgress = 0.0;
		revision++;
	}

	static function check(entry:NavigationEntry):Void {
		if (entry == null || entry.id == null || entry.id.isEmpty() || entry.build == null)
			throw Exception("Navigation entries require an id and a builder");
	}
}

/**
 * One screen in a NavigationStack: a stable id and a builder for its content, given the controller whose stack shows it,
 * so a screen can push and pop without capturing a controller that is made with the screen as its root.
 */
typedef NavigationEntry = {
	id:String,
	build:(NavigationController) -> View
};
