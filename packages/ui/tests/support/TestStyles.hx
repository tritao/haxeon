import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;

/** Style types and classes the tests select on that no widget declares. */
class TestStyles {
	public static final BoxType = new StyleType("box");
	public static final LabelType = new StyleType("label");
	public static final LocalSnapshotType = new StyleType("local-snapshot");
	public static final PanelType = new StyleType("panel");
	public static final SignType = new StyleType("sign");
	public static final OtherClass = new StyleClass("other");
	public static final OwnedClass = new StyleClass("owned-class");
	public static final PrimaryClass = new StyleClass("primary");
	public static final SharedClass = new StyleClass("shared");
	public static final ToolbarClass = new StyleClass("toolbar");
	public static final CallerChangeClass = new StyleClass("caller-change");
}
