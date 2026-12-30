class Item {
	public private(set) var count:Int = 0;

	public function new(public final id:Int, final label:String) {}

	public function bump():Void
		count++;
}

function parsePositive(text:String):Result<Int, String> {
	final n = Int.parse(text).mapErr(e -> '$e')?;
	return n > 0 ? Ok(n) : Err("must be positive");
}

function summarize(text:String):String {
	final result = parsePositive(text);
	if (result is Ok(total))
		return 'ok: $total';
	return "invalid";
}
