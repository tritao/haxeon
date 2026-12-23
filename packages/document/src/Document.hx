package std.document;

import std.bytes.Bytes;
import std.document.Parser.ParseFailure;
import std.text.StringBuilder;

internal typedef Patch = {
  final start:Int;
  final end:Int;
  final text:String;
}

/** A parsed source snapshot. Keep the old snapshot to undo a successful edit. */
class Document {
  public final source:String;
  public final roots:Array<Block>;
  final ids:Map<String, Block>;
  final fields:Map<Int, Field>;
  internal function new(source:String, roots:Array<Block>, ids:Map<String, Block>, fields:Map<Int, Field>) {
    this.source = source;
    this.roots = roots;
    this.ids = ids;
    this.fields = fields;
  }
  public static function parse(source:String):Result<Document, Problem> {
    try {
      return Ok(new Parser(source).document());
    } catch (failure:ParseFailure) {
      return Err(failure.problem);
    }
  }
  public function byId(id:String):Null<Block> return ids.get(id);

  /** Exchange two sibling subtrees. Contiguous leading and trailing // comments travel with them. */
  public function swapSiblings(first:Block, second:Block):Result<Document, Problem> {
    return reorderSiblings(first.start < second.start ? [second, first] : [first, second]);
  }

  /** Fill the selected siblings' source slots in the given order, leaving other nodes in place. */
  public function reorderSiblings(order:Array<Block>):Result<Document, Problem> {
    if (order.length < 2) return Ok(this);
    final first = order[0];
    function siblings(nodes:Array<Block>):Bool {
      if (nodes.indexOf(first) >= 0) {
        final members = new Map<Int, Block>();
        for (node in nodes) members.set(node.start, node);
        for (node in order) {
          if (members.get(node.start) != node) return false;
          members.remove(node.start);
        }
        return true;
      }
      for (node in nodes) if (siblings(node.children)) return true;
      return false;
    }
    if (!siblings(roots)) return Err(new Problem(first.start, "Expected distinct current siblings"));
    final bytes = Bytes.ofString(source);
    function span(node:Block) {
      var start = node.start;
      while (start > 0) {
        var i = start;
        while (i > 0 && (bytes.get(i - 1) == 32 || bytes.get(i - 1) == 9)) i--;
        if (i == 0 || bytes.get(i - 1) != 10) break;
        i--;
        while (i > 0 && bytes.get(i - 1) != 10) i--;
        while (bytes.get(i) == 32 || bytes.get(i) == 9) i++;
        if (bytes.get(i) != 47 || bytes.get(i + 1) != 47) break;
        start = i;
      }
      var end = node.end;
      var i = end;
      while (i < bytes.length && (bytes.get(i) == 32 || bytes.get(i) == 9)) i++;
      final sameLine = i < bytes.length && bytes.get(i) != 10 && bytes.get(i) != 13;
      if (i + 1 < bytes.length && bytes.get(i) == 47 && bytes.get(i + 1) == 47) {
        while (i < bytes.length && bytes.get(i) != 10 && bytes.get(i) != 13) i++;
        end = i;
      }
      return {
        start: start,
        end: end,
        text: bytes.getString(start, end - start),
        comment: end != node.end,
        sameLine: sameLine && end == node.end
      };
    }
    final inputs = [for (node in order) span(node)];
    final slots = inputs.copy();
    slots.sort((a, b) -> a.start - b.start);
    final changes:Array<Patch> = [];
    for (i in 0...slots.length) {
      final slot = slots[i];
      if (inputs[i].comment && slot.sameLine)
        return Err(new Problem(slot.start, "A line comment would hide adjacent source"));
      changes.push({start: slot.start, end: slot.end, text: inputs[i].text});
    }
    return splice(changes);
  }

  /** Normalize indentation of blocks and fields without rewriting expressions or comments. */
  public function format():Result<Document, Problem> {
    final bytes = Bytes.ofString(source);
    final patches:Array<Patch> = [];
    for (root in roots) indent(bytes, patches, root, "");
    return splice(patches);
  }

  static function indent(bytes:Bytes, patches:Array<Patch>, node:Block, prefix:String):Void {
    align(bytes, patches, node.start, prefix);
    final nested = prefix + "  ";
    for (field in node.fields) align(bytes, patches, field.keyStart, nested);
    for (child in node.children) indent(bytes, patches, child, nested);
    align(bytes, patches, node.end - 1, prefix);
  }

  static function align(bytes:Bytes, patches:Array<Patch>, at:Int, prefix:String):Void {
    var start = at;
    while (start > 0 && (bytes.get(start - 1) == 32 || bytes.get(start - 1) == 9)) start--;
    if (start > 0 && bytes.get(start - 1) != 10 && bytes.get(start - 1) != 13) return;
    if (bytes.getString(start, at - start) != prefix)
      patches.push({start: start, end: at, text: prefix});
  }

  /** Apply coordinated block edits. The path callback is the same one used for evaluation. */
  public function restructure(changes:Array<StructureEdit>, path:Block->String,
      ?implicit:Block->Array<String>):Result<Document, Problem> {
    if (changes.length == 0) return Ok(this);
    return new StructureTransaction(this).apply(changes, path, implicit);
  }

  /** Set a field on an identified block, optionally replacing a different key.
	    Keep the original spacing and comments between the key and its value. */
  public function setField(block:Block, name:String, text:String, ?replace:String):Result<Document, Problem> {
    if (block.id == null
      || byId(block.id) != block) return Err(new Problem(block.start, "Expected a current block with an ID"));
    if (!Parser.identifier(name)) return Err(new Problem(block.start, "Invalid field name"));
    final field = block.field(replace ?? name);
    if (replace != null && field == null) return Err(new Problem(block.start, "Missing field to replace"));
    if (replace != null && replace != name && block.field(name) != null)
      return Err(new Problem(block.start, "Field already exists"));
    try {
      new Parser(text).replacement();
    } catch (failure:ParseFailure) {
      return Err(failure.problem);
    }
    if (field != null) {
      final changes:Array<Patch> = [{start: field.start, end: field.end, text: text}];
      if (field.name != name)
        changes.push({start: field.keyStart, end: field.keyStart + field.name.byteLength(), text: name});
      return splice(changes);
    }
    final bytes = Bytes.ofString(source);
    final close = block.end - 1;
    var start = close;
    while (start > 0 && (bytes.get(start - 1) == 32 || bytes.get(start - 1) == 9)) start--;
    final assignment = name + " = " + text;
    if (start > 0 && bytes.get(start - 1) == 10) {
      final indent = bytes.getString(start, close - start);
      final newline = start >= 2 && bytes.get(start - 2) == 13 ? "\r\n" : "\n";
      return splice([{start: start, end: start, text: indent + "  " + assignment + newline}]);
    }
    return splice([{start: close, end: close, text: " " + assignment + " "}]);
  }

  /** Remove one assignment while retaining surrounding comments and whitespace. */
  public function removeField(field:Field):Result<Document, Problem> {
    if (fields.get(field.start) != field) return Err(new Problem(field.start, "Stale field"));
    return splice([{start: field.keyStart, end: field.end, text: ""}]);
  }

  /** Replace fields atomically. Handles from another parse are stale. */
  public function edit(changes:Array<{field:Field, text:String}>):Result<Document, Problem> {
    if (changes.length == 0) return Ok(this);
    final patches:Array<Patch> = [];
    for (change in changes) {
      final field = change.field;
      if (fields.get(field.start) != field) return Err(new Problem(field.start, "Stale field"));
      try {
        new Parser(change.text).replacement();
      } catch (failure:ParseFailure) {
        return Err(failure.problem);
      }
      patches.push({start: field.start, end: field.end, text: change.text});
    }
    return splice(patches);
  }

  internal function splice(patches:Array<Patch>):Result<Document, Problem> {
    if (patches.length == 0) return Ok(this);
    final input = Bytes.ofString(source);
    final output = new StringBuilder();
    patches.sort((a, b) -> a.start - b.start);
    var cursor = 0;
    for (patch in patches) {
      if (patch.start < cursor) return Err(new Problem(patch.start, "Overlapping edits"));
      output.append(input.getString(cursor, patch.start - cursor));
      output.append(patch.text);
      cursor = patch.end;
    }
    output.append(input.getString(cursor, input.length - cursor));
    return parse(output.toString());
  }
}
