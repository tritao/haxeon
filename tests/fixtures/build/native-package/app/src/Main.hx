package app;

import FooExtra;
import foo.Foo;

// `foo_extra` comes from a header `foo` imports, whose recipe names the library its own `[native] sources` link.
function main():Int
	return Foo.answer() + FooExtra.foo_extra() - 1;
