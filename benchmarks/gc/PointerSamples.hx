// The scalar fields follow the pointer and viewport state in GpuViewport.
// Keep every sample reachable to measure the footprint of the record itself.
class PointerSample {
	public var revision:Int;
	public var pointer:Null<Int>;
	public var x:Float;
	public var y:Float;
	public var margin:Null<Float>;
	public var width:Float;
	public var height:Float;
	public var next:Null<PointerSample>;

	public inline function new(i:Int, link:Null<PointerSample>) {
		this.revision = i;
		this.pointer = (i & 1) == 0 ? i : null;
		this.x = i + 0.5;
		this.y = -i;
		this.margin = (i & 2) == 0 ? null : i * 0.25;
		this.width = i + 1;
		this.height = i + 2;
		this.next = link;
	}
}

class PointerSamples {
	public static function main() {
		var head:Null<PointerSample> = null;
		for (i in 0...1000000)
			head = new PointerSample(i, head);
		var length = 0;
		while (head != null) {
			var i = 999999 - length;
			if (head.revision != i || ((i & 1) == 0 ? head.pointer != i : head.pointer != null)
				|| head.x != i + 0.5 || head.y != -i || ((i & 2) == 0 ? head.margin != null : head.margin != i * 0.25)
				|| head.width != i + 1 || head.height != i + 2)
				throw "Invalid sample";
			length++;
			head = head.next;
		}
		if (length != 1000000)
			throw "Unexpected list length";
		println(length);
	}
}
