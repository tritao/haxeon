# HXON design and grammar · experimental draft 1

The Haxeon Document Language provides one syntax and one schema infrastructure for independent domain languages. Applications keep their own rules for geometry, identity binding, units, asset resolution and permitted functions. The design draws on HCL and Beartooth's source-preserving document transactions. It supports a shared subset of Beartooth syntax. Files are UTF-8.

## Package boundaries

* `std.expression` has no document dependency. Construct an expression tree programmatically or use HXON. Evaluation receives named expressions and explicit host capabilities.
* `std.document` depends on expression syntax. It keeps original text, block start offsets, explicit IDs, expression trees and half-open byte ranges for field values. It can parse and edit without a schema or evaluator.
* `std.schema` uses both packages. Each contract has one authority, either HXON text or a Haxeon type. Both paths produce a Schema. The trusted [bootstrap](../schema/src/hxon.schema.hxon) declares the schema vocabulary in HXON itself. Consumers may load schema text at runtime.
* Applications decide when to publish a candidate and how to map a stable header ID to a persistent object. A label can change independently of identity. An absent ID means the host must establish identity before persisting a binding.

## Implemented grammar

    document = block+ EOF
    block    = name string* ("#" hexID)? "{" (field | block)* "}"
    field    = name "=" expr
    expr     = product (("+" | "-") product)*
    product  = primary (("*" | "/") primary)*
    primary  = number suffix? | string | "true" | "false" | "null"
             | path | "-" primary | "(" expr ")" | "[" args? "]"
             | name "(" args? ")" | "{" (field ("," field)*)? "}"
    args     = expr ("," expr)*
    path     = name ("." name)*

Identifiers use ASCII letters and underscore, then also digits. Numbers are decimals with a required integer part and optional fractional part and optional scientific exponent (for example 1.25e-12). Suffixes are adjacent identifiers. Strings use JSON escaping. Whitespace, // lines and /* comments */ separate tokens. Fields are unique in their block. Separate successive fields with trivia. IDs are unique strings of 1–16 lowercase hexadecimal digits, including any leading zeroes. Repeated block kinds and labels are legal. Division is arithmetic. Exact rational arithmetic is deferred.

## Editing contract

Parse once per snapshot. Select existing fields by handle from that snapshot. Reject stale or duplicate targets, splice in source order and parse the combined candidate. A syntactically valid edit may still fail schema checks. Keep the prior snapshot for rollback and undo. A visual drag of a calculated width needs an explicit choice of driving parameter before any replacement.

## Typed block bindings

A Binding keeps the source document, evaluated dependency graph and typed root together. The schema controls which child kinds appear as typed arrays. A BlockHeader carries the original kind, labels and optional identity. Mixed child order lives in the document tree. Quantity fields keep the dimension and base-unit amount. Binding edits apply to existing scalar literals and revalidate the complete candidate before returning a fresh snapshot. A failed edit leaves the previous snapshot available.

Structural transactions record UTF-8 ranges for labels, block boundaries and identifier tokens in reference expressions. First splice labels, deletions and appended children and parse the result. Pair surviving siblings by source order, skipping removed subtrees and appended children. This yields a simultaneous old-to-new path mapping, including cycles such as swapping two names. Rewrite identifier tokens in surviving expressions only. Reparse if any references changed, then validate the whole candidate. A detached schema default cannot be edited in this transaction.

## Evaluation across snapshots

Each candidate receives its own evaluator. Compare previously successful expressions by fully qualified path, syntax and the unit or function definitions used. Traverse reverse edges from changed, removed and explicitly invalidated keys. Carry successful values and their direct references outside that set to the candidate. A new or invalidated field evaluates on demand, and schema validation resolves all present fields. Errors leave the previous result cache intact. Reference rewrites establish new edges on the next successful evaluation.

The cache applies to expression results. Parsing, schema checks and typed projection still process the complete candidate. Hosts must treat expression trees and values as immutable and explicitly invalidate fields that read external state through unchanged callbacks.

## Before standard library promotion

Exercise real Beartooth assets and Materia BIM documents through their consumers. Measure large-file edit costs. Add formatting and incomplete-buffer recovery, schema migrations, richer typed diagnostics, completions and property inspectors. Keep application-specific syntax extensions outside the base grammar. No domain runtime or native plugin is required by these packages.

## Version and compatibility

This draft is HXON 0.1. Consumers select this experimental revision through their package dependency. There is no mandatory in-band version directive. Domain schemas version their own data independently. A change that alters the parse or evaluation of a valid document requires a new draft and migration notes with before and after examples. Preserve the existing fixtures as compatibility tests. Before a stable release, evaluate grammar changes against Beartooth and Materia consumers.

## Regression baseline

The [independent calculations test](../expression/tests/src/EvaluationTests.hx) exercises 1,000 pairs of input and calculated fields. A single width change must trigger one measurement callback and reuse 1,998 field values. This is a deterministic work count. Record wall time separately with the compiler revision, target and machine when comparing optimizations.
