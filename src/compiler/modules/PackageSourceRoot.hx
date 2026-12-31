package compiler.modules;

/** A source root whose files belong to a package (`--package-root=NAME=PATH`). */
typedef PackageSourceRoot = {
	final packageName:String;
	final path:String;
}
