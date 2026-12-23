import std.Disposable;

class Feature implements Disposable {
	public function new(public final name:String) {}

	public function dispose():Void {}
}

class Document implements Disposable {
	final features = ["base" => Feature("base")];

	public function new() {}

	@:borrowed public var root(get, never):Null<Feature>;

	function get_root():Null<Feature>
		return feature("base");

	@:borrowed public function feature(id:String):Null<Feature>
		return features[id];

	/** Borrowed too, but not marked. */
	public function activeFeature():Null<Feature>
		return root;

	public function dispose():Void
		for (feature in features)
			feature.dispose();
}

function main():Void {
	final document = Document();
	defer document.dispose();
	final feature = document.feature("base"); // the document disposes of it
	final root = document.root;
	@:borrowed final active = document.activeFeature();
	println(feature?.name);
	println(root?.name);
	println(active?.name);
}
