import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.StyledText;
import haxeon.ui.TextStyle;
import haxeon.ui.component.LiveText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shared;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Divider;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.reactive.Signal;

// A stable component lets the virtual list handle scroll changes in its own scope.
private struct MarketView implements Component implements Equatable {
	public static final Kind = StyleType("market");

	final revision:Int;
	final content:Child;

	public function new(revision:Int, content:View) {
		this.revision = revision;
		this.content = Child(content);
	}

	public function kind():StyleType return Kind;
	public function body(context:BuildContext):ViewRoot return content.view.build(context);
}

private class InitialFocus implements View {
	final app:Main;
	final control:View;

	public function new(app:Main, control:View) {
		this.app = app;
		this.control = control;
	}

	public function build(context:BuildContext):ViewRoot {
		var result = control.build(context);
		if (app.enteringBasket) context.requestFocusAfterLayout(result.id);
		return result;
	}
}

private struct ProductRow implements Component implements Equatable {
	public static final Kind = StyleType("product");

	final app:Shared<Main>;
	final id:Int;
	final quantity:Int;
	final compact:Bool;
	final focusRemove:Bool;

	public function new(app:Main, id:Int, quantity:Int, compact:Bool, focusRemove:Bool) {
		this.app = Shared(app);
		this.id = id;
		this.quantity = quantity;
		this.compact = compact;
		this.focusRemove = focusRemove;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot
		return app.value.row(id, quantity, compact, focusRemove).build(context);
}

private class BoundBadge implements View {
	final content:View;
	final readColor:Void->Color;

	public function new(content:View, escaping readColor:Void->Color) {
		this.content = content;
		this.readColor = readColor;
	}

	public function build(context:BuildContext):ViewRoot {
		var result = content.build(context);
		context.bindStyle(@:privateAccess result.node(), bound -> bound.value.background = readColor());
		return result;
	}
}

private class BoundAction implements View {
	final control:View;
	final readLabel:Void->String;

	public function new(control:View, escaping readLabel:Void->String) {
		this.control = control;
		this.readLabel = readLabel;
	}

	public function build(context:BuildContext):ViewRoot {
		var result = control.build(context);
		context.bindSemanticsLabel(@:privateAccess result.node(), readLabel);
		return result;
	}
}

private struct BoundProductRow implements Component implements Equatable {
	public static final Kind = StyleType("bound-product");

	final app:Shared<Main>;
	final slotIndex:Shared<Signal<Int>>;
	final compact:Bool;

	public function new(app:Main, slotIndex:Signal<Int>, compact:Bool) {
		this.app = Shared(app);
		this.slotIndex = Shared(slotIndex);
		this.compact = compact;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot
		return app.value.boundRow(slotIndex.value, compact).build(context);
}

class Main implements UiApplication {
	static inline var transparent = -1;
	static inline var ink = 0x143c34;
	static inline var lime = 0xd4fa85;
	static inline var white = 0xffffff;
	static final tint = [white, 0xffdac7, 0xffebae, 0xcde6ff, 0xdfd7fa];

	final store = new Register();
	final filterVersion = new Signal(0);
	final ui:UiContext;
	final host:UiHostContext;
	final scroll = new ScrollController();
	var compact = false;
	var root:Null<MarketView>;
	var revision = 0;
	var listLength = -1;
	public var enteringBasket(default, null) = false;

	static function main():Void {
		var options = new UiHostOptions();
		options.title = "Market";
		options.width = 480;
		options.height = 800;
		#if !wasm
		options.fonts = [new UiFontAsset("IBMPlexSans-Regular", "fonts/IBMPlexSans-Regular.ttf", FontFamily.Default)];
		#end
		UiHost.run(host -> new Main(host), options);
	}

	function new(host:UiHostContext) {
		this.host = host;
		ui = new UiContext(null, host.fonts, Theme.light());
	}

	public function context():UiContext return ui;
	public function dispose():Void {}

	static function color(rgb:Int):Color
		return Color.fromBytes(rgb >> 16, (rgb >> 8) & 255, rgb & 255);

	static function box(height:Float, background:Int, radius:Float = 0, gap:Float = 0, pad:Float = 0):LayoutStyle {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = height == 0 ? LayoutAxis.grow() : LayoutAxis.fixed(height);
		style.background = background == transparent ? Color.rgba(0, 0, 0, 0) : color(background);
		style.padding = new Insets(pad, 0, pad, 0);
		style.childGap = gap;
		style.childAlignX = LayoutAlignmentX.Center;
		style.childAlignY = LayoutAlignmentY.Center;
		style.childDistribution = LayoutDistribution.Center;
		style.radius = CornerRadii.all(radius);
		return style;
	}

	static function label(value:String, size:Float = 16, rgb:Int = ink, stretch:Bool = false):View {
		var style = new LayoutStyle();
		if (stretch) style.width = LayoutAxis.grow();
		return new Text(value, style, color(rgb),
			new TextStyleOverride(fontSize: Length.px(size), wrap: TextWrap.None));
	}

	static function boundLabel(key:String, escaping read:Void->StyledText, size:Float = 16, rgb:Int = ink,
			stretch:Bool = false):View {
		var style = new LayoutStyle();
		if (stretch) style.width = LayoutAxis.grow();
		return new LiveText(key, read, style, color(rgb),
			new TextStyleOverride(fontSize: Length.px(size), wrap: TextWrap.None));
	}

	static function action(name:String, content:View, style:LayoutStyle, escaping click:Void->Void):View
		return new Button(name, style, click, variant: ButtonVariant.Primary, labelView: content);

	function resetScroll():Void {
		scroll.stopFling();
		scroll.jumpTo(0, 0);
		filterVersion.value = filterVersion.value + 1;
		root = null;
		host.requestFrame();
	}

	function search(value:String):Void {
		store.filter(value, store.group);
		resetScroll();
	}

	function tab(index:Int):Keyed {
		var name = Register.groups[index];
		var active = store.group == index;
		return new Keyed(name, action(name, label(name, compact ? 12 : 14, active ? ink : white),
			box(40, active ? lime : 0x275248, 8), () -> {
				ui.clearFocus();
				store.filter(store.query, index);
				resetScroll();
			}));
	}

	function header():View {
		var title = new Row([
			new Keyed("name", label(store.reviewing ? "Current sale" : "Market", 20, white, true)),
			new Keyed("register", label("HAXEON   /   REGISTER 01", 12, lime))
		], box(28, transparent));
		var children = [new Keyed("title", title)];
		if (!store.reviewing) {
			var field = box(44, transparent, 8);
			field.padding = new Insets(8, 11, 8, 8);
			var input = new TextField(store.query, search, field,
				label: "Search products or SKU", textColor: color(ink), placeholder: "Search products or SKU");
			var clear = box(44, transparent, 8);
			clear.width = LayoutAxis.fixed(54);
			children.push(new Keyed("search", new Row([
				new Keyed("field", input),
				new Keyed("clear", action("Clear", label("Clear", 14), clear, () -> search("")))
			], box(48, white, 8, 0, 3))));
			children.push(new Keyed("groups",
				new Row([for (i in 0...Register.groups.length) tab(i)], box(40, transparent, 0, 4))));
		}
		return new Column(children, box(store.reviewing ? 60 : 172, ink, 0, 12, compact ? 8 : 16));
	}

	function change(id:Int, delta:Int):Void {
		store.change(id, delta);
		root = null;
		host.requestFrame();
	}

	function productAt(index:Int):View {
		var id = store.idAt(index);
		return new ProductRow(this, id, store.quantity(id), compact, store.reviewing && index == 0);
	}

	function slotId(slotIndex:Signal<Int>):Int {
		var _ = filterVersion.value;
		return store.idAt(slotIndex.value);
	}

	public function boundRow(slotIndex:Signal<Int>, compact:Bool):View {
		var badgeStyle = box(42, white, 8);
		badgeStyle.width = LayoutAxis.fixed(42);
		var details = box(60, transparent, 0, 3);
		details.clipHorizontal = true;
		var badge = new BoundBadge(new Column([new Keyed("letters", boundLabel("letters", () -> {
			var id = slotId(slotIndex);
			return Register.products[id % Register.products.length].initials;
		}, 18))], badgeStyle), () -> {
			var id = slotId(slotIndex);
			return color(tint[Register.products[id % Register.products.length].group]);
		});
		var info = new Row([new Keyed("badge", badge),
			new Keyed("details", new Column([new Keyed("name", boundLabel("name", () -> {
				var id = slotId(slotIndex);
				return Register.products[id % Register.products.length].name;
			}, compact ? 14 : 16, ink, true)),
				new Keyed("sku", boundLabel("sku", () -> {
			var id = slotId(slotIndex);
			var product = Register.products[id % Register.products.length];
			return Register.code(id) + "  ·  " + product.unit;
		}, compact ? 11 : 12, 0x60766f, true))], details)),
			new Keyed("price", boundLabel("price", () -> {
			var id = slotId(slotIndex);
			return Register.money(Register.products[id % Register.products.length].cents);
		}, 14))], box(74, transparent, 0, compact ? 5 : 12));
		var plusStyle = box(44, ink, 22);
		plusStyle.width = LayoutAxis.fixed(44);
		var infoButton = new BoundAction(new Button("Add", box(74, transparent),
			() -> change(slotId(slotIndex), 1),
			variant: ButtonVariant.Primary, labelView: info),
			() -> "Add " + Register.code(slotId(slotIndex)));
		var plusButton = new BoundAction(new Button("Add another", plusStyle,
			() -> change(slotId(slotIndex), 1),
			variant: ButtonVariant.Primary, labelView: label("+", 20, lime)),
			() -> "Add another " + Register.code(slotId(slotIndex)));
		var line = new Row([
			new Keyed("info", infoButton),
			new Keyed("plus", plusButton)
		], box(75, transparent, 0, compact ? 5 : 12, compact ? 8 : 16));
		var divider = new Divider(color: color(0xe4ebe6));
		return new Column([
			new Keyed("line", line),
			new Keyed("divider", divider)
		], box(76, transparent));
	}

	public function row(id:Int, qty:Int, compact:Bool, focusRemove:Bool):View {
		var product = Register.products[id % Register.products.length];
		// The viewport already paints white. Only selected rows need their own fill.
		var bg = qty > 0 ? 0xf3faeb : transparent;
		var badge = box(42, tint[product.group], 8);
		badge.width = LayoutAxis.fixed(42);
		var details = box(60, transparent, 0, 3);
		details.clipHorizontal = true;
		var code = Register.code(id);
		var info = new Row([
			new Keyed("badge", new Column([new Keyed("letters", label(product.initials, 18))], badge)),
			new Keyed("details", new Column([
				new Keyed("name", label(product.name, compact ? 14 : 16, ink, true)),
				new Keyed("sku", label(code + "  ·  " + product.unit, compact ? 11 : 12, 0x60766f, true))
			], details)),
			new Keyed("price", label(Register.money(product.cents), 14))
		], box(74, transparent, 0, compact ? 5 : 12));
		var items = [new Keyed("info", action("Add " + code, info, box(74, transparent), () -> change(id, 1)))];
		if (qty > 0) {
			var minus = box(44, 0xe0ece3, 22);
			minus.width = LayoutAxis.fixed(44);
			var remove = action("Remove " + code, label("-", 20), minus, () -> change(id, -1));
			items.push(new Keyed("minus", focusRemove ? new InitialFocus(this, remove) : remove));
			items.push(new Keyed("quantity", label("" + qty)));
		}
		var plus = box(44, ink, 22);
		plus.width = LayoutAxis.fixed(44);
		items.push(new Keyed("plus",
			action("Add another " + code, label("+", 20, lime), plus, () -> change(id, 1))));
		var line = new Row(items, box(75, bg, 0, compact ? 5 : 12, compact ? 8 : 16));
		var divider = new Divider(color: color(0xe4ebe6));
		return new Column([
			new Keyed("line", line),
			new Keyed("divider", divider)
		], box(76, transparent));
	}

	function footer():View {
		var items:Array<Keyed> = [];
		if (store.reviewing) {
			var empty = box(52, transparent);
			empty.width = LayoutAxis.fixed(60);
			items.push(new Keyed("empty", action("Empty", label("Empty", 16, white), empty, () -> {
				store.empty();
				resetScroll();
			})));
		}
		var name = store.reviewing ? "Back to products" : "View basket";
		var summary = new Row([
			new Keyed("count", label(name + "  ·  " + store.count, compact ? 14 : 16, ink, true)),
			new Keyed("total", label(Register.money(store.total)))
		], box(52, transparent, 8, 0, compact ? 8 : 16));
		var basket = action(name, summary, box(52, lime, 8), () -> {
			store.reviewing = !store.reviewing;
			enteringBasket = store.reviewing;
			resetScroll();
		});
		items.push(new Keyed("basket",
			store.reviewing && store.count == 0 ? new InitialFocus(this, basket) : basket));
		return new Row(items, box(76, ink, 0, 8, 12));
	}

	public function submit(frame:LayoutFrame):RenderNode {
		var narrow = frame.width < 430;
		store.extend(((scroll.offsetY + frame.height) / 76).toInt());
		var current = root;
		if (current != null && compact == narrow && listLength == store.length())
			return ui.submit(current, frame);
		compact = narrow;
		listLength = store.length();
		var middle:View;
		if (store.length() == 0) {
			var message = store.reviewing ? "Your basket is empty" : "No products found";
			middle = new Column([new Keyed("message", label(message))], box(0, white));
		} else {
			var viewport = box(0, white);
			viewport.childDistribution = LayoutDistribution.Start;
			if (store.count == 0 && !store.reviewing) {
				middle = VirtualList.fromSlots("products", store.length(), 76,
					slotIndex -> new BoundProductRow(this, slotIndex, compact),
					viewport, scroll, frame.height);
			} else {
				middle = new VirtualList(store.length(), 76, productAt,
					viewport, index -> Register.code(store.idAt(index)), scroll, frame.height);
			}
		}
		revision++;
		var next = new MarketView(revision, new Column([
			new Keyed("top", header()),
			new Keyed("list", middle),
			new Keyed("bottom", footer())
		], box(0, transparent)));
		root = next;
		var submitted = ui.submit(next, frame);
		enteringBasket = false;
		return submitted;
	}
}
