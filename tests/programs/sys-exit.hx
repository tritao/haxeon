// The exit native ends the process with its code before main returns.

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

function main():Int {
	var code = 40;
	code += 2;
	exit(code);
	return 1;
}
