import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.controls.Select;
import std.reactive.Signal;
import std.test.Expect;

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** A select in a host that runs again when a value it reads changes, as an application's panel does. */
private class SelectFixture {
	public final reported:Array<String> = [];

	/** The caller's value, and a read of the host that has nothing to do with it. */
	public final model = new Signal<String>("a");
	public final unrelated = new Signal<Int>(0);
	public var accepts = false;

	final fonts:FontCollection;
	final ui:UiContext;
	final host:View;

	public function new(listens:Bool = true) {
		fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		ui = new UiContext(null, fonts);
		ui.diagnose(Verified.everyFrame());
		var options = [
			new SelectOption("a", "Apple", "a"),
			new SelectOption("b", "Banana", "b"),
			new SelectOption("c", "Cherry", "c")
		];
		var onChange:Null<(String) -> Void> = listens ? next -> {
			reported.push(next);
			if (accepts) model.value = next;
		} : null;
		host = new TrackedScope("host", () -> {
			var _ = unrelated.value;
			return new Select<String>(options, model.value, onChange);
		});
		submit();
	}

	public function submit():Void {
		_ = ui.submit(host, new LayoutFrame(300, 300));
	}

	public function dispose():Void {
		ui.dispose();
		fonts.dispose();
	}

	function find(matches:(Semantics) -> Bool):RenderNode {
		var root = ui.root, found:Null<RenderNode> = null;
		if (root == null) throw new Exception("Nothing is mounted");
		root.walk(node -> {
			var semantics = node.semantics;
			if (found == null && semantics != null && matches(semantics)) found = node;
		});
		if (found == null) throw new Exception("No such control");
		return found;
	}

	public function trigger():RenderNode
		return find(semantics -> semantics.role == AccessibilityRole.ComboBox);

	function click(node:RenderNode):Void {
		var bounds = node.globalBounds();
		ui.pointerDown(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
		ui.pointerUp(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
	}

	/** Opens the list and clicks the option labelled `label`, without submitting the result. */
	public function pick(label:String):Void {
		click(trigger());
		submit();
		submit();
		click(find(semantics -> semantics.role == AccessibilityRole.ListItem && semantics.label == label));
	}

	/** Picks the option of `key` with the list closed, as assistive technology does. */
	public function setValue(key:String):Void {
		if (!ui.accessibilityAction(trigger().id.value, AccessibilityRequestAction.SetValue, key, 0, 0, 0))
			Expect.fail('the select did not take the value $key');
	}

	/** Checks what the trigger shows and what it tells assistive technology. */
	public function shows(label:String):Void {
		var node = trigger();
		Expect.equal(node.accessibleValue() ?? "none", label);
		Expect.equal(node.semantics?.label ?? "none", label);
		var texts:Array<String> = [];
		node.walk(part -> if (part.text == label) texts.push(label));
		Expect.equal(texts.length, 1);
	}
}

/** A refused pick shows the caller's value, whether or not the caller is built again, and can be tried again. */
@:test function selectShowsTheCallersValueAfterARefusedPick():Void {
	var fixture = new SelectFixture();
	defer fixture.dispose();
	fixture.shows("Apple");
	fixture.pick("Banana");
	Expect.equal(fixture.reported.join(","), "b");
	// Only the select runs again: the refusal changed nothing the host reads.
	fixture.submit();
	fixture.shows("Apple");
	fixture.unrelated.value++;
	fixture.submit();
	fixture.shows("Apple");
	fixture.pick("Banana");
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,b");
	fixture.shows("Apple");
	fixture.setValue("c");
	fixture.unrelated.value++;
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,b,c");
	fixture.shows("Apple");
}

/** An accepted pick shows, a later refusal goes back to it, and a value the caller sets itself shows too. */
@:test function selectShowsAcceptedPicks():Void {
	var fixture = new SelectFixture();
	defer fixture.dispose();
	fixture.accepts = true;
	fixture.pick("Banana");
	fixture.submit();
	fixture.shows("Banana");
	fixture.accepts = false;
	fixture.pick("Cherry");
	fixture.submit();
	fixture.shows("Banana");
	fixture.model.value = "c";
	fixture.submit();
	fixture.shows("Cherry");
	Expect.equal(fixture.reported.join(","), "b,c");
}

/** Going back to the shown value before the caller's first change is built is reported, so the caller ends with it. */
@:test function selectReportsAPickBackBeforeTheNextBuild():Void {
	var fixture = new SelectFixture();
	defer fixture.dispose();
	fixture.accepts = true;
	fixture.setValue("b");
	fixture.setValue("a");
	fixture.submit();
	Expect.equal(fixture.reported.join(","), "b,a");
	fixture.shows("Apple");
}

/** Without an `onChange` the select keeps the user's choice, until the caller gives a different value. */
@:test function selectWithoutOnChangeKeepsItsChoice():Void {
	var fixture = new SelectFixture(false);
	defer fixture.dispose();
	fixture.pick("Banana");
	fixture.submit();
	fixture.shows("Banana");
	fixture.unrelated.value++;
	fixture.submit();
	fixture.shows("Banana");
	fixture.model.value = "c";
	fixture.submit();
	fixture.shows("Cherry");
}
#end
