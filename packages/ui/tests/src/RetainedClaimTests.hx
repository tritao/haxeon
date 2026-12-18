import haxeon.ui.core.BuildContext;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import std.test.Expect;

/** Claiming an existing tree needs no temporary visitor or per-node storage. */
@:access(haxeon.ui.core.BuildContext) class RetainedClaimMain {
	final context = new BuildContext(new StateStore());
	final root = new RenderNode(new NodeId(1));

	public function new() {
		for (index in 2...18) root.add(new RenderNode(new NodeId(index)));
	}

	public function perform(count:Int):Int {
		for (_ in 0...count) {
			context.claimed.clear();
			context.claimRetainedTree(root);
		}
		return context.claimed.count() == 17 ? count : -1;
	}

	public static function claimingATreeAllocatesNothing():Void {
		var main = new RetainedClaimMain();
		if (main.perform(8) != 8) return Expect.fail("check 1");
		var rejected = false;
		try main.context.claimRetainedTree(main.root) catch (error:Exception) {
			if ('$error' != "Duplicate retained widget ID 1") throw error;
			rejected = true;
		}
		if (!rejected) throw new Exception("Duplicate retained IDs were accepted");
		var claimed = 0;
		Expect.noAllocations("retained-claims", () -> claimed = main.perform(1024));
		Expect.equal(claimed, 1024);
	}
}

@:test function claimingATreeAllocatesNothing():Void
	RetainedClaimMain.claimingATreeAllocatesNothing();
