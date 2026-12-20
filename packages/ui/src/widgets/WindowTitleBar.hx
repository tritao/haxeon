package haxeon.ui.widgets;
import haxeon.ui.CornerRadii;
import haxeon.ui.core.ViewRoot;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Shared;
import haxeon.ui.core.View;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.SizedBox;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;

/**
 * A native drag surface with accessible window controls, which are client regions. An interactive view in `content` is part of
 * the drag surface unless it is wrapped in a client `WindowChrome`.
 */
struct WindowTitleBar implements View implements Equatable {
	/** The width of each window control button, in logical pixels. */
	public static inline final CONTROL_WIDTH:Float = 44.0;

	/** The width of the three window controls together. */
	public static inline final CONTROLS_WIDTH:Float = CONTROL_WIDTH * 3;

	final content:Child;
	final controls:Shared<WindowControls>;

	/** The controls' revision when described: a window maximized or restored since is a change. */
	final revision:Int;

	/** A title bar `height` pixels tall that drags the window, showing `content` beside the window `controls`. */
	public function new(content:View, controls:WindowControls, final height:Float = 38) {
		this.content = Child(content);
		this.controls = Shared(controls);
		this.revision = controls.revision;
	}
	public function build(context:BuildContext):ViewRoot {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(height),
			childAlignY = LayoutAlignmentY.Center,
			background = context.theme.tokens.surfaceRaised
		};
		// The toolbar is the shrinkable viewport; fixed window controls never
		// compete with the toolbar's intrinsic content width.
		var clip = LayoutStyle();
		clip.clipHorizontal = true;
		var viewport = SizedBox(content.view, LayoutAxis.grow(), LayoutAxis.fixed(height), clip);
		var controls = this.controls.value;
		var bar = Row([
			Keyed("content", viewport),
			Keyed("minimize",
				client("minimize", control("Minimize", IconName.WindowMinimize, controls.minimize))),
			Keyed("maximize",
				client("maximize",
				control(controls.maximized ? "Restore" : "Maximize",
				controls.maximized ? IconName.WindowRestore : IconName.WindowMaximize,
				controls.toggleMaximize))),
			Keyed("close", client("close", control("Close", IconName.Close, controls.close)))
		],
			style);
		var modifier = RootModifier();
		modifier.windowDecoration = WindowDecorationRegionKind.Drag;
		return context.build(bar, modifier);
	}

	/** `view` as a client region, which takes the pointer instead of dragging the window. */
	static function client(key:String, view:View):View
		return WindowChrome(WindowDecorationRegionKind.Client, view);
	function control(label:String, icon:IconName, escaping action:Void->Void):Button {
		var style = LayoutStyle {
			width = LayoutAxis.fixed(CONTROL_WIDTH),
			height = LayoutAxis.fixed(height),
			padding = Insets(14, 0, 14, 0)
		};
		style.radius = CornerRadii.all(0);
		var button = Button("",
			style,
			action,
			variant: ButtonVariant.Navigation,
			leadingIcon: icon,
			iconSize: 16,
			accessibilityLabel: label + " window");


		return button;
	}
}
