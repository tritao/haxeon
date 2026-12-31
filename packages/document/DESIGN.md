# HXON design and grammar · experimental draft

The Haxeon Document Language provides one syntax and one schema infrastructure for independent domain languages. Applications keep their own rules for geometry, identity binding, units, asset resolution and permitted functions. The design draws on HCL and Beartooth's source-preserving document transactions. It supports a shared subset of Beartooth syntax. Files are UTF-8.

## Package boundaries

* `std.expression` has no document dependency. Construct an expression tree programmatically or use HXON. Evaluation receives named expressions and explicit host capabilities.
* `std.document` depends on expression syntax. It keeps original text, block start offsets, explicit IDs, expression trees and half-open byte ranges for field values. With a host resolver it reads several files as one tree and keeps the file of each block. It can parse and edit without a schema or evaluator.
* `std.schema` uses both packages. Each contract has one authority, either HXON text or a Haxeon type. Both paths produce a Schema. The trusted [bootstrap](../schema/src/hxon.schema.hxon) declares the schema vocabulary in HXON itself. Consumers may load schema text at runtime.
* Applications decide when to publish a candidate and how to map a stable header ID to a persistent object. A label can change independently of identity. An absent ID means the host must establish identity before persisting a binding.

## Implemented grammar

    document = (block | import | defaults | let)+ EOF
    block    = name string* reference? "{" (field | block | import | defaults | let)* "}"
    import   = "import" string
    defaults = "defaults" name "{" field* "}"
    let      = "let" name "=" expr
    field    = name "=" expr
    reference = "#" [A-Za-z0-9] [A-Za-z0-9_-]*
    expr     = conjunct ("||" conjunct)*
    conjunct = compared ("&&" compared)*
    compared = sum (("==" | "!=" | "<" | "<=" | ">" | ">=" | "in") sum)?
    sum      = product (("+" | "-") product)*
    product  = primary (("*" | "/") primary)*
    primary  = number suffix? | string | reference | "true" | "false" | "null"
             | path | ("-" | "!") primary | "(" expr ")" | conditional
             | name "(" (expr ("," expr)*)? ")"
             | "[" (expr ("," expr)* ","?)? "]"
             | "{" (field ("," field)* ","?)? "}"
    conditional = "if" "(" expr ")" expr "else" expr
    path     = name ("." name)*

Identifiers use ASCII letters and underscore, then also digits. Numbers are decimals with a required integer part and optional fractional part and optional scientific exponent (for example 1.25e-12). Suffixes are adjacent identifiers. Strings use JSON escaping. Whitespace, // lines and /* comments */ separate tokens. Fields are unique in their block. Separate successive fields with trivia. IDs are case-sensitive and unique in a document with all its imports. A block nothing refers to needs none. Repeated block kinds and labels are legal.

An ID ends at a space, comment, bracket, comma or string, so `#a-b` is one ID. `import`, `defaults`, `let` and `in` are not reserved: `import = 1`, `import "x" { }`, `defaults = 1`, `defaults "x" { }`, `let = 1`, `let { }`, `in = 1`, `in { }` and the unit suffix `10in` stay ordinary fields, blocks and quantities.

The last element of a list or record may have a comma after it, so a long one can hold an element a line. A call's arguments, which rarely span lines, may not.

`if (door.wide) 1200mm else 900mm` is Haxeon's conditional expression. `else` is required, since a field always has a value, and `else if` needs no rule of its own. Each branch takes all that follows it: `if (a) 1 else 2 + 3` is 5 when `a` is false. `if` and `else` are not reserved. Only `if` before a parenthesis starts a conditional, so `if.x` is a path and `if = 1` a field.

An imported file may hold no block at all. Division is arithmetic. Exact rational arithmetic is deferred.

## Comparison and logic

* `==` and `!=` take two numbers of one dimension, two texts, two booleans, or null and anything. `<`, `<=`, `>` and `>=` take two numbers of one dimension or two texts, which order by code point. `in` tests whether the left value equals any element of a right-hand list using the same equality rules (and checks every element's compatibility). Everything else is an error that names both sides, as `width == 3` is for a length: a comparison that is always false hides a mistake. Lists and records do not compare.
* `+` and `-` also operate on two lists: `a + b` concatenates them, and `a - b` keeps the elements of `a` that do not equal any element of `b`.
* Quantities compare in base units, where 0.1m and 100mm need not be the same Float. Two numbers a few units in the last place apart are equal, so `<` is false and `<=` true of them.
* `&&`, `||`, `!` and the condition of an `if` take booleans only. No other value stands for true or false.
* `&&` and `||` evaluate their right side, and `if` a branch, only when the result depends on it. What is not evaluated cannot fail or call the host, and is not among the dependencies of that evaluation. A rename still rewrites the paths in it, and an `#id` in it must still name a block.
* A comparison does not chain. `a < b < c` is a syntax error, not a comparison of a boolean with `c`.

## Canonical layout

`document.format()` and `haxeon fmt` write one layout, which depends only on tokens, comments and blank lines, so formatting twice changes nothing. Expressions keep their spelling, spaces and line breaks. One thing in them is normalized: a trailing comma goes when its bracket closes on the line of the last element, and stays when the bracket is on a line of its own.

## Editing contract

Parse once per snapshot. Select existing fields by handle from that snapshot. Reject stale or duplicate targets, splice each file in source order and parse the combined candidate. Offsets belong to a file, so handles are told apart by identity and staleness by the snapshot's own file objects. A syntactically valid edit may still fail schema checks. Keep the prior snapshot for rollback and undo. A visual drag of a calculated width needs an explicit choice of driving parameter before any replacement.

## Typed block bindings

A Binding keeps the source document, evaluated dependency graph and typed root together. The schema controls which child kinds appear as typed arrays. A BlockHeader carries the original kind, labels and optional identity. Mixed child order lives in the document tree. Quantity fields keep the dimension and base-unit amount. Binding edits apply to existing scalar literals and revalidate the complete candidate before returning a fresh snapshot. A failed edit leaves the previous snapshot available.

Structural transactions record UTF-8 ranges for labels, block boundaries and identifier tokens in reference expressions. First splice labels, deletions and appended children and parse the result. Pair surviving siblings by source order, skipping removed subtrees and appended children. This yields a simultaneous old-to-new path mapping, including cycles such as swapping two names. Rewrite identifier tokens in surviving expressions only. Reparse if any references changed, then validate the whole candidate. A detached schema default cannot be edited in this transaction.

## Block references

`#id` as a value is its own expression, `Reference(id)`, and never a string, so an editor can tell it from the color `"#41484D"`. It evaluates to the ID as text: the expression package knows no blocks. `std.schema` rejects one that names no block, in fields, `defaults` blocks and schema defaults alike. A field of type `reference` or `reference:KIND` also checks IDs written as strings.

## Imports

An `import` stands for the top-level blocks of the file it names. In a block they join its children. At the top level of the main file they join its root ahead of the root's own children, because a schema has one root. A main file with no root or several takes them as roots.

Paths are relative to the importing file. The parser normalizes them and asks the host for the text, so nothing here touches a file system. A file merges once: two importers may share a catalog when it lands in the same block, and importing it into two different blocks is an error, as its blocks and IDs would exist twice. Cycles are errors that spell out the chain.

The files stay separate. An edit rewrites the file its target is in, and a move between blocks of different files takes the text along.

## Scoped defaults

`defaults KIND { ... }` gives fields to every block of that kind inside the enclosing block, at any depth. A block's own field wins, then the innermost `defaults`, then the contextual and declared defaults of the schema. At the top level of a file it covers that file's blocks and what they import. Each block evaluates the expression as its own field.

## Local bindings (`let`)

`let name = expr` declares a schema-invisible, lexically scoped constant at file top level or inside a block. Expressions in the same scope and descendant blocks (or imported files) refer to it by its bare `name`; an inner `let` of the same name shadows an outer one. Duplicate `let` names in the same scope and cyclic `let` references are errors. `let` bindings are evaluated once per snapshot and participate in incremental dependency invalidation and structural reference rewrites.

## Evaluation across snapshots

Each candidate receives its own evaluator. Compare previously successful expressions by fully qualified path, syntax and the unit or function definitions used. Traverse reverse edges from changed, removed and explicitly invalidated keys. Carry successful values and their direct references outside that set to the candidate. A new or invalidated field evaluates on demand, and schema validation resolves all present fields. Errors leave the previous result cache intact. Reference rewrites establish new edges on the next successful evaluation.

The cache applies to expression results. Parsing, schema checks and typed projection still process the complete candidate. Hosts must treat expression trees and values as immutable and explicitly invalidate fields that read external state through unchanged callbacks.

## Before standard library promotion

Exercise real Beartooth assets and Materia BIM documents through their consumers. Measure large-file edit costs. Add incomplete-buffer recovery, schema migrations, richer typed diagnostics, completions and property inspectors. Keep application-specific syntax extensions outside the base grammar. No domain runtime or native plugin is required by these packages.

## Version and compatibility

This draft is HXON 0.3. It was called HXD before: the packages keep no names from then, and documents are `.hxon` files. Every valid HXD 0.1 document parses to the same tree, but for a call of a host function named `if`.

0.3 adds trailing commas, comparisons, `&&`, `||`, `!` and `if (condition) a else b`. The one valid 0.2 expression that reads differently is a call of a function a host registered as `if`, which must be renamed:

    before    height = if(tall, 3m, 2m)
    after     height = if (tall) 3m else 2m

Consumers select this experimental revision through their package dependency. There is no mandatory in-band version directive. Domain schemas version their own data independently. A change that alters the parse or evaluation of a valid document requires a new draft and migration notes with before and after examples. Preserve the existing fixtures as compatibility tests. Before a stable release, evaluate grammar changes against Beartooth and Materia consumers.

## Regression baseline

The [independent calculations test](../expression/tests/src/EvaluationTests.hx) exercises 1,000 pairs of input and calculated fields. A single width change must trigger one measurement callback and reuse 1,998 field values. This is a deterministic work count. Record wall time separately with the compiler revision, target and machine when comparing optimizations.
