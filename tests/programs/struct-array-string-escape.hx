import runtime.ValueText;

struct StringPoint {
	public var x:Int;
	public function new(x:Int) this.x = x;
	public function toString():String return "point:" + x;
}

function main():Int {
	var points:Array<StringPoint> = [new StringPoint(42), new StringPoint(7)];
	var rendered = ValueText.of(points);
	if (rendered.byteLength() < 2 || rendered.utf8Bytes().slice(0, 1) != "["
		|| rendered.utf8Bytes().slice(rendered.byteLength() - 1, rendered.byteLength() - 1 + 1) != "]") return 1;
	#if !wasm
	if (rendered.utf8Bytes().indexOf("point:42") < 0 || rendered.utf8Bytes().indexOf("point:7") < 0) return 3;
	#end
	var nested:Array<Dynamic> = [points];
	var nestedRendered = ValueText.of(nested);
	if (nestedRendered.byteLength() < 4 || nestedRendered.utf8Bytes().slice(0, 1) != "[") return 2;
	#if !wasm
	if (nestedRendered.utf8Bytes().indexOf("point:42") < 0 || nestedRendered.utf8Bytes().indexOf("point:7") < 0)
		return 4;
	trace(ValueText.of(points));
	#end
	return 42;
}
