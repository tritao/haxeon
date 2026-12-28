import std.Disposable;

class Texture implements Disposable {
	public function new(public final name:String) {}

	public function dispose():Void
		println('disposed $name');
}

class Panel implements Disposable {
	final background = Texture("background");
	final layers:Array<Texture> = [];
	@:borrowed final theme:Texture; // the application disposes of it

	public function new(theme:Texture) {
		this.theme = theme;
		layers.push(Texture("layer"));
	}

	public function describe():String
		return 'panel in ${theme.name}';

	public function dispose():Void {
		background.dispose();
		releaseLayers();
	}

	function releaseLayers():Void
		for (layer in layers)
			layer.dispose();
}

function main():Void {
	final theme = Texture("theme");
	defer theme.dispose();
	final panel = Panel(theme);
	defer panel.dispose();
	println(panel.describe());
}
