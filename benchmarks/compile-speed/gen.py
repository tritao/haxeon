#!/usr/bin/env python3
"""Generates one synthetic program per language, equal in structure and size, for the compile-speed benchmark.

The program has UNITS units in packages of GROUP units each. Every unit declares an interface with two implementing
classes, a four-case algebraic data type with a recursive evaluator, a generic function, and a `run` function that
uses those together with a shared generic `Holder<T>` (with a generic `map` taking a closure), a string-keyed hash map,
string building and a call into the previous unit. Each package has a `runAll` that calls its units in order, and
`main` calls the packages and prints a checksum. All arithmetic stays below 2^31 and every `%` has non-negative
operands, so the checksum is the same in every language; `expected(units)` computes it here.

`edit`, a (kind, n) pair, writes the program as the benchmark's edit mode leaves it after its n-th edit, which differs
from the unedited program in one or two files and prints the checksum `expected(units, edit)`:

  body       the literal `k` is given in the middle unit's `run` goes up by n: a change to one function's body
  parameter  the middle unit's `run` gains one or two parameters, named after n and added to `k`, and its caller, the
             package's `runAll`, passes arguments that sum to n: a changed signature with a small fanout. Over the
             edits `distinct_edits` gives, the count alternates, so each edit changes the function's type from the edit
             before, not only a name
  signature  the shared `Holder<T>` gains a public field named after n, which changes the declaration every unit uses,
             and the middle unit's `k` goes up by n

Each n gives a program no earlier edit of a session built, so no toolchain can answer an edit from a cache of outputs it
built before. Half of all n leave the checksum as it was, because `run` drops an odd value that `k` went into;
`distinct_edits` gives the numbers whose checksums tell each build's output from every other's.

  ./benchmarks/compile-speed/gen.py --units 1000 --out out/compile-speed/gen-1000 [--langs haxe,go] [--edit body:1]
"""
import argparse, json, shutil
from pathlib import Path

M = 1000003
GROUP = 50
LANGS = ["haxe", "go", "rust", "java", "csharp", "dart", "kotlin", "swift", "typescript", "blood", "zig", "nim", "zena"]
EDITS = ["body", "parameter", "signature"]


def middle(units):
    return units // 2


def k_literal(i, units, edit):
    """The value unit i ends up giving `k`: its edited value in the middle unit."""
    return i % 97 + (edit[1] if edit and i == middle(units) else 0)


def extra_parameters(n):
    """How many parameters the n-th parameter edit adds."""
    return 1 + n // 2 % 2


def edited_run(i, units, edit, declaration):
    """What unit i's template needs for its `run` under `edit`: K, the expression `k` is given, and STEPS, the parameters a
    parameter edit adds after `seed`, each written as `declaration` with {p} for its name."""
    if not (edit and edit[0] == "parameter" and i == middle(units)):
        return dict(K=str(k_literal(i, units, edit)), STEPS="")
    names = [f"step{edit[1]}", f"more{edit[1]}"][:extra_parameters(edit[1])]
    return dict(K=" + ".join([str(k_literal(i, units, None))] + names),
                STEPS="".join(", " + declaration.format(p=name) for name in names))


def run_arguments(i, units, edit):
    """The arguments a parameter edit's caller passes to unit i's `run` after `acc`; they sum to the edit's number."""
    if not (edit and edit[0] == "parameter" and i == middle(units)):
        return ""
    return f", {edit[1]}" if extra_parameters(edit[1]) == 1 else f", {edit[1] - 1}, 1"


def holder_field(edit, text):
    """A signature edit's new Holder field, written as `text` in each language with {n} for the edit's number."""
    return text.format(n=edit[1]) if edit and edit[0] == "signature" else ""


def expected(units, edit=None):
    acc = 0
    for i in range(units):
        seed = acc
        acc = seed
        shapes = [("rect" + str(i), (seed % 7 + 1) * (i % 5 + 1)), ("circle" + str(i), (seed % 3 + 1) ** 2 * 3)]
        areas = {}
        for label, area in shapes:
            acc = (acc * 31 + area + len(label)) % M
            areas[label] = area
        acc = (acc + sum(areas.values())) % M
        b = acc + k_literal(i, units, edit)
        acc = (b + len("v" + str(b))) % M
        acc = acc if acc % 2 == 0 else seed
        acc = (acc + (acc % 100 + (i % 10) * -3) + M) % M
        acc = (acc + len("".join(str(j + i % 3) + "," for j in range(4)))) % M
        if i > 0:
            acc = (acc * 7 + (i - 1)) % M
    return acc


def distinct_edits(units, kinds):
    """An edit of each kind in `kinds`, in order, with rising numbers chosen so that every edit's checksum differs from the
    unedited program's and from every other edit's, and two parameter edits in a row add different numbers of parameters."""
    seen, edits, n = {expected(units)}, [], 0
    for kind in kinds:
        while True:
            n += 1
            if n > 100 * (len(kinds) + 1):
                raise SystemExit(f"no {len(kinds)} edits of {units} units print different checksums")
            if kind == "parameter" and edits and edits[-1][0] == kind and extra_parameters(n) == extra_parameters(edits[-1][1]):
                continue
            checksum = expected(units, (kind, n))
            if checksum not in seen:
                break
        seen.add(checksum)
        edits.append((kind, n))
    return edits


def subst(template, i, **extra):
    values = dict(I=str(i), H=str(i % 5 + 1), K=str(i % 97), D=str(i % 10), C=str(i % 3), G=str(i // GROUP))
    values.update(extra)
    # Longest keys first so $PREV is not read as $P + REV.
    for key in sorted(values, key=len, reverse=True):
        template = template.replace("$" + key, values[key])
    return template


def groups(units):
    return [list(range(g * GROUP, min(units, (g + 1) * GROUP))) for g in range((units + GROUP - 1) // GROUP)]


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text.lstrip("\n"))


# --- Haxe (Haxeon and stock Haxe share the sources) ---

FEATURES = ["iface", "enum", "closure", "map", "pick", "strbuf"]


def haxe_unit_types(f):
    """The Haxe declarations of one unit, for the enabled features `f`."""
    parts = []
    if "iface" in f:
        parts.append("""
interface Shape$I {
	function area():Int;
	function label():String;
}

class Rect$I implements Shape$I {
	var w:Int;
	var h:Int;

	public function new(w:Int, h:Int) {
		this.w = w;
		this.h = h;
	}

	public function area():Int {
		return w * h;
	}

	public function label():String {
		return "rect" + $I;
	}
}

class Circle$I implements Shape$I {
	var r:Int;

	public function new(r:Int) {
		this.r = r;
	}

	public function area():Int {
		return r * r * 3;
	}

	public function label():String {
		return "circle" + $I;
	}
}
""")
    if "enum" in f:
        parts.append("""
enum Expr$I {
	Lit$I(v:Int);
	Add$I(a:Expr$I, b:Expr$I);
	Mul$I(a:Expr$I, b:Expr$I);
	Neg$I(a:Expr$I);
}
""")
    body = []
    if "enum" in f:
        body.append("""
	static function eval(e:Expr$I):Int {
		return switch e {
			case Lit$I(v): v;
			case Add$I(a, b): eval(a) + eval(b);
			case Mul$I(a, b): eval(a) * eval(b);
			case Neg$I(a): -eval(a);
		}
	}
""")
    if "pick" in f:
        body.append("""
	static function pick<T>(a:T, b:T, first:Bool):T {
		return first ? a : b;
	}
""")
    body.append("""
	public static function helper(x:Int):Int {
		return (x * 7 + $I) % 1000003;
	}
""")
    run = ["\t\tvar acc = seed;"]
    if "map" in f:
        run.append("\t\tvar areas = new Map<String, Int>();")
    else:
        run.append("\t\tvar total = 0;")
    record = "\t\t\tareas.set({label}, {area});" if "map" in f else "\t\t\ttotal += {area};"
    if "iface" in f:
        run.append("\t\tvar shapes:Array<Shape$I> = [new Rect$I(seed % 7 + 1, $H), new Circle$I(seed % 3 + 1)];")
        run.append("\t\tfor (s in shapes) {")
        run.append("\t\t\tacc = (acc * 31 + s.area() + (#if haxeon s.label().byteLength() #else s.label().length #end)) % 1000003;")
        run.append(record.format(label="s.label()", area="s.area()"))
        run.append("\t\t}")
    else:
        run.append("\t\tvar w = seed % 7 + 1, r = seed % 3 + 1;")
        for label, area in (('"rect" + $I', "w * $H"), ('"circle" + $I', "r * r * 3")):
            run.append(f"\t\tacc = (acc * 31 + {area} + (#if haxeon ({label}).byteLength() #else ({label}).length #end)) % 1000003;")
            run.append(record.format(label=label, area=area).replace("\t\t\t", "\t\t", 1))
    if "map" in f:
        run.append("\t\tvar total = 0;\n\t\tfor (v in areas)\n\t\t\ttotal += v;")
    run.append("\t\tacc = (acc + total) % 1000003;")
    if "closure" in f:
        run.append("\t\tvar k = $K;\n\t\tvar b = new Holder(acc).map(x -> x + k);\n\t\tvar s = b.map(x -> \"v\" + x);")
        run.append("\t\tacc = (b.value + (#if haxeon s.value.byteLength() #else s.value.length #end)) % 1000003;")
    else:
        run.append("\t\tvar b = acc + $K;\n\t\tvar s = \"v\" + b;\n\t\tacc = (b + #if haxeon s.byteLength() #else s.length #end) % 1000003;")
    run.append("\t\tacc = pick(acc, seed, acc % 2 == 0);" if "pick" in f else "\t\tacc = acc % 2 == 0 ? acc : seed;")
    if "enum" in f:
        run.append("\t\tvar e = Add$I(Lit$I(acc % 100), Mul$I(Lit$I($D), Neg$I(Lit$I(3))));")
        run.append("\t\tacc = (acc + eval(e) + 1000003) % 1000003;")
    else:
        run.append("\t\tacc = (acc + (acc % 100 + $D * -3) + 1000003) % 1000003;")
    if "strbuf" in f:
        # Haxeon's own builder: StringBuf is the haxe compatibility layer's (see the manifest in gen_haxe).
        add = "#if haxeon sb.append #else sb.add #end"
        run.append("\t\tvar sb = new #if haxeon std.text.StringBuilder #else StringBuf #end();\n\t\tfor (j in 0...4) {\n"
                   f"\t\t\t{add}(\"\" + (j + $C));\n\t\t\t{add}(\",\");\n\t\t}}")
        run.append("\t\tacc = (acc + (#if haxeon sb.toString().byteLength() #else sb.toString().length #end)) % 1000003;")
    else:
        run.append("\t\tvar str = \"\";\n\t\tfor (j in 0...4)\n\t\t\tstr += (j + $C) + \",\";")
        run.append("\t\tacc = (acc + #if haxeon str.byteLength() #else str.length #end) % 1000003;")
    run.append("$PREV\t\treturn acc;")
    body.append("\n\tpublic static function run(seed:Int$STEPS):Int {\n" + "\n".join(run) + "\n\t}\n")
    parts.append("\nclass U$I {" + "".join(body).rstrip("\n").replace("\n\n\n", "\n\n") + "\n}\n")
    return "".join(parts)


def gen_haxe(units, out, features=tuple(FEATURES), per_file=1, edit=None):
    """per_file > 1 puts that many units' declarations in one module (M<n>.hx), for fewer, larger modules."""
    if GROUP % per_file:
        raise SystemExit(f"--units-per-file must divide {GROUP}")
    write(out / "src/Holder.hx", f"""
class Holder<T> {{
	public var value:T;
{holder_field(edit, "	public var revision{n}:Int = 0;\n")}
	public function new(value:T) {{
		this.value = value;
	}}

	public function map<U>(f:T->U):Holder<U> {{
		return new Holder(f(value));
	}}
}}
""")
    module = (lambda i: f"U{i}") if per_file == 1 else (lambda i: f"M{i // per_file}")
    template = haxe_unit_types(features)
    files = {}
    for i in range(units):
        prev = f"\t\tacc = g{(i - 1) // GROUP}.{module(i - 1)}.U{i - 1}.helper(acc);\n" if i else ""
        files.setdefault(module(i), [i // GROUP]).append(subst(template, i, **edited_run(i, units, edit, "{p}:Int"), PREV=prev))
    for name, (group, *bodies) in files.items():
        write(out / f"src/g{group}/{name}.hx", f"package g{group};\n" + "".join(bodies))
    for g, members in enumerate(groups(units)):
        body = "".join(f"\t\tacc = {module(i)}.U{i}.run(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}/Group.hx",
              f"package g{g};\n\nclass Group {{\n\tpublic static function runAll(acc:Int):Int {{\n{body}\t\treturn acc;\n\t}}\n}}\n")
    write(out / "src/Main.hx", haxe_main(len(groups(units))))
    # The program needs no compatibility layer: `--self-hosted` builds do not pass `compat` on to bootstrap/compiler.hl.
    write(out / "haxeon.toml", 'version = 1\nentry = "Main"\nsources = ["src/Main.hx"]\nsourceRoots = ["src"]\n'
          'target = "host"\noutputDir = "build"\n\n[package]\nname = "bench"\n')



def haxe_main(group_count, live=False):
    """The Haxe program's Main, which runs the `group_count` packages and prints the checksum. `live` gives it the entry
    points through which `haxeon run --watch` patches a running program (docs/guides/02-live-editing.md) instead of `main`:
    `start` prints the checksum, and after each patch (`liveRebuild`) the next `tick` prints it again from the patched code,
    outside the patch's own time."""
    body = "".join(f"\t\tacc = g{g}.Group.runAll(acc);\n" for g in range(group_count))
    if live:
        return f"""
class Main {{
	static var patched = false;

	static function checksum():Int {{
		var acc = 0;
{body}		return acc;
	}}

	public static function start(arguments:String):Void
		println(checksum());

	public static function tick():Int {{
		if (patched) {{
			patched = false;
			println(checksum());
		}}
		std.time.Clock.sleep(0.005);
		return 1;
	}}

	public static function liveRebuild():Void
		patched = true;

	public static function saveState():String
		return "";

	public static function restoreState(state:String):Void {{}}

	public static function close():Int
		return 0;

	static function main() {{}}
}}
"""
    return f"""
class Main {{
	static function main() {{
		var acc = 0;
{body}		#if js
		js.Syntax.code("console.log({{0}})", acc);
		#elseif haxeon
		println(acc);
		#else
		Sys.println(acc);
		#end
	}}
}}
"""


# --- Go ---

GO_UNIT = """
package g$G

import (
	"bench/common"
$IMPORTS	"strconv"
	"strings"
)

type Shape$I interface {
	Area() int
	Label() string
}

type Rect$I struct {
	w, h int
}

func (r *Rect$I) Area() int {
	return r.w * r.h
}

func (r *Rect$I) Label() string {
	return "rect" + strconv.Itoa($I)
}

type Circle$I struct {
	r int
}

func (c *Circle$I) Area() int {
	return c.r * c.r * 3
}

func (c *Circle$I) Label() string {
	return "circle" + strconv.Itoa($I)
}

type Expr$I interface {
	isExpr$I()
}

type Lit$I struct{ v int }
type Add$I struct{ a, b Expr$I }
type Mul$I struct{ a, b Expr$I }
type Neg$I struct{ a Expr$I }

func (Lit$I) isExpr$I() {}
func (Add$I) isExpr$I() {}
func (Mul$I) isExpr$I() {}
func (Neg$I) isExpr$I() {}

func eval$I(e Expr$I) int {
	switch e := e.(type) {
	case Lit$I:
		return e.v
	case Add$I:
		return eval$I(e.a) + eval$I(e.b)
	case Mul$I:
		return eval$I(e.a) * eval$I(e.b)
	case Neg$I:
		return -eval$I(e.a)
	}
	panic("unreachable")
}

func pick$I[T any](a, b T, first bool) T {
	if first {
		return a
	}
	return b
}

func Helper$I(x int) int {
	return (x*7 + $I) % 1000003
}

func Run$I(seed int$STEPS) int {
	acc := seed
	shapes := []Shape$I{&Rect$I{seed%7 + 1, $H}, &Circle$I{seed%3 + 1}}
	areas := map[string]int{}
	for _, s := range shapes {
		acc = (acc*31 + s.Area() + len(s.Label())) % 1000003
		areas[s.Label()] = s.Area()
	}
	total := 0
	for _, v := range areas {
		total += v
	}
	acc = (acc + total) % 1000003
	k := $K
	b := common.Map(common.NewHolder(acc), func(x int) int { return x + k })
	s := common.Map(b, func(x int) string { return "v" + strconv.Itoa(x) })
	acc = (b.Value + len(s.Value)) % 1000003
	acc = pick$I(acc, seed, acc%2 == 0)
	var e Expr$I = Add$I{Lit$I{acc % 100}, Mul$I{Lit$I{$D}, Neg$I{Lit$I{3}}}}
	acc = (acc + eval$I(e) + 1000003) % 1000003
	var sb strings.Builder
	for j := 0; j < 4; j++ {
		sb.WriteString(strconv.Itoa(j + $C))
		sb.WriteString(",")
	}
	acc = (acc + sb.Len()) % 1000003
$PREV	return acc
}
"""


def gen_go(units, out, edit=None):
    write(out / "go.mod", "module bench\n\ngo 1.22\n")
    write(out / "common/holder.go", f"""
package common

type Holder[T any] struct {{
	Value T
{holder_field(edit, "	Revision{n} int\n")}}}

func NewHolder[T any](value T) Holder[T] {{
	return Holder[T]{{Value: value}}
}}

func Map[T, U any](h Holder[T], f func(T) U) Holder[U] {{
	return Holder[U]{{Value: f(h.Value)}}
}}
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            pg = (i - 1) // GROUP
            if pg != i // GROUP:
                imports = f'\t"bench/g{pg}"\n'
                prev = f"\tacc = g{pg}.Helper{i - 1}(acc)\n"
            else:
                prev = f"\tacc = Helper{i - 1}(acc)\n"
        write(out / f"g{i // GROUP}/u{i}.go", subst(GO_UNIT, i, **edited_run(i, units, edit, "{p} int"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        body = "".join(f"\tacc = Run{i}(acc{run_arguments(i, units, edit)})\n" for i in members)
        write(out / f"g{g}/group.go", f"package g{g}\n\nfunc RunAll(acc int) int {{\n{body}\treturn acc\n}}\n")
    n = len(groups(units))
    imports = "".join(f'\t"bench/g{g}"\n' for g in range(n))
    body = "".join(f"\tacc = g{g}.RunAll(acc)\n" for g in range(n))
    write(out / "main.go", f'package main\n\nimport (\n\t"fmt"\n{imports})\n\nfunc main() {{\n\tacc := 0\n{body}\tfmt.Println(acc)\n}}\n')


# --- Rust ---

RUST_UNIT = """
use crate::common::Holder;
use std::collections::HashMap;

pub trait Shape$I {
    fn area(&self) -> i64;
    fn label(&self) -> String;
}

pub struct Rect$I {
    w: i64,
    h: i64,
}

impl Shape$I for Rect$I {
    fn area(&self) -> i64 {
        self.w * self.h
    }

    fn label(&self) -> String {
        format!("rect{}", $I)
    }
}

pub struct Circle$I {
    r: i64,
}

impl Shape$I for Circle$I {
    fn area(&self) -> i64 {
        self.r * self.r * 3
    }

    fn label(&self) -> String {
        format!("circle{}", $I)
    }
}

pub enum Expr$I {
    Lit(i64),
    Add(Box<Expr$I>, Box<Expr$I>),
    Mul(Box<Expr$I>, Box<Expr$I>),
    Neg(Box<Expr$I>),
}

fn eval(e: &Expr$I) -> i64 {
    match e {
        Expr$I::Lit(v) => *v,
        Expr$I::Add(a, b) => eval(a) + eval(b),
        Expr$I::Mul(a, b) => eval(a) * eval(b),
        Expr$I::Neg(a) => -eval(a),
    }
}

fn pick<T>(a: T, b: T, first: bool) -> T {
    if first {
        a
    } else {
        b
    }
}

pub fn helper(x: i64) -> i64 {
    (x * 7 + $I) % 1000003
}

pub fn run(seed: i64$STEPS) -> i64 {
    let mut acc = seed;
    let shapes: Vec<Box<dyn Shape$I>> = vec![
        Box::new(Rect$I { w: seed % 7 + 1, h: $H }),
        Box::new(Circle$I { r: seed % 3 + 1 }),
    ];
    let mut areas: HashMap<String, i64> = HashMap::new();
    for s in &shapes {
        acc = (acc * 31 + s.area() + s.label().len() as i64) % 1000003;
        areas.insert(s.label(), s.area());
    }
    let mut total = 0;
    for v in areas.values() {
        total += v;
    }
    acc = (acc + total) % 1000003;
    let k = $K;
    let b = Holder::new(acc).map(|x| *x + k);
    let s = b.map(|x| format!("v{}", x));
    acc = (b.value + s.value.len() as i64) % 1000003;
    acc = pick(acc, seed, acc % 2 == 0);
    let e = Expr$I::Add(
        Box::new(Expr$I::Lit(acc % 100)),
        Box::new(Expr$I::Mul(Box::new(Expr$I::Lit($D)), Box::new(Expr$I::Neg(Box::new(Expr$I::Lit(3)))))),
    );
    acc = (acc + eval(&e) + 1000003) % 1000003;
    let mut sb = String::new();
    for j in 0..4 {
        sb.push_str(&(j + $C).to_string());
        sb.push(',');
    }
    acc = (acc + sb.len() as i64) % 1000003;
$PREV    acc
}
"""


def gen_rust(units, out, edit=None):
    write(out / "Cargo.toml", '[package]\nname = "bench"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n')
    init = holder_field(edit, ", revision{n}: 0")
    write(out / "src/common.rs", f"""
pub struct Holder<T> {{
    pub value: T,
{holder_field(edit, "    pub revision{n}: i64,\n")}}}

impl<T> Holder<T> {{
    pub fn new(value: T) -> Self {{
        Holder {{ value{init} }}
    }}

    pub fn map<U>(&self, f: impl Fn(&T) -> U) -> Holder<U> {{
        Holder {{ value: f(&self.value){init} }}
    }}
}}
""")
    for i in range(units):
        prev = f"    acc = crate::g{(i - 1) // GROUP}::u{i - 1}::helper(acc);\n" if i else ""
        write(out / f"src/g{i // GROUP}/u{i}.rs", subst(RUST_UNIT, i, **edited_run(i, units, edit, "{p}: i64"), PREV=prev))
    for g, members in enumerate(groups(units)):
        mods = "".join(f"pub mod u{i};\n" for i in members)
        body = "".join(f"    acc = u{i}::run(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}/mod.rs", f"{mods}\npub fn run_all(mut acc: i64) -> i64 {{\n{body}    acc\n}}\n")
    n = len(groups(units))
    mods = "".join(f"mod g{g};\n" for g in range(n))
    body = "".join(f"    acc = g{g}::run_all(acc);\n" for g in range(n))
    write(out / "src/main.rs", f"#![allow(dead_code)]\n\nmod common;\n{mods}\nfn main() {{\n    let mut acc: i64 = 0;\n{body}    println!(\"{{}}\", acc);\n}}\n")


# --- Java ---

JAVA_UNIT = """
package g$G;

import common.Holder;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

interface Shape$I {
    int area();

    String label();
}

final class Rect$I implements Shape$I {
    private final int w, h;

    Rect$I(int w, int h) {
        this.w = w;
        this.h = h;
    }

    public int area() {
        return w * h;
    }

    public String label() {
        return "rect" + $I;
    }
}

final class Circle$I implements Shape$I {
    private final int r;

    Circle$I(int r) {
        this.r = r;
    }

    public int area() {
        return r * r * 3;
    }

    public String label() {
        return "circle" + $I;
    }
}

sealed interface Expr$I permits Lit$I, Add$I, Mul$I, Neg$I {}

record Lit$I(int v) implements Expr$I {}

record Add$I(Expr$I a, Expr$I b) implements Expr$I {}

record Mul$I(Expr$I a, Expr$I b) implements Expr$I {}

record Neg$I(Expr$I a) implements Expr$I {}

public final class U$I {
    static int eval(Expr$I e) {
        return switch (e) {
            case Lit$I l -> l.v();
            case Add$I a -> eval(a.a()) + eval(a.b());
            case Mul$I m -> eval(m.a()) * eval(m.b());
            case Neg$I n -> -eval(n.a());
        };
    }

    static <T> T pick(T a, T b, boolean first) {
        return first ? a : b;
    }

    public static int helper(int x) {
        return (x * 7 + $I) % 1000003;
    }

    public static int run(int seed$STEPS) {
        int acc = seed;
        List<Shape$I> shapes = List.of(new Rect$I(seed % 7 + 1, $H), new Circle$I(seed % 3 + 1));
        Map<String, Integer> areas = new HashMap<>();
        for (Shape$I s : shapes) {
            acc = (acc * 31 + s.area() + s.label().length()) % 1000003;
            areas.put(s.label(), s.area());
        }
        int total = 0;
        for (int v : areas.values()) {
            total += v;
        }
        acc = (acc + total) % 1000003;
        int k = $K;
        Holder<Integer> b = new Holder<>(acc).map(x -> x + k);
        Holder<String> s = b.map(x -> "v" + x);
        acc = (b.value + s.value.length()) % 1000003;
        acc = pick(acc, seed, acc % 2 == 0);
        Expr$I e = new Add$I(new Lit$I(acc % 100), new Mul$I(new Lit$I($D), new Neg$I(new Lit$I(3))));
        acc = (acc + eval(e) + 1000003) % 1000003;
        StringBuilder sb = new StringBuilder();
        for (int j = 0; j < 4; j++) {
            sb.append(j + $C);
            sb.append(",");
        }
        acc = (acc + sb.length()) % 1000003;
$PREV        return acc;
    }
}
"""


def gen_java(units, out, edit=None):
    write(out / "src/common/Holder.java", f"""
package common;

import java.util.function.Function;

public final class Holder<T> {{
    public final T value;
{holder_field(edit, "    public final int revision{n} = 0;\n")}
    public Holder(T value) {{
        this.value = value;
    }}

    public <U> Holder<U> map(Function<T, U> f) {{
        return new Holder<>(f.apply(value));
    }}
}}
""")
    for i in range(units):
        prev = f"        acc = g{(i - 1) // GROUP}.U{i - 1}.helper(acc);\n" if i else ""
        write(out / f"src/g{i // GROUP}/U{i}.java", subst(JAVA_UNIT, i, **edited_run(i, units, edit, "int {p}"), PREV=prev))
    for g, members in enumerate(groups(units)):
        body = "".join(f"        acc = U{i}.run(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}/Group.java",
              f"package g{g};\n\npublic final class Group {{\n    public static int runAll(int acc) {{\n{body}        return acc;\n    }}\n}}\n")
    n = len(groups(units))
    body = "".join(f"        acc = g{g}.Group.runAll(acc);\n" for g in range(n))
    write(out / "src/Main.java",
          f"public final class Main {{\n    public static void main(String[] args) {{\n        int acc = 0;\n{body}        System.out.println(acc);\n    }}\n}}\n")


# --- C# ---

CSHARP_UNIT = """
using Common;
using System.Text;

namespace G$G;

interface IShape$I
{
    int Area();
    string Label();
}

sealed class Rect$I : IShape$I
{
    private readonly int w, h;

    public Rect$I(int w, int h)
    {
        this.w = w;
        this.h = h;
    }

    public int Area() => w * h;

    public string Label() => "rect" + $I;
}

sealed class Circle$I : IShape$I
{
    private readonly int r;

    public Circle$I(int r)
    {
        this.r = r;
    }

    public int Area() => r * r * 3;

    public string Label() => "circle" + $I;
}

abstract class Expr$I { }

sealed class Lit$I(int v) : Expr$I
{
    public int V => v;
}

sealed class Add$I(Expr$I a, Expr$I b) : Expr$I
{
    public Expr$I A => a;
    public Expr$I B => b;
}

sealed class Mul$I(Expr$I a, Expr$I b) : Expr$I
{
    public Expr$I A => a;
    public Expr$I B => b;
}

sealed class Neg$I(Expr$I a) : Expr$I
{
    public Expr$I A => a;
}

public static class U$I
{
    static int Eval(Expr$I e) => e switch
    {
        Lit$I l => l.V,
        Add$I a => Eval(a.A) + Eval(a.B),
        Mul$I m => Eval(m.A) * Eval(m.B),
        Neg$I n => -Eval(n.A),
        _ => throw new InvalidOperationException(),
    };

    static T Pick<T>(T a, T b, bool first) => first ? a : b;

    public static int Helper(int x) => (x * 7 + $I) % 1000003;

    public static int Run(int seed$STEPS)
    {
        int acc = seed;
        var shapes = new List<IShape$I> { new Rect$I(seed % 7 + 1, $H), new Circle$I(seed % 3 + 1) };
        var areas = new Dictionary<string, int>();
        foreach (var sh in shapes)
        {
            acc = (acc * 31 + sh.Area() + sh.Label().Length) % 1000003;
            areas[sh.Label()] = sh.Area();
        }
        int total = 0;
        foreach (var v in areas.Values)
        {
            total += v;
        }
        acc = (acc + total) % 1000003;
        int k = $K;
        var b = new Holder<int>(acc).Map(x => x + k);
        var s = b.Map(x => "v" + x);
        acc = (b.Value + s.Value.Length) % 1000003;
        acc = Pick(acc, seed, acc % 2 == 0);
        Expr$I e = new Add$I(new Lit$I(acc % 100), new Mul$I(new Lit$I($D), new Neg$I(new Lit$I(3))));
        acc = (acc + Eval(e) + 1000003) % 1000003;
        var sb = new StringBuilder();
        for (int j = 0; j < 4; j++)
        {
            sb.Append(j + $C);
            sb.Append(',');
        }
        acc = (acc + sb.Length) % 1000003;
$PREV        return acc;
    }
}
"""


def gen_csharp(units, out, edit=None):
    write(out / "bench.csproj", """
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net9.0</TargetFramework>
    <Nullable>disable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <InvariantGlobalization>true</InvariantGlobalization>
    <RootNamespace>Bench</RootNamespace>
  </PropertyGroup>
</Project>
""")
    write(out / "src/Common/Holder.cs", f"""
namespace Common;

public sealed class Holder<T>
{{
    public readonly T Value;
{holder_field(edit, "    public readonly int Revision{n} = 0;\n")}
    public Holder(T value)
    {{
        Value = value;
    }}

    public Holder<U> Map<U>(Func<T, U> f) => new Holder<U>(f(Value));
}}
""")
    for i in range(units):
        prev = f"        acc = G{(i - 1) // GROUP}.U{i - 1}.Helper(acc);\n" if i else ""
        write(out / f"src/G{i // GROUP}/U{i}.cs", subst(CSHARP_UNIT, i, **edited_run(i, units, edit, "int {p}"), PREV=prev))
    for g, members in enumerate(groups(units)):
        body = "".join(f"        acc = U{i}.Run(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/G{g}/Group.cs",
              f"namespace G{g};\n\npublic static class Group\n{{\n    public static int RunAll(int acc)\n    {{\n{body}        return acc;\n    }}\n}}\n")
    n = len(groups(units))
    body = "".join(f"acc = G{g}.Group.RunAll(acc);\n" for g in range(n))
    write(out / "src/Program.cs", f"int acc = 0;\n{body}Console.WriteLine(acc);\n")


# --- Dart ---

DART_UNIT = """
import '../common.dart';
$IMPORTS
abstract interface class Shape$I {
  int area();
  String label();
}

final class Rect$I implements Shape$I {
  final int w, h;

  Rect$I(this.w, this.h);

  @override
  int area() => w * h;

  @override
  String label() => 'rect' + ($I).toString();
}

final class Circle$I implements Shape$I {
  final int r;

  Circle$I(this.r);

  @override
  int area() => r * r * 3;

  @override
  String label() => 'circle' + ($I).toString();
}

sealed class Expr$I {}

final class Lit$I extends Expr$I {
  final int v;
  Lit$I(this.v);
}

final class Add$I extends Expr$I {
  final Expr$I a, b;
  Add$I(this.a, this.b);
}

final class Mul$I extends Expr$I {
  final Expr$I a, b;
  Mul$I(this.a, this.b);
}

final class Neg$I extends Expr$I {
  final Expr$I a;
  Neg$I(this.a);
}

int _eval(Expr$I e) => switch (e) {
      Lit$I(:final v) => v,
      Add$I(:final a, :final b) => _eval(a) + _eval(b),
      Mul$I(:final a, :final b) => _eval(a) * _eval(b),
      Neg$I(:final a) => -_eval(a),
    };

T _pick<T>(T a, T b, bool first) => first ? a : b;

int helper$I(int x) => (x * 7 + $I) % 1000003;

int run$I(int seed$STEPS) {
  var acc = seed;
  final shapes = <Shape$I>[Rect$I(seed % 7 + 1, $H), Circle$I(seed % 3 + 1)];
  final areas = <String, int>{};
  for (final s in shapes) {
    acc = (acc * 31 + s.area() + s.label().length) % 1000003;
    areas[s.label()] = s.area();
  }
  var total = 0;
  for (final v in areas.values) {
    total += v;
  }
  acc = (acc + total) % 1000003;
  final k = $K;
  final b = Holder(acc).map((x) => x + k);
  final s = b.map((x) => 'v' + x.toString());
  acc = (b.value + s.value.length) % 1000003;
  acc = _pick(acc, seed, acc % 2 == 0);
  final Expr$I e = Add$I(Lit$I(acc % 100), Mul$I(Lit$I($D), Neg$I(Lit$I(3))));
  acc = (acc + _eval(e) + 1000003) % 1000003;
  final sb = StringBuffer();
  for (var j = 0; j < 4; j++) {
    sb.write(j + $C);
    sb.write(',');
  }
  acc = (acc + sb.length) % 1000003;
$PREV  return acc;
}
"""


def gen_dart(units, out, edit=None):
    write(out / "lib/common.dart", f"""
final class Holder<T> {{
  final T value;
{holder_field(edit, "  final int revision{n} = 0;\n")}
  Holder(this.value);

  Holder<U> map<U>(U Function(T) f) => Holder(f(value));
}}
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            imports = f"import '../g{(i - 1) // GROUP}/u{i - 1}.dart' as prev;\n"
            prev = f"  acc = prev.helper{i - 1}(acc);\n"
        write(out / f"lib/g{i // GROUP}/u{i}.dart", subst(DART_UNIT, i, **edited_run(i, units, edit, "int {p}"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        imports = "".join(f"import 'u{i}.dart';\n" for i in members)
        body = "".join(f"  acc = run{i}(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"lib/g{g}/group.dart", f"{imports}\nint runAll(int acc) {{\n{body}  return acc;\n}}\n")
    n = len(groups(units))
    imports = "".join(f"import 'g{g}/group.dart' as g{g};\n" for g in range(n))
    body = "".join(f"  acc = g{g}.runAll(acc);\n" for g in range(n))
    write(out / "lib/main.dart", f"{imports}\nvoid main() {{\n  var acc = 0;\n{body}  print(acc);\n}}\n")


# --- Kotlin ---

KOTLIN_UNIT = """
package g$G

import common.Holder

interface Shape$I {
    fun area(): Int

    fun label(): String
}

class Rect$I(private val w: Int, private val h: Int) : Shape$I {
    override fun area(): Int = w * h

    override fun label(): String = "rect" + $I
}

class Circle$I(private val r: Int) : Shape$I {
    override fun area(): Int = r * r * 3

    override fun label(): String = "circle" + $I
}

sealed interface Expr$I

class Lit$I(val v: Int) : Expr$I

class Add$I(val a: Expr$I, val b: Expr$I) : Expr$I

class Mul$I(val a: Expr$I, val b: Expr$I) : Expr$I

class Neg$I(val a: Expr$I) : Expr$I

object U$I {
    private fun eval(e: Expr$I): Int = when (e) {
        is Lit$I -> e.v
        is Add$I -> eval(e.a) + eval(e.b)
        is Mul$I -> eval(e.a) * eval(e.b)
        is Neg$I -> -eval(e.a)
    }

    private fun <T> pick(a: T, b: T, first: Boolean): T = if (first) a else b

    fun helper(x: Int): Int = (x * 7 + $I) % 1000003

    fun run(seed: Int$STEPS): Int {
        var acc = seed
        val shapes: List<Shape$I> = listOf(Rect$I(seed % 7 + 1, $H), Circle$I(seed % 3 + 1))
        val areas = HashMap<String, Int>()
        for (s in shapes) {
            acc = (acc * 31 + s.area() + s.label().length) % 1000003
            areas[s.label()] = s.area()
        }
        var total = 0
        for (v in areas.values) {
            total += v
        }
        acc = (acc + total) % 1000003
        val k = $K
        val b = Holder(acc).map { it + k }
        val s = b.map { "v" + it }
        acc = (b.value + s.value.length) % 1000003
        acc = pick(acc, seed, acc % 2 == 0)
        val e: Expr$I = Add$I(Lit$I(acc % 100), Mul$I(Lit$I($D), Neg$I(Lit$I(3))))
        acc = (acc + eval(e) + 1000003) % 1000003
        val sb = StringBuilder()
        for (j in 0 until 4) {
            sb.append(j + $C)
            sb.append(",")
        }
        acc = (acc + sb.length) % 1000003
$PREV        return acc
    }
}
"""


def gen_kotlin(units, out, edit=None):
    write(out / "src/common/Holder.kt", f"""
package common

class Holder<T>(val value: T) {{
{holder_field(edit, "    val revision{n}: Int = 0\n\n")}    fun <U> map(f: (T) -> U): Holder<U> = Holder(f(value))
}}
""")
    for i in range(units):
        prev = f"        acc = g{(i - 1) // GROUP}.U{i - 1}.helper(acc)\n" if i else ""
        write(out / f"src/g{i // GROUP}/U{i}.kt", subst(KOTLIN_UNIT, i, **edited_run(i, units, edit, "{p}: Int"), PREV=prev))
    for g, members in enumerate(groups(units)):
        body = "".join(f"    acc = U{i}.run(acc{run_arguments(i, units, edit)})\n" for i in members)
        write(out / f"src/g{g}/Group.kt", f"package g{g}\n\nfun runAll(start: Int): Int {{\n    var acc = start\n{body}    return acc\n}}\n")
    n = len(groups(units))
    body = "".join(f"    acc = g{g}.runAll(acc)\n" for g in range(n))
    write(out / "src/Main.kt", f"fun main() {{\n    var acc = 0\n{body}    println(acc)\n}}\n")


# --- Swift (one module, so names carry the unit number) ---

SWIFT_UNIT = """
protocol Shape$I {
    func area() -> Int
    func label() -> String
}

final class Rect$I: Shape$I {
    let w: Int
    let h: Int

    init(_ w: Int, _ h: Int) {
        self.w = w
        self.h = h
    }

    func area() -> Int {
        return w * h
    }

    func label() -> String {
        return "rect" + String($I)
    }
}

final class Circle$I: Shape$I {
    let r: Int

    init(_ r: Int) {
        self.r = r
    }

    func area() -> Int {
        return r * r * 3
    }

    func label() -> String {
        return "circle" + String($I)
    }
}

indirect enum Expr$I {
    case lit(Int)
    case add(Expr$I, Expr$I)
    case mul(Expr$I, Expr$I)
    case neg(Expr$I)
}

private func eval$I(_ e: Expr$I) -> Int {
    switch e {
    case .lit(let v): return v
    case .add(let a, let b): return eval$I(a) + eval$I(b)
    case .mul(let a, let b): return eval$I(a) * eval$I(b)
    case .neg(let a): return -eval$I(a)
    }
}

private func pick$I<T>(_ a: T, _ b: T, _ first: Bool) -> T {
    return first ? a : b
}

func helper$I(_ x: Int) -> Int {
    return (x * 7 + $I) % 1000003
}

func run$I(_ seed: Int$STEPS) -> Int {
    var acc = seed
    let shapes: [any Shape$I] = [Rect$I(seed % 7 + 1, $H), Circle$I(seed % 3 + 1)]
    var areas: [String: Int] = [:]
    for s in shapes {
        acc = (acc * 31 + s.area() + s.label().count) % 1000003
        areas[s.label()] = s.area()
    }
    var total = 0
    for v in areas.values {
        total += v
    }
    acc = (acc + total) % 1000003
    let k = $K
    let b = Holder(acc).map { x in x + k }
    let s = b.map { x in "v" + String(x) }
    acc = (b.value + s.value.count) % 1000003
    acc = pick$I(acc, seed, acc % 2 == 0)
    let e = Expr$I.add(.lit(acc % 100), .mul(.lit($D), .neg(.lit(3))))
    acc = (acc + eval$I(e) + 1000003) % 1000003
    var sb = ""
    for j in 0..<4 {
        sb += String(j + $C)
        sb += ","
    }
    acc = (acc + sb.count) % 1000003
$PREV    return acc
}
"""


def gen_swift(units, out, edit=None):
    write(out / "src/Holder.swift", f"""
final class Holder<T> {{
    let value: T
{holder_field(edit, "    let revision{n}: Int = 0\n")}
    init(_ value: T) {{
        self.value = value
    }}

    func map<U>(_ f: (T) -> U) -> Holder<U> {{
        return Holder<U>(f(value))
    }}
}}
""")
    for i in range(units):
        prev = f"    acc = helper{i - 1}(acc)\n" if i else ""
        write(out / f"src/g{i // GROUP}/u{i}.swift", subst(SWIFT_UNIT, i, **edited_run(i, units, edit, "_ {p}: Int"), PREV=prev))
    for g, members in enumerate(groups(units)):
        body = "".join(f"    acc = run{i}(acc{run_arguments(i, units, edit)})\n" for i in members)
        write(out / f"src/g{g}/group{g}.swift", f"func runAll{g}(_ start: Int) -> Int {{\n    var acc = start\n{body}    return acc\n}}\n")
    n = len(groups(units))
    body = "".join(f"acc = runAll{g}(acc)\n" for g in range(n))
    write(out / "src/main.swift", f"var acc = 0\n{body}print(acc)\n")


# --- TypeScript ---

TS_UNIT = """
import { Holder } from "../common.js";
$IMPORTS
interface Shape$I {
  area(): number;
  label(): string;
}

class Rect$I implements Shape$I {
  constructor(private readonly w: number, private readonly h: number) {}

  area(): number {
    return this.w * this.h;
  }

  label(): string {
    return "rect" + $I;
  }
}

class Circle$I implements Shape$I {
  constructor(private readonly r: number) {}

  area(): number {
    return this.r * this.r * 3;
  }

  label(): string {
    return "circle" + $I;
  }
}

type Expr$I =
  | { kind: "lit"; v: number }
  | { kind: "add"; a: Expr$I; b: Expr$I }
  | { kind: "mul"; a: Expr$I; b: Expr$I }
  | { kind: "neg"; a: Expr$I };

function evaluate(e: Expr$I): number {
  switch (e.kind) {
    case "lit":
      return e.v;
    case "add":
      return evaluate(e.a) + evaluate(e.b);
    case "mul":
      return evaluate(e.a) * evaluate(e.b);
    case "neg":
      return -evaluate(e.a);
  }
}

function pick<T>(a: T, b: T, first: boolean): T {
  return first ? a : b;
}

export function helper$I(x: number): number {
  return (x * 7 + $I) % 1000003;
}

export function run$I(seed: number$STEPS): number {
  let acc = seed;
  const shapes: Shape$I[] = [new Rect$I((seed % 7) + 1, $H), new Circle$I((seed % 3) + 1)];
  const areas = new Map<string, number>();
  for (const s of shapes) {
    acc = (acc * 31 + s.area() + s.label().length) % 1000003;
    areas.set(s.label(), s.area());
  }
  let total = 0;
  for (const v of areas.values()) {
    total += v;
  }
  acc = (acc + total) % 1000003;
  const k = $K;
  const b = new Holder(acc).map((x) => x + k);
  const s = b.map((x) => "v" + x);
  acc = (b.value + s.value.length) % 1000003;
  acc = pick(acc, seed, acc % 2 === 0);
  const e: Expr$I = {
    kind: "add",
    a: { kind: "lit", v: acc % 100 },
    b: { kind: "mul", a: { kind: "lit", v: $D }, b: { kind: "neg", a: { kind: "lit", v: 3 } } },
  };
  acc = (acc + evaluate(e) + 1000003) % 1000003;
  let sb = "";
  for (let j = 0; j < 4; j++) {
    sb += String(j + $C);
    sb += ",";
  }
  acc = (acc + sb.length) % 1000003;
$PREV  return acc;
}
"""


def gen_typescript(units, out, edit=None):
    write(out / "package.json", '{ "type": "module", "private": true }\n')
    write(out / "tsconfig.json", json.dumps(dict(compilerOptions=dict(
        target="es2022", module="nodenext", moduleResolution="nodenext", strict=True, lib=["es2022"],
        outDir="out", rootDir="src", skipLibCheck=True, types=[]), include=["src"]), indent=2) + "\n")
    write(out / "src/common.ts", f"""
export class Holder<T> {{
{holder_field(edit, "  readonly revision{n}: number = 0;\n\n")}  constructor(readonly value: T) {{}}

  map<U>(f: (value: T) => U): Holder<U> {{
    return new Holder(f(this.value));
  }}
}}
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            imports = f'import {{ helper{i - 1} }} from "../g{(i - 1) // GROUP}/u{i - 1}.js";\n'
            prev = f"  acc = helper{i - 1}(acc);\n"
        write(out / f"src/g{i // GROUP}/u{i}.ts", subst(TS_UNIT, i, **edited_run(i, units, edit, "{p}: number"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        imports = "".join(f'import {{ run{i} }} from "./u{i}.js";\n' for i in members)
        body = "".join(f"  acc = run{i}(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}/group.ts", f"{imports}\nexport function runAll(start: number): number {{\n  let acc = start;\n{body}  return acc;\n}}\n")
    n = len(groups(units))
    imports = "".join(f'import * as g{g} from "./g{g}/group.js";\n' for g in range(n))
    body = "".join(f"acc = g{g}.runAll(acc);\n" for g in range(n))
    write(out / "src/main.ts", f"declare const console: {{ log(value: unknown): void }};\n{imports}\nlet acc = 0;\n{body}console.log(acc);\n")


# --- Blood ---

# `Box<dyn Trait>` does not compile (Blood coerces only references to trait objects), so the shapes are locals behind
# `&dyn`. `format!` gives a `&str`, which `String.from` copies into the owned string the map's keys need.
BLOOD_UNIT = """
mod common;
$IMPORTS
trait Shape$I {
    fn area(&self) -> i32;
    fn label(&self) -> String;
}

struct Rect$I {
    w: i32,
    h: i32,
}

impl Shape$I for Rect$I {
    fn area(&self) -> i32 {
        self.w * self.h
    }

    fn label(&self) -> String {
        String.from(format!("rect{}", $I))
    }
}

struct Circle$I {
    r: i32,
}

impl Shape$I for Circle$I {
    fn area(&self) -> i32 {
        self.r * self.r * 3
    }

    fn label(&self) -> String {
        String.from(format!("circle{}", $I))
    }
}

enum Expr$I {
    Lit(i32),
    Add(Box<Expr$I>, Box<Expr$I>),
    Mul(Box<Expr$I>, Box<Expr$I>),
    Neg(Box<Expr$I>),
}

fn eval(e: &Expr$I) -> i32 {
    match e {
        &Expr$I.Lit(v) => v,
        &Expr$I.Add(ref a, ref b) => eval(&**a) + eval(&**b),
        &Expr$I.Mul(ref a, ref b) => eval(&**a) * eval(&**b),
        &Expr$I.Neg(ref a) => -eval(&**a),
    }
}

fn pick<T>(a: T, b: T, first: bool) -> T {
    if first {
        a
    } else {
        b
    }
}

pub fn helper(x: i32) -> i32 {
    (x * 7 + $I) % 1000003
}

pub fn run(seed: i32$STEPS) -> i32 {
    let mut acc: i32 = seed;
    let rect: Rect$I = Rect$I { w: seed % 7 + 1, h: $H };
    let circle: Circle$I = Circle$I { r: seed % 3 + 1 };
    let shapes: [&dyn Shape$I; 2] = [&rect as &dyn Shape$I, &circle as &dyn Shape$I];
    let mut areas: HashMap<String, i32> = HashMap.new();
    for s in shapes {
        acc = (acc * 31 + s.area() + s.label().len() as i32) % 1000003;
        areas.insert(s.label(), s.area());
    }
    let mut total: i32 = 0;
    for v in areas.values() {
        total += v;
    }
    acc = (acc + total) % 1000003;
    let k: i32 = $K;
    let b = common.Holder.new(acc).map(|x: i32| x + k);
    let s = b.map(|x: i32| String.from(format!("v{}", x)));
    acc = (b.value + s.value.len() as i32) % 1000003;
    acc = pick(acc, seed, acc % 2 == 0);
    let e: Expr$I = Expr$I.Add(
        Box.new(Expr$I.Lit(acc % 100)),
        Box.new(Expr$I.Mul(Box.new(Expr$I.Lit($D)), Box.new(Expr$I.Neg(Box.new(Expr$I.Lit(3)))))),
    );
    acc = (acc + eval(&e) + 1000003) % 1000003;
    let mut sb: String = String.new();
    for j in 0..4 {
        sb.push_str(int_to_string(j + $C));
        sb.push_str(",");
    }
    acc = (acc + sb.len() as i32) % 1000003;
$PREV    acc
}
"""


def gen_blood(units, out, edit=None):
    """One flat directory: every `mod name;` loads name.blood from beside the program's entry file."""
    init = holder_field(edit, ", revision{n}: 0")
    write(out / "src/common.blood", f"""
pub struct Holder<T> {{
    pub value: T,
{holder_field(edit, "    pub revision{n}: i32,\n")}}}

impl<T> Holder<T> {{
    pub fn new(value: T) -> Holder<T> {{
        Holder {{ value: value{init} }}
    }}

    pub fn map<U>(&self, f: fn(T) -> U) -> Holder<U> {{
        Holder {{ value: f(self.value){init} }}
    }}
}}
""")
    for i in range(units):
        imports, prev = (f"mod u{i - 1};\n", f"    acc = u{i - 1}.helper(acc);\n") if i else ("", "")
        write(out / f"src/u{i}.blood", subst(BLOOD_UNIT, i, **edited_run(i, units, edit, "{p}: i32"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        mods = "".join(f"mod u{i};\n" for i in members)
        body = "".join(f"    acc = u{i}.run(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}.blood", f"{mods}\npub fn run_all(start: i32) -> i32 {{\n    let mut acc: i32 = start;\n{body}    acc\n}}\n")
    n = len(groups(units))
    mods = "".join(f"mod g{g};\n" for g in range(n))
    body = "".join(f"    acc = g{g}.run_all(acc);\n" for g in range(n))
    write(out / "src/main.blood", f"{mods}\nfn main() -> i32 {{\n    let mut acc: i32 = 0;\n{body}    println_int(acc);\n    0\n}}\n")


# --- Zig ---

# Zig has no interfaces: the shapes are a tagged union that dispatches with `inline else`. It has no closures either, so
# `map` takes a function and what it captures. The unit that `run` calls into is imported as `prev`.
ZIG_UNIT = """
const std = @import("std");
const Allocator = std.mem.Allocator;
const Holder = @import("../common.zig").Holder;
$IMPORTS
pub const Rect$I = struct {
    w: u64,
    h: u64,

    pub fn area(self: Rect$I) u64 {
        return self.w * self.h;
    }

    pub fn label(_: Rect$I, gpa: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(gpa, "rect{d}", .{$I});
    }
};

pub const Circle$I = struct {
    r: u64,

    pub fn area(self: Circle$I) u64 {
        return self.r * self.r * 3;
    }

    pub fn label(_: Circle$I, gpa: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(gpa, "circle{d}", .{$I});
    }
};

pub const Shape$I = union(enum) {
    rect: Rect$I,
    circle: Circle$I,

    pub fn area(self: Shape$I) u64 {
        return switch (self) {
            inline else => |shape| shape.area(),
        };
    }

    pub fn label(self: Shape$I, gpa: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            inline else => |shape| shape.label(gpa),
        };
    }
};

pub const Expr$I = union(enum) {
    lit: i64,
    add: [2]*const Expr$I,
    mul: [2]*const Expr$I,
    neg: *const Expr$I,
};

fn eval(e: *const Expr$I) i64 {
    return switch (e.*) {
        .lit => |v| v,
        .add => |pair| eval(pair[0]) + eval(pair[1]),
        .mul => |pair| eval(pair[0]) * eval(pair[1]),
        .neg => |a| -eval(a),
    };
}

fn pick(comptime T: type, a: T, b: T, first: bool) T {
    return if (first) a else b;
}

fn add(k: u64, x: u64) u64 {
    return x + k;
}

fn tag(gpa: Allocator, x: u64) []const u8 {
    return std.fmt.allocPrint(gpa, "v{d}", .{x}) catch @panic("out of memory");
}

pub fn helper(x: u64) u64 {
    return (x * 7 + $I) % 1000003;
}

pub fn run(gpa: Allocator, seed: u64$STEPS) Allocator.Error!u64 {
    var acc = seed;
    const shapes = [_]Shape$I{
        .{ .rect = .{ .w = seed % 7 + 1, .h = $H } },
        .{ .circle = .{ .r = seed % 3 + 1 } },
    };
    var areas: std.StringHashMapUnmanaged(u64) = .empty;
    for (shapes) |shape| {
        acc = (acc * 31 + shape.area() + (try shape.label(gpa)).len) % 1000003;
        try areas.put(gpa, try shape.label(gpa), shape.area());
    }
    var total: u64 = 0;
    var values = areas.valueIterator();
    while (values.next()) |v| {
        total += v.*;
    }
    acc = (acc + total) % 1000003;
    const k = $K;
    const b = Holder(u64).init(acc).map(u64, @as(u64, k), add);
    const s = b.map([]const u8, gpa, tag);
    acc = (b.value + s.value.len) % 1000003;
    acc = pick(u64, acc, seed, acc % 2 == 0);
    const e: Expr$I = .{ .add = .{
        &.{ .lit = @intCast(acc % 100) },
        &.{ .mul = .{ &.{ .lit = $D }, &.{ .neg = &.{ .lit = 3 } } } },
    } };
    acc = @intCast(@rem(@as(i64, @intCast(acc)) + eval(&e) + 1000003, 1000003));
    var sb: std.ArrayList(u8) = .empty;
    for (0..4) |j| {
        try sb.print(gpa, "{d}", .{j + $C});
        try sb.append(gpa, ',');
    }
    acc = (acc + sb.items.len) % 1000003;
$PREV    return acc;
}
"""

ZIG_BUILD = """
const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    b.installArtifact(b.addExecutable(.{ .name = "bench", .root_module = module }));
    // What an editor's ZLS runs on save, for the errors only the compiler finds.
    const check = b.addExecutable(.{ .name = "bench", .root_module = module });
    b.step("check", "Type-check the program").dependOn(&check.step);
}
"""


def gen_zig(units, out, edit=None):
    write(out / "build.zig", ZIG_BUILD)
    write(out / "src/common.zig", f"""
pub fn Holder(comptime T: type) type {{
    return struct {{
        value: T,
{holder_field(edit, "        revision{n}: u64 = 0,\n")}
        pub fn init(value: T) @This() {{
            return .{{ .value = value }};
        }}

        pub fn map(self: @This(), comptime U: type, context: anytype, comptime f: fn (@TypeOf(context), T) U) Holder(U) {{
            return Holder(U).init(f(context, self.value));
        }}
    }};
}}
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            pg = (i - 1) // GROUP
            path = f"u{i - 1}.zig" if pg == i // GROUP else f"../g{pg}/u{i - 1}.zig"
            imports = f'const prev = @import("{path}");\n'
            prev = "    acc = prev.helper(acc);\n"
        write(out / f"src/g{i // GROUP}/u{i}.zig",
              subst(ZIG_UNIT, i, **edited_run(i, units, edit, "{p}: u64"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        # `u0` is a type in Zig, so the imports are not named after their files.
        imports = "".join(f'const unit{i} = @import("u{i}.zig");\n' for i in members)
        body = "".join(f"    acc = try unit{i}.run(gpa, acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"src/g{g}/group.zig", f'const std = @import("std");\n{imports}\n'
              f"pub fn runAll(gpa: std.mem.Allocator, start: u64) std.mem.Allocator.Error!u64 {{\n"
              f"    var acc = start;\n{body}    return acc;\n}}\n")
    n = len(groups(units))
    imports = "".join(f'const g{g} = @import("g{g}/group.zig");\n' for g in range(n))
    body = "".join(f"    acc = try g{g}.runAll(gpa, acc);\n" for g in range(n))
    write(out / "src/main.zig", f'const std = @import("std");\n{imports}\n'
          "pub fn main(init: std.process.Init) !void {\n    const gpa = init.arena.allocator();\n    var acc: u64 = 0;\n"
          f"{body}    var buffer: [32]u8 = undefined;\n"
          "    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);\n"
          '    try out.interface.print("{d}\\n", .{acc});\n    try out.interface.flush();\n}\n')


# --- Nim ---

# A module is named after its file, so each group's is group<g>.nim.
NIM_UNIT = """
import std/[sugar, tables]
import ../common
$IMPORTS
type
  ShapeKind$I = enum
    Rect$I, Circle$I
  Shape$I = object
    case kind: ShapeKind$I
    of Rect$I:
      w, h: int
    of Circle$I:
      r: int
  ExprKind$I = enum
    Lit$I, Add$I, Mul$I, Neg$I
  Expr$I = ref object
    case kind: ExprKind$I
    of Lit$I:
      v: int
    of Add$I, Mul$I:
      a, b: Expr$I
    of Neg$I:
      operand: Expr$I

proc area(shape: Shape$I): int =
  case shape.kind
  of Rect$I: shape.w * shape.h
  of Circle$I: shape.r * shape.r * 3

proc label(shape: Shape$I): string =
  case shape.kind
  of Rect$I: "rect" & $$I
  of Circle$I: "circle" & $$I

proc eval(e: Expr$I): int =
  case e.kind
  of Lit$I: e.v
  of Add$I: eval(e.a) + eval(e.b)
  of Mul$I: eval(e.a) * eval(e.b)
  of Neg$I: -eval(e.operand)

proc pick[T](a, b: T, first: bool): T =
  if first: a else: b

proc helper$I*(x: int): int =
  (x * 7 + $I) mod 1000003

proc run$I*(seed: int$STEPS): int =
  var acc = seed
  let shapes = [Shape$I(kind: Rect$I, w: seed mod 7 + 1, h: $H), Shape$I(kind: Circle$I, r: seed mod 3 + 1)]
  var areas = initTable[string, int]()
  for shape in shapes:
    acc = (acc * 31 + shape.area() + shape.label().len) mod 1000003
    areas[shape.label()] = shape.area()
  var total = 0
  for v in areas.values:
    total += v
  acc = (acc + total) mod 1000003
  let k = $K
  let b = newHolder(acc).map((x: int) => x + k)
  let s = b.map((x: int) => "v" & $x)
  acc = (b.value + s.value.len) mod 1000003
  acc = pick(acc, seed, acc mod 2 == 0)
  let e = Expr$I(kind: Add$I, a: Expr$I(kind: Lit$I, v: acc mod 100),
    b: Expr$I(kind: Mul$I, a: Expr$I(kind: Lit$I, v: $D),
      b: Expr$I(kind: Neg$I, operand: Expr$I(kind: Lit$I, v: 3))))
  acc = (acc + eval(e) + 1000003) mod 1000003
  var sb = ""
  for j in 0 ..< 4:
    sb.add($(j + $C))
    sb.add(',')
  acc = (acc + sb.len) mod 1000003
$PREV  acc
"""


def gen_nim(units, out, edit=None):
    write(out / "bench.nimble", 'version = "0.1.0"\nauthor = "bench"\ndescription = "bench"\nlicense = "MIT"\n'
          'srcDir = "src"\nbin = @["main"]\n\nrequires "nim >= 2.2.0"\n')
    write(out / "nim.cfg", "--mm:orc\n")
    write(out / "src/common.nim", f"""
type Holder*[T] = object
  value*: T
{holder_field(edit, "  revision{n}*: int\n")}
proc newHolder*[T](value: T): Holder[T] =
  Holder[T](value: value)

proc map*[T, U](holder: Holder[T], f: proc (value: T): U): Holder[U] =
  newHolder(f(holder.value))
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            pg = (i - 1) // GROUP
            path = f"u{i - 1}" if pg == i // GROUP else f"../g{pg}/u{i - 1}"
            imports = f"import {path}\n"
            prev = f"  acc = helper{i - 1}(acc)\n"
        write(out / f"src/g{i // GROUP}/u{i}.nim",
              subst(NIM_UNIT, i, **edited_run(i, units, edit, "{p}: int"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        imports = "".join(f"import u{i}\n" for i in members)
        body = "".join(f"  acc = run{i}(acc{run_arguments(i, units, edit)})\n" for i in members)
        write(out / f"src/g{g}/group{g}.nim",
              f"{imports}\nproc runAll{g}*(start: int): int =\n  var acc = start\n{body}  acc\n")
    n = len(groups(units))
    imports = "".join(f"import g{g}/group{g}\n" for g in range(n))
    body = "".join(f"acc = runAll{g}(acc)\n" for g in range(n))
    write(out / "src/main.nim", f"{imports}\nvar acc = 0\n{body}echo acc\n")


# --- Zena ---

ZENA_UNIT = """
import { StringBuilder } from 'zena:core';
import { Holder } from '../common.zena';
$IMPORTS
interface Shape$I {
  area(): i32;
  label(): String;
}

class Rect$I implements Shape$I {
  w: i32;
  h: i32;

  new(this.w, this.h);

  area(): i32 {
    return this.w * this.h;
  }

  label(): String {
    return 'rect' + `${$I}`;
  }
}

class Circle$I implements Shape$I {
  r: i32;

  new(this.r);

  area(): i32 {
    return this.r * this.r * 3;
  }

  label(): String {
    return 'circle' + `${$I}`;
  }
}

sealed class Expr$I {
  case Lit$I(v: i32)
  case Add$I(a: Expr$I, b: Expr$I)
  case Mul$I(a: Expr$I, b: Expr$I)
  case Neg$I(a: Expr$I)
}

function evaluate(e: Expr$I): i32 {
  return match (e) {
    case Lit$I {v}: v
    case Add$I {a, b}: evaluate(a) + evaluate(b)
    case Mul$I {a, b}: evaluate(a) * evaluate(b)
    case Neg$I {a}: -evaluate(a)
  };
}

function pick<T>(a: T, b: T, first: boolean): T {
  return if (first) a else b;
}

export function helper$I(x: i32): i32 {
  return (x * 7 + $I) % 1000003;
}

export function run$I(seed: i32$STEPS): i32 {
  var acc = seed;
  let shapes: Array<Shape$I> = [new Rect$I(seed % 7 + 1, $H), new Circle$I(seed % 3 + 1)];
  let areas = new HashMap<String, i32>();
  for (let s in shapes) {
    acc = (acc * 31 + s.area() + s.label().length) % 1000003;
    areas[s.label()] = s.area();
  }
  var total = 0;
  for (let entry in areas) {
    total += entry.value;
  }
  acc = (acc + total) % 1000003;
  let k = $K;
  let b = new Holder(acc).map((x) => x + k);
  let s = b.map((x) => `v${x}`);
  acc = (b.value + s.value.length) % 1000003;
  acc = pick(acc, seed, acc % 2 == 0);
  let e: Expr$I = new Add$I(new Lit$I(acc % 100), new Mul$I(new Lit$I($D), new Neg$I(new Lit$I(3))));
  acc = (acc + evaluate(e) + 1000003) % 1000003;
  let sb = new StringBuilder();
  for (var j = 0; j < 4; j += 1) {
    sb.append(`${j + $C}`);
    sb.append(',');
  }
  acc = (acc + sb.toString().length) % 1000003;
$PREV  return acc;
}
"""


def gen_zena(units, out, edit=None):
    write(out / "common.zena", f"""
export class Holder<T> {{
  value: T;
{holder_field(edit, "  revision{n}: i32 = 0;\n")}
  new(this.value);

  map<U>(f: (value: T) => U): Holder<U> {{
    return new Holder(f(this.value));
  }}
}}
""")
    for i in range(units):
        imports, prev = "", ""
        if i:
            imports = f"import {{ helper{i - 1} }} from '../g{(i - 1) // GROUP}/u{i - 1}.zena';\n"
            prev = f"  acc = helper{i - 1}(acc);\n"
        write(out / f"g{i // GROUP}/u{i}.zena", subst(ZENA_UNIT, i, **edited_run(i, units, edit, "{p}: i32"), IMPORTS=imports, PREV=prev))
    for g, members in enumerate(groups(units)):
        imports = "".join(f"import {{ run{i} }} from './u{i}.zena';\n" for i in members)
        body = "".join(f"  acc = run{i}(acc{run_arguments(i, units, edit)});\n" for i in members)
        write(out / f"g{g}/group.zena", f"{imports}\nexport function runAll(start: i32): i32 {{\n  var acc = start;\n{body}  return acc;\n}}\n")
    n = len(groups(units))
    imports = "".join(f"import * as g{g} from './g{g}/group.zena';\n" for g in range(n))
    body = "".join(f"  acc = g{g}.runAll(acc);\n" for g in range(n))
    write(out / "Main.zena", f"import {{ console }} from 'zena:console';\n{imports}\nexport function main(): void {{\n"
          f"  var acc = 0;\n{body}  console.log(`${{acc}}`);\n}}\n")


GENERATORS = dict(haxe=gen_haxe, go=gen_go, rust=gen_rust, java=gen_java, csharp=gen_csharp, dart=gen_dart,
                  kotlin=gen_kotlin, swift=gen_swift, typescript=gen_typescript, blood=gen_blood, zig=gen_zig, nim=gen_nim,
                  zena=gen_zena)


def source_lines(directory):
    count = 0
    for path in directory.rglob("*"):
        # build.zig describes the build, as Cargo.toml does; it is not the program.
        if path.is_file() and path.name != "build.zig" and path.suffix in (
                ".hx", ".go", ".rs", ".java", ".cs", ".dart", ".kt", ".swift", ".ts", ".blood", ".zig", ".nim", ".zena"):
            count += sum(1 for line in path.read_text().splitlines() if line.strip())
    return count


def generate(units, out, langs=LANGS, without=(), per_file=1, edit=None):
    """Writes out/<lang>/ for each language (replacing an earlier copy) and out/expected.txt; returns line counts.

    `without` (feature names from FEATURES) and `per_file` vary the Haxe program only, to find what a Haxe compiler's
    time goes to; every variant computes the same checksum. `edit`, a (kind, n) pair with a kind from EDITS and n >= 1,
    writes the program after that edit."""
    if (without or per_file != 1) and set(langs) != {"haxe"}:
        raise SystemExit("feature variants exist only for the Haxe sources")
    if edit and (edit[0] not in EDITS or edit[1] < 1 or units < 2):
        raise SystemExit(f"edit {edit!r}: an edit is one of {', '.join(EDITS)} with a number from 1, on 2 units or more")
    unknown = set(without) - set(FEATURES)
    if unknown:
        raise SystemExit(f"unknown features: {', '.join(sorted(unknown))} (known: {', '.join(FEATURES)})")
    out.mkdir(parents=True, exist_ok=True)
    (out / "expected.txt").write_text(f"{expected(units, edit)}\n")
    lines = {}
    for lang in langs:
        target = out / lang
        if target.exists():
            shutil.rmtree(target)
        if lang == "haxe":
            gen_haxe(units, target, [f for f in FEATURES if f not in without], per_file, edit)
        else:
            GENERATORS[lang](units, target, edit)
        lines[lang] = source_lines(target)
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--units", type=int, required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--langs", default=",".join(LANGS))
    ap.add_argument("--without", default="", help=f"Haxe only: features to replace with plain code ({','.join(FEATURES)})")
    ap.add_argument("--units-per-file", type=int, default=1, help="Haxe only: units per module")
    ap.add_argument("--edit", help="KIND[:N]: the program after the edit mode's N-th edit, a body, parameter or signature edit")
    a = ap.parse_args()
    edit = None
    if a.edit:
        kind, _, n = a.edit.partition(":")
        edit = (kind, int(n or 1))
    lines = generate(a.units, Path(a.out), a.langs.split(","), [f for f in a.without.split(",") if f], a.units_per_file,
                     edit)
    print(f"expected checksum {expected(a.units, edit)}")
    for lang, count in lines.items():
        print(f"{lang:12}{count:>10} lines")


if __name__ == "__main__":
    main()
