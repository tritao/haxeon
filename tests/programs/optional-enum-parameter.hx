enum Reply {
	Value(value:Int, ?message:String);
	Flag(value:Int, ?inverted:Bool, ?note:String);
}

function main():Int {
	var result:Reply = Reply.Value(42);
	// Every argument given: an optional Bool payload is stored nullable whichever arguments follow it.
	var flag:Reply = Reply.Flag(40, false, null), noted:Reply = Reply.Flag(2, true, "x");
	var total = switch result {
		case Reply.Value(value): value;
		default: 0;
	};
	for (reply in [flag, noted])
		switch reply {
			case Reply.Flag(value, inverted, note) if (inverted == true && note == "x"): total -= value;
			case Reply.Flag(value, inverted, note) if (inverted == false && note == null): total += value;
			default: total = -1;
		}
	return total - 38;
}
