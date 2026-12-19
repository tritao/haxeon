package haxeon.ui.style;

/**
 * What a widget's style rules select on: its type, style ID and classes. A widget gives it once, to
 * `BuildContext.styled`, which resolves the style from it and records it on the node.
 */
struct StyleIdentity implements Equatable {
	/** The widget type, such as `Button.Kind`'s name. */
	public final type:String;

	/** The widget's style ID. */
	public final id:Null<String>;

	/** Its classes; nobody changes them after this. */
	public final classes:Array<String>;

	/** An identity of `type`, with its style ID and classes. */
	public function new(type:StyleType, ?id:String, ?classes:Array<StyleClass>) {
		this.type = type.name;
		this.id = id;
		this.classes = StyleTarget.sharedNames(classes);
	}
}
