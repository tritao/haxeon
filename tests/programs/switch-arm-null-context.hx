// A switch's arms give each other context as a conditional's branches do: a null literal gives none, and makes the
// others' context nullable, so an arm that is itself a conditional with a null branch joins with them.
typedef Holder = {methods:Array<Int>};

function lookup(kind:Int, holder:Null<Holder>):Int {
	var methods = switch kind {
		case 0:
			holder == null ? null : holder.methods;
		case 1:
			var found = holder;
			found == null ? null : found.methods;
		default: null;
	};
	return methods == null ? -1 : methods.length;
}

function nullFirst(kind:Int, values:Array<Int>):Int {
	var chosen = switch kind {
		case 0: null;
		case 1: kind > 5 ? null : values;
		default: values;
	};
	return chosen == null ? -1 : chosen.length;
}

function main():Int {
	var holder = {methods: [1, 2, 3]};
	if (lookup(0, holder) != 3 || lookup(1, holder) != 3 || lookup(0, null) != -1 || lookup(2, holder) != -1)
		return 1;
	if (nullFirst(0, [1]) != -1 || nullFirst(1, [1, 2]) != 2 || nullFirst(2, [1]) != 1)
		return 2;
	return 42;
}
