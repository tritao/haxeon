package haxeon.ui.sidebar;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Builder;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.text.Text;

import haxeon.ui.sidebar.SidebarModel;
/** One content-owned tab strip; inactive providers never build. */
struct SidebarHost implements View implements Equatable {
	final model:Shared<SidebarModel>;

	/** The model's revision when described: a sidebar changed since is a change. */
	final revision:Int;
	final onSelect:Handler<String->Void>;
	final iconProvider:Null<Builder<String->Null<haxeon.ui.icons.IconName>>>;
	/** Optional fixed header actions for the active destination. */
	public final headerActions:Null<Builder<String->Null<View>>>;

	/**
	 * A sidebar showing `model`'s selected destination under a strip of its destinations, calling `onSelect` with the
	 * one the user picks; `iconProvider` gives each an icon.
	 */
	public function new(model:SidebarModel, escaping onSelect:String->Void,
			?iconProvider:String->Null<haxeon.ui.icons.IconName>, final activeOnly:Bool = false,
			?headerActions:String->Null<View>) {
		this.model = Shared(model);
		this.revision = model.revision;
		this.iconProvider = iconProvider == null ? null : Builder(iconProvider);
		this.onSelect = Handler(onSelect);
		this.headerActions = headerActions == null ? null : Builder(headerActions);
	}
	public function build(context:BuildContext):ViewRoot {
		var model = this.model.value;
		if (!model.visible) return haxeon.ui.widgets.layout.Spacer(LayoutAxis.fixed(0),
			LayoutAxis.fixed(0)).build(context);
		var selected = model.selected();
		if (selected == null) return Text("No sidebar modes").build(context);
		var items:Array<TabItem> = [];
		for (mode in model.modes) if (mode.visible && (!activeOnly || mode.id == selected.id))
			items.push(TabItem(mode.id, mode.label, SidebarPage(mode), true,
			iconProvider == null ? null : iconProvider.call(mode.id)));
		var style = LayoutStyle {width = LayoutAxis.stretch(), height = LayoutAxis.grow(), clipHorizontal = true};
		// The tab stack must shrink its page to the available height. Vertical
		// clipping here would make the whole stack scroll content and leave
		// the page at its intrinsic height instead of sizing its viewport.
		// Each destination owns its vertical clipping and scrolling.
		var tabs = Tabs(items, selected.id, id -> onSelect.call(id), style, selectionMode: TabsSelectionMode.Controlled,
			headerTrailing: headerActions == null ? null : headerActions.call(selected.id));
		var modifier = RootModifier();
		modifier.onResolved(bounds -> model.rememberWidth(bounds.width));
		return context.build(tabs, modifier);
	}
}

private struct SidebarPage implements View implements Equatable {
	final mode:Shared<SidebarMode>;
	public function new(mode:SidebarMode) this.mode = Shared(mode);
	public function build(context:BuildContext):ViewRoot return mode.value.provider().build(context);
}
