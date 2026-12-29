import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.MemoScope;
import haxeon.ui.component.ReadScope;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.widgets.layout.Box;
import std.reactive.Signal;
import std.test.Expect;

/** A leaf whose width tells what built it. */
function scopeLeaf(width:Float):View
	return new Box(LayoutAxis.fixed(width), LayoutAxis.fixed(1.0), Color.rgba(0.0, 0.0, 0.0, 1.0));

function expectWidth(root:RenderNode, width:Float):Void
	Expect.that(root.style.width == LayoutAxis.fixed(width), 'the leaf is ${root.style.width} wide, not $width');

@:test function aReadScopeIsKeptUntilAReadChanges():Void {
	var harness = new ScopeHarness();
	var read = new Signal<Float>(1.0), unrelated = new Signal<Int>(0);
	var runs = 0;
	function describe():View return new ReadScope("value", _ -> {
		runs++;
		return scopeLeaf(read.value);
	});
	expectWidth(harness.show(describe()), 1.0);
	// Each description has a closure of its own, which alone runs nothing.
	harness.show(describe());
	unrelated.value++;
	harness.flush();
	Expect.equal(runs, 1);
	read.value = 2.0;
	Expect.that(harness.context.hasPendingComponentScopes());
	expectWidth(harness.flush(), 2.0);
	Expect.equal(runs, 2);
	harness.context.dispose();
	Expect.that(!read.hasFieldReaders(0), "a scope taken down still reads");
}

@:test function aReadScopeReadsAgainWhatItsLastRunRead():Void {
	var harness = new ScopeHarness();
	var first = new Signal<Bool>(true), left = new Signal<Float>(1.0), right = new Signal<Float>(10.0);
	var scope = new ReadScope("choice", _ -> scopeLeaf(first.value ? left.value : right.value));
	expectWidth(harness.show(scope), 1.0);
	first.value = false;
	expectWidth(harness.flush(), 10.0);
	left.value = 2.0;
	Expect.that(!harness.context.hasPendingComponentScopes(), "it still reads what it no longer shows");
	right.value = 11.0;
	expectWidth(harness.flush(), 11.0);
	harness.context.dispose();
}

@:test function aKeptReadScopeRunsTheNewestBody():Void {
	var harness = new ScopeHarness();
	var read = new Signal<Int>(0);
	function describe(width:Float):View return new ReadScope("value", _ -> {
		var _ = read.value;
		return scopeLeaf(width);
	});
	harness.show(describe(1.0));
	expectWidth(harness.show(describe(2.0)), 1.0);
	read.value++;
	expectWidth(harness.flush(), 2.0);
	harness.context.dispose();
}

@:test function aMemoScopeRunsForAnotherInput():Void {
	var harness = new ScopeHarness();
	var read = new Signal<Float>(0.0);
	var runs = 0;
	function describe(input:String):View return new MemoScope("label", input, text -> {
		runs++;
		return scopeLeaf(text.codePointCount() + read.value);
	});
	expectWidth(harness.show(describe("a")), 1.0);
	// An equal input keeps it, though the text and the closure are other objects.
	harness.show(describe("ab".removeSuffix("b")));
	Expect.equal(runs, 1);
	expectWidth(harness.show(describe("abc")), 3.0);
	Expect.equal(runs, 2);
	read.value = 0.5;
	expectWidth(harness.flush(), 3.5);
	Expect.equal(runs, 3);
	harness.context.dispose();
}

@:test function scopesLayTheirStyleOverTheRoot():Void {
	var style = new LayoutStyle {width = LayoutAxis.fixed(9.0)};
	var scopes:Array<View> = [
		new TrackedScope("tracked", () -> scopeLeaf(1.0), style),
		new ReadScope("read", _ -> scopeLeaf(1.0), style),
		new MemoScope("memo", 1, _ -> scopeLeaf(1.0), style)
	];
	for (scope in scopes) {
		var harness = new ScopeHarness();
		var root = harness.show(scope);
		expectWidth(root, 9.0);
		Expect.that(root.style.height == LayoutAxis.fixed(1.0), "a field the style leaves alone changed");
		harness.context.dispose();
	}
}

@:test function helperNodesDoNotTakeAScopesIdentity():Void {
	function rootOf(helper:Bool, scoped:(() -> View) -> View):RenderNode {
		var harness = new ScopeHarness();
		var root = harness.show(scoped(() -> {
			if (helper) harness.context.createNode(harness.context.rootId("helper"), LayoutVisualKind.Box);
			return scopeLeaf(1.0);
		}));
		harness.context.dispose();
		return root;
	}
	for (scoped in [
		(body:() -> View) -> (new ReadScope("scope", _ -> body()):View),
		(body:() -> View) -> (new MemoScope("scope", 1, _ -> body()):View)
	]) {
		Expect.that(rootOf(true, scoped).id == rootOf(false, scoped).id, "a helper node took the identity of the root");
	}
}

@:test function aScopeBuildsAgainAfterItsBodyThrew():Void {
	for (memo in [false, true]) {
		var harness = new ScopeHarness();
		var fails = true;
		function body():View {
			if (fails) throw new Exception("expected failure");
			return scopeLeaf(4.0);
		}
		function describe():View
			return memo ? new MemoScope("scope", 1, _ -> body()) : new ReadScope("scope", _ -> body());
		Expect.throws(() -> harness.show(describe()));
		fails = false;
		expectWidth(harness.show(describe()), 4.0);
		harness.context.dispose();
	}
}

@:test function onlyTheScopeThatReadRunsAgain():Void {
	var harness = new ScopeHarness();
	var read = new Signal<Float>(1.0);
	var outer = 0, inner = 0;
	harness.show(new ReadScope("outer", _ -> {
		outer++;
		return new ReadScope("inner", (context:BuildContext) -> {
			inner++;
			return scopeLeaf(read.value);
		});
	}));
	read.value = 2.0;
	harness.flush();
	Expect.that(outer == 1 && inner == 2, 'the outer scope ran $outer times, the inner $inner');
	harness.context.dispose();
}

@:test function aScopeNeedsAKey():Void {
	Expect.throws(() -> new ReadScope("", _ -> scopeLeaf(1.0)));
	Expect.throws(() -> new MemoScope("", 1, _ -> scopeLeaf(1.0)));
}
