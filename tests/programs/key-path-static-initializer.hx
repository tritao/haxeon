// A key path literal used only by a static initializer keeps its helpers: its use is recorded for the initializer, which no
// function holds.

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

struct InitValues {
	public var inner:InitInner;
	public var opacity:Float;
	public function new() {
		inner = new InitInner();
		opacity = 1.0;
	}
}

struct InitInner {
	public var gap:Float;
	public function new() gap = 0.0;
}

class InitProperty {
	public final path:WritableKeyPath<InitValues, Float>;
	public function new(path:WritableKeyPath<InitValues, Float>) this.path = path;
}

class KeyPathStaticInitializer {
	static final Gap = new InitProperty(\InitValues.inner.gap);
	static final Opacity = new InitProperty(\InitValues.opacity);

	static function main():Void {
		var values = new InitValues();
		Gap.path.set(values, 3.0);
		Opacity.path.set(values, 0.5);
		exit(values.inner.gap == 3.0 && Opacity.path.get(values) == 0.5 ? 42 : 1);
	}
}
