package samepackage;

/** Names a type of its package only in a default argument: the module must load it without an import. */
function unpack(?limit:Int = DefaultArgumentReader.LIMIT):Int
	return limit;
