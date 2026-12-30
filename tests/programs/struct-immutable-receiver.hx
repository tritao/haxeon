// A struct whose fields are all final cannot be written in place, so its methods read their receiver even when they pass
// a composite field on: they may be called on a temporary, and on a final field of a class.
import runtime.ValueText;

struct ImmutablePoint {
	public final x:Int;
	public final y:Int;
	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

function sum(point:ImmutablePoint):Int return point.x + point.y;

struct ImmutableLabel {
	public final text:String;
	public final at:ImmutablePoint;
	public function new(text:String, at:ImmutablePoint) {
		this.text = text;
		this.at = at;
	}
	public function weight():Int return text.byteLength() + sum(at);
	public function words():Array<String> return [text, ValueText.of(sum(at))];
}

class LabelHolder {
	public final label:ImmutableLabel;
	public function new(label:ImmutableLabel) this.label = label;
	public function weight():Int return label.weight();
}

function main():Int {
	if (new ImmutableLabel("abc", new ImmutablePoint(1, 2)).weight() != 6) return 1;
	var holder = new LabelHolder(new ImmutableLabel("ab", new ImmutablePoint(3, 4)));
	if (holder.weight() != 9) return 2;
	var total = 0;
	for (word in holder.label.words()) total += word.byteLength();
	return total == 3 ? 42 : 3;
}
