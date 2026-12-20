@:nullSafety(Off)
function empty():runtime.NativeHandle<"test_handle">
	return null;

function main():Int
	return empty() == null ? 42 : 0;
