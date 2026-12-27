import haxeon.ui.component.LiveText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.TreeDiff;
import haxeon.ui.theme.Theme;
import std.reactive.Signal;
import std.test.Expect;

@:access(haxeon.ui.core.ViewRoot) class LiveTextMain {
	public static function liveText():Void {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		var source = new Signal<String>("one");
		var reads = 0;
		context.beginFrame();
		var scheduled = 0;
		context.onBindingFrameRequested = () -> scheduled++;
		var binding = new LiveText("status", () -> {
			reads++;
			return source.value;
		});
		var node = context.trackReads(() -> binding.build(context).node());
		store.endFrame();
		var contentRevision = node.contentRevision;
		var geometryRevision = node.geometryRevision;
		if (node.text != "one" || !source.hasFieldReaders(0) || reads != 1) return Expect.fail("check 1");
		source.value = "two";
		if (scheduled != 1) return Expect.fail("check 7");
		context.requestBindingFrame();
		if (scheduled != 1) return Expect.fail("check 10");
		context.flushBindings(node);
		context.consumeBindingFrameRequest();
		if (node.text != "two" || node.semantics == null || node.semantics.label != "two"
			|| reads != 2) {
			return Expect.fail("check 2");
		}
		var changes = TreeDiff.compare(node, node);
		if (!changes.invalidationFlags.contains(UiDirtyFlag.NeedsTextLayout)
			|| !changes.invalidationFlags.contains(UiDirtyFlag.NeedsLayout)
			|| !changes.invalidationFlags.contains(UiDirtyFlag.NeedsPaint)
			|| !changes.invalidationFlags.contains(UiDirtyFlag.NeedsSemantics)
			|| node.contentRevision != contentRevision + 1
			|| node.geometryRevision != geometryRevision + 1) {
			return Expect.fail("check 3");
		}
		source.value = "two";
		if (scheduled != 1) return Expect.fail("check 8");
		context.flushBindings(node);
		if (node.text != "two" || reads != 2) return Expect.fail("check 4");
		context.beginFrame();
		store.endFrame();
		if (source.hasFieldReaders(0)) return Expect.fail("check 5");
		source.value = "three";
		if (scheduled != 1) return Expect.fail("check 9");
		context.flushBindings(node);
		if (node.text != "two") return Expect.fail("check 6");
		context.dispose();
		return hiddenBinding() ? 42 : 11;
	}

	static function hiddenBinding():Bool {
		var context = new BuildContext(new StateStore());
		var source = new Signal<String>("one"), reads = 0;
		context.beginFrame();
		var root = context.createNode(context.id("holder"), LayoutVisualKind.Box);
		var node = new LiveText("hidden", () -> {
			reads++;
			return source.value;
		}).build(context).node();
		root.add(node);
		context.stateStore.endFrame();
		source.value = "two";
		node.detach();
		context.flushBindings(root);
		var hidden = reads == 1 && node.text == "one" && source.hasFieldReaders(0);
		source.value = "three";
		root.add(node);
		context.flushBindings(root);
		var restored = reads == 2 && node.text == "three";
		context.stateStore.dispose();
		context.dispose();
		if (!hidden) throw new Exception("Hidden binding read early: reads=" + reads + " text=" + node.text);
		if (!restored)
			throw new Exception("Remounted binding stayed stale: reads=" + reads + " text=" + node.text);
		if (source.hasFieldReaders(0)) throw new Exception("Disposed binding kept its subscription");
		return true;
	}
}

@:test function liveText():Void
	LiveTextMain.liveText();
