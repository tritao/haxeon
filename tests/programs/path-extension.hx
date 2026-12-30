import compiler.core.Paths;

function main():Int {
	var checks = [
		Paths.extension("a/b.c/file.tar.gz") == "gz",
		Paths.extension("a/b.c/file") == "",
		Paths.extension("C:\\dir.x\\name") == "",
		Paths.withoutExtension("a/b.c/file.hl") == "a/b.c/file",
		Paths.withoutExtension("a/b.c/file") == "a/b.c/file",
		Paths.withExtension("out/app.hl", "functions") == "out/app.functions",
		Paths.withExtension("out/app", "hl") == "out/app.hl",
		Paths.addTrailingSlash("") == "/",
		Paths.addTrailingSlash("a/b") == "a/b/",
		Paths.addTrailingSlash("a/b/") == "a/b/",
		Paths.addTrailingSlash("C:\\a") == "C:\\a\\"
	];
	for (index in 0...checks.length)
		if (!checks[index])
			return 100 + index;
	return 42;
}
