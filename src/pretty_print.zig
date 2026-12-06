const std = @import("std");
const ast = @import("ast.zig");

/// AST pretty-printer for debugging and visualization
/// Provides multiple output formats: tree view, S-expression, and DOT graph
pub const PrettyPrinter = struct {
    allocator: std.mem.Allocator,
    indent_size: usize,

    pub const Format = enum {
        tree, // Human-readable tree view
        sexpr, // S-expression format
        dot, // Graphviz DOT format
        compact, // Compact single-line format
    };

    pub fn init(allocator: std.mem.Allocator) PrettyPrinter {
        return .{
            .allocator = allocator,
            .indent_size = 2,
        };
    }

    /// Print AST to writer in specified format
    pub fn print(self: *PrettyPrinter, node: *ast.Node, writer: anytype, format: Format) !void {
        switch (format) {
            .tree => try self.printTree(node, writer, 0),
            .sexpr => try self.printSExpr(node, writer),
            .dot => try self.printDot(node, writer),
            .compact => try self.printCompact(node, writer),
        }
    }

    fn writeClassByte(writer: anytype, c: u8) !void {
        switch (c) {
            '\\', ']', '-', '^' => try writer.print("\\{c}", .{c}),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (std.ascii.isPrint(c)) {
                try writer.writeByte(c);
            } else {
                try writer.print("\\x{x:0>2}", .{c});
            },
        }
    }

    fn writeDotEscaped(writer: anytype, text: []const u8) !void {
        for (text) |c| switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            else => if (std.ascii.isPrint(c)) {
                try writer.writeByte(c);
            } else {
                try writer.print("\\\\x{x:0>2}", .{c});
            },
        };
    }

    fn writeFlagDelta(writer: anytype, mod: ast.Node.FlagDelta) !void {
        if (mod.i == true) try writer.writeByte('i');
        if (mod.m == true) try writer.writeByte('m');
        if (mod.s == true) try writer.writeByte('s');
        if (mod.i == false or mod.m == false or mod.s == false) {
            try writer.writeByte('-');
            if (mod.i == false) try writer.writeByte('i');
            if (mod.m == false) try writer.writeByte('m');
            if (mod.s == false) try writer.writeByte('s');
        }
    }

    fn writeUnicodeProp(writer: anytype, up: ast.Node.UnicodeProp) !void {
        try writer.print("\\{c}{{", .{if (up.negated) @as(u8, 'P') else 'p'});
        switch (up.spec) {
            .gc => |p| try writer.writeAll(@tagName(p)),
            .binary => |bp| try writer.writeAll(@tagName(bp)),
            .script => |id| try writer.print("sc=#{d}", .{id}),
            .script_extensions => |id| try writer.print("scx=#{d}", .{id}),
        }
        try writer.writeByte('}');
    }

    fn writeCpEscaped(writer: anytype, cp: u21) !void {
        if (cp < 0x80) {
            try writeClassByte(writer, @intCast(cp));
        } else {
            try writer.print("\\u{{{x}}}", .{cp});
        }
    }

    fn writeClassSetCompact(writer: anytype, set: *const ast.Node.ClassSet) !void {
        try writer.writeByte('[');
        if (set.negated) try writer.writeByte('^');
        const sep: []const u8 = switch (set.op) {
            .union_ => "",
            .intersection => "&&",
            .difference => "--",
        };
        for (set.items, 0..) |it, idx| {
            if (idx > 0 and sep.len > 0) try writer.writeAll(sep);
            switch (it) {
                .range => |r| {
                    try writeCpEscaped(writer, r.lo);
                    if (r.lo != r.hi) {
                        try writer.writeByte('-');
                        try writeCpEscaped(writer, r.hi);
                    }
                },
                .property => |p| try writeUnicodeProp(writer, .{ .spec = p.spec, .negated = p.negated }),
                .nested => |n| try writeClassSetCompact(writer, n),
                .string => |s| {
                    try writer.writeAll("\\q{");
                    for (s) |cp| try writeCpEscaped(writer, cp);
                    try writer.writeByte('}');
                },
            }
        }
        try writer.writeByte(']');
    }

    fn isCompactAtom(node: *const ast.Node) bool {
        return switch (node.node_type) {
            .literal, .any, .char_class, .group, .backref, .unicode_property, .class_set => true,
            else => false,
        };
    }

    fn printCompactQuantTarget(self: *PrettyPrinter, child: *ast.Node, writer: anytype) !void {
        if (isCompactAtom(child)) {
            try self.printCompact(child, writer);
        } else {
            try writer.writeAll("(?:");
            try self.printCompact(child, writer);
            try writer.writeByte(')');
        }
    }

    fn printCompactInConcat(self: *PrettyPrinter, child: *ast.Node, writer: anytype) !void {
        if (child.node_type == .alternation) {
            try writer.writeAll("(?:");
            try self.printCompact(child, writer);
            try writer.writeByte(')');
        } else {
            try self.printCompact(child, writer);
        }
    }

    /// Print as a tree structure
    fn printTree(self: *PrettyPrinter, node: *ast.Node, writer: anytype, depth: usize) !void {
        const indent = self.indent_size * depth;
        try writer.splatByteAll(' ', indent);

        switch (node.node_type) {
            .literal => {
                try writer.print("Literal: '{c}' (0x{x})\n", .{ node.data.literal, node.data.literal });
            },
            .any => {
                try writer.writeAll("Any (.)\n");
            },
            .empty => {
                try writer.writeAll("Empty (ε)\n");
            },
            .anchor => {
                const anchor_str = switch (node.data.anchor) {
                    .start_line => "^ (start of line)",
                    .end_line => "$ (end of line)",
                    .start_text => "\\A (start of text)",
                    .end_text => "\\z (end of text)",
                    .end_text_before_newline => "\\Z (end of text or before final newline)",
                    .word_boundary => "\\b (word boundary)",
                    .non_word_boundary => "\\B (non-word boundary)",
                };
                try writer.print("Anchor: {s}\n", .{anchor_str});
            },
            .char_class => {
                const class = node.data.char_class;
                const negated = if (class.negated) "^" else "";
                try writer.print("CharClass: [{s}", .{negated});

                // Show ranges
                for (class.ranges) |range| {
                    if (range.start == range.end) {
                        try writer.print("{c}", .{range.start});
                    } else {
                        try writer.print("{c}-{c}", .{ range.start, range.end });
                    }
                }
                try writer.writeAll("]\n");
            },
            .concat => {
                try writer.writeAll("Concat\n");
                try self.printTree(node.data.concat.left, writer, depth + 1);
                try self.printTree(node.data.concat.right, writer, depth + 1);
            },
            .alternation => {
                try writer.writeAll("Alternation (|)\n");
                try self.printTree(node.data.alternation.left, writer, depth + 1);
                try self.printTree(node.data.alternation.right, writer, depth + 1);
            },
            .star => {
                const greedy = if (node.data.star.greedy) "" else "? (lazy)";
                try writer.print("Star (*{s})\n", .{greedy});
                try self.printTree(node.data.star.child, writer, depth + 1);
            },
            .plus => {
                const greedy = if (node.data.plus.greedy) "" else "? (lazy)";
                try writer.print("Plus (+{s})\n", .{greedy});
                try self.printTree(node.data.plus.child, writer, depth + 1);
            },
            .optional => {
                const greedy = if (node.data.optional.greedy) "" else "? (lazy)";
                try writer.print("Optional (?{s})\n", .{greedy});
                try self.printTree(node.data.optional.child, writer, depth + 1);
            },
            .repeat => {
                const repeat = node.data.repeat;
                const greedy = if (repeat.greedy) "" else "? (lazy)";
                if (repeat.bounds.max) |max| {
                    try writer.print("Repeat {{{d},{d}}}{s}\n", .{ repeat.bounds.min, max, greedy });
                } else {
                    try writer.print("Repeat {{{d},}}{s}\n", .{ repeat.bounds.min, greedy });
                }
                try self.printTree(repeat.child, writer, depth + 1);
            },
            .group => {
                const group = node.data.group;
                if (group.capture_index) |index| {
                    if (group.name) |name| {
                        try writer.print("Group (#{d} \"{s}\")\n", .{ index, name });
                    } else {
                        try writer.print("Group (#{d})\n", .{index});
                    }
                } else if (group.atomic) {
                    try writer.writeAll("Group (atomic)\n");
                } else if (group.mod) |mod| {
                    try writer.writeAll("Group (flags ");
                    try writeFlagDelta(writer, mod);
                    try writer.writeAll(")\n");
                } else {
                    try writer.writeAll("Group (non-capturing)\n");
                }
                try self.printTree(group.child, writer, depth + 1);
            },
            .lookahead => {
                const positive = if (node.data.lookahead.positive) "positive" else "negative";
                try writer.print("Lookahead ({s})\n", .{positive});
                try self.printTree(node.data.lookahead.child, writer, depth + 1);
            },
            .lookbehind => {
                const positive = if (node.data.lookbehind.positive) "positive" else "negative";
                try writer.print("Lookbehind ({s})\n", .{positive});
                try self.printTree(node.data.lookbehind.child, writer, depth + 1);
            },
            .backref => {
                const backref = node.data.backref;
                if (backref.name) |name| {
                    try writer.print("Backref: \\k<{s}>\n", .{name});
                } else {
                    try writer.print("Backref: \\{d}\n", .{backref.index});
                }
            },
            .unicode_property => {
                const up = node.data.unicode_property;
                try writer.print("UnicodeProperty: \\{c}{{...}}\n", .{if (up.negated) @as(u8, 'P') else 'p'});
            },
            .class_set => {
                try writer.writeAll("ClassSet (/v set notation)\n");
            },
        }
    }

    /// Print as S-expression
    fn printSExpr(self: *PrettyPrinter, node: *ast.Node, writer: anytype) !void {
        switch (node.node_type) {
            .literal => {
                try writer.print("(lit '{c}')", .{node.data.literal});
            },
            .any => {
                try writer.writeAll("(any)");
            },
            .empty => {
                try writer.writeAll("(empty)");
            },
            .anchor => {
                const anchor_str = switch (node.data.anchor) {
                    .start_line => "^",
                    .end_line => "$",
                    .start_text => "\\A",
                    .end_text => "\\z",
                    .end_text_before_newline => "\\Z",
                    .word_boundary => "\\b",
                    .non_word_boundary => "\\B",
                };
                try writer.print("(anchor {s})", .{anchor_str});
            },
            .char_class => {
                try writer.writeAll("(class ");
                const class = node.data.char_class;
                if (class.negated) try writer.writeAll("^ ");
                for (class.ranges) |range| {
                    if (range.start == range.end) {
                        try writer.print("{c} ", .{range.start});
                    } else {
                        try writer.print("{c}-{c} ", .{ range.start, range.end });
                    }
                }
                try writer.writeAll(")");
            },
            .concat => {
                try writer.writeAll("(concat ");
                try self.printSExpr(node.data.concat.left, writer);
                try writer.writeAll(" ");
                try self.printSExpr(node.data.concat.right, writer);
                try writer.writeAll(")");
            },
            .alternation => {
                try writer.writeAll("(or ");
                try self.printSExpr(node.data.alternation.left, writer);
                try writer.writeAll(" ");
                try self.printSExpr(node.data.alternation.right, writer);
                try writer.writeAll(")");
            },
            .star => {
                const op = if (node.data.star.greedy) "star" else "star-lazy";
                try writer.print("({s} ", .{op});
                try self.printSExpr(node.data.star.child, writer);
                try writer.writeAll(")");
            },
            .plus => {
                const op = if (node.data.plus.greedy) "plus" else "plus-lazy";
                try writer.print("({s} ", .{op});
                try self.printSExpr(node.data.plus.child, writer);
                try writer.writeAll(")");
            },
            .optional => {
                const op = if (node.data.optional.greedy) "opt" else "opt-lazy";
                try writer.print("({s} ", .{op});
                try self.printSExpr(node.data.optional.child, writer);
                try writer.writeAll(")");
            },
            .repeat => {
                const repeat = node.data.repeat;
                const op = if (repeat.greedy) "repeat" else "repeat-lazy";
                if (repeat.bounds.max) |max| {
                    try writer.print("({s} {d} {d} ", .{ op, repeat.bounds.min, max });
                } else {
                    try writer.print("({s} {d} inf ", .{ op, repeat.bounds.min });
                }
                try self.printSExpr(repeat.child, writer);
                try writer.writeAll(")");
            },
            .group => {
                const group = node.data.group;
                if (group.capture_index) |index| {
                    if (group.name) |name| {
                        try writer.print("(group {d} \"{s}\" ", .{ index, name });
                    } else {
                        try writer.print("(group {d} ", .{index});
                    }
                } else if (group.atomic) {
                    try writer.writeAll("(group atomic ");
                } else if (group.mod) |mod| {
                    try writer.writeAll("(group flags:");
                    try writeFlagDelta(writer, mod);
                    try writer.writeByte(' ');
                } else {
                    try writer.writeAll("(group non-cap ");
                }
                try self.printSExpr(group.child, writer);
                try writer.writeAll(")");
            },
            .lookahead => {
                const op = if (node.data.lookahead.positive) "lookahead" else "neg-lookahead";
                try writer.print("({s} ", .{op});
                try self.printSExpr(node.data.lookahead.child, writer);
                try writer.writeAll(")");
            },
            .lookbehind => {
                const op = if (node.data.lookbehind.positive) "lookbehind" else "neg-lookbehind";
                try writer.print("({s} ", .{op});
                try self.printSExpr(node.data.lookbehind.child, writer);
                try writer.writeAll(")");
            },
            .backref => {
                if (node.data.backref.name) |name| {
                    try writer.print("(backref \"{s}\")", .{name});
                } else {
                    try writer.print("(backref {d})", .{node.data.backref.index});
                }
            },
            .unicode_property => {
                const up = node.data.unicode_property;
                try writer.print("(uprop \\{c})", .{if (up.negated) @as(u8, 'P') else 'p'});
            },
            .class_set => try writer.writeAll("(class-set)"),
        }
    }

    /// Print as Graphviz DOT format for visualization
    fn printDot(self: *PrettyPrinter, node: *ast.Node, writer: anytype) !void {
        try writer.writeAll("digraph AST {\n");
        try writer.writeAll("  node [shape=box, style=rounded];\n");
        try writer.writeAll("  edge [arrowhead=vee];\n\n");

        var node_id: usize = 0;
        try self.printDotNode(node, writer, &node_id, null);

        try writer.writeAll("}\n");
    }

    fn printDotNode(self: *PrettyPrinter, node: *ast.Node, writer: anytype, node_id: *usize, parent_id: ?usize) !void {
        const current_id = node_id.*;
        node_id.* += 1;

        // Node label
        try writer.print("  n{d} [label=\"", .{current_id});

        switch (node.node_type) {
            .literal => {
                try writer.writeAll("Lit: '");
                try writeDotEscaped(writer, &[_]u8{node.data.literal});
                try writer.writeByte('\'');
            },
            .any => try writer.writeAll("Any"),
            .empty => try writer.writeAll("ε"),
            .anchor => {
                const anchor_str = switch (node.data.anchor) {
                    .start_line => "^",
                    .end_line => "$",
                    .start_text => "\\\\A",
                    .end_text => "\\\\z",
                    .end_text_before_newline => "\\\\Z",
                    .word_boundary => "\\\\b",
                    .non_word_boundary => "\\\\B",
                };
                try writer.print("Anchor\\n{s}", .{anchor_str});
            },
            .char_class => try writer.writeAll("CharClass"),
            .concat => try writer.writeAll("Concat"),
            .alternation => try writer.writeAll("Alt (|)"),
            .star => {
                const lazy = if (node.data.star.greedy) "" else "?";
                try writer.print("Star (*{s})", .{lazy});
            },
            .plus => {
                const lazy = if (node.data.plus.greedy) "" else "?";
                try writer.print("Plus (+{s})", .{lazy});
            },
            .optional => {
                const lazy = if (node.data.optional.greedy) "" else "?";
                try writer.print("Opt (?{s})", .{lazy});
            },
            .repeat => {
                const repeat = node.data.repeat;
                const lazy = if (repeat.greedy) "" else "?";
                if (repeat.bounds.max) |max| {
                    try writer.print("Repeat\\n{{{d},{d}}}{s}", .{ repeat.bounds.min, max, lazy });
                } else {
                    try writer.print("Repeat\\n{{{d},}}{s}", .{ repeat.bounds.min, lazy });
                }
            },
            .group => {
                const group = node.data.group;
                if (group.capture_index) |index| {
                    if (group.name) |name| {
                        try writer.print("Group\\n#{d} ", .{index});
                        try writeDotEscaped(writer, name);
                    } else {
                        try writer.print("Group\\n#{d}", .{index});
                    }
                } else if (group.atomic) {
                    try writer.writeAll("Group\\n(atomic)");
                } else if (group.mod) |mod| {
                    try writer.writeAll("Group\\n(?");
                    try writeFlagDelta(writer, mod);
                    try writer.writeAll(":)");
                } else {
                    try writer.writeAll("Group\\n(non-cap)");
                }
            },
            .lookahead => {
                const sign = if (node.data.lookahead.positive) "=" else "!";
                try writer.print("Lookahead\\n(?{s})", .{sign});
            },
            .lookbehind => {
                const sign = if (node.data.lookbehind.positive) "=" else "!";
                try writer.print("Lookbehind\\n(?<{s})", .{sign});
            },
            .backref => {
                if (node.data.backref.name) |name| {
                    try writer.writeAll("Backref\\n\\\\k<");
                    try writeDotEscaped(writer, name);
                    try writer.writeByte('>');
                } else {
                    try writer.print("Backref\\n\\\\{d}", .{node.data.backref.index});
                }
            },
            .unicode_property => try writer.writeAll("UnicodeProp"),
            .class_set => try writer.writeAll("ClassSet"),
        }

        try writer.writeAll("\"];\n");

        // Edge from parent
        if (parent_id) |pid| {
            try writer.print("  n{d} -> n{d};\n", .{ pid, current_id });
        }

        // Recurse to children
        switch (node.node_type) {
            .concat => {
                try self.printDotNode(node.data.concat.left, writer, node_id, current_id);
                try self.printDotNode(node.data.concat.right, writer, node_id, current_id);
            },
            .alternation => {
                try self.printDotNode(node.data.alternation.left, writer, node_id, current_id);
                try self.printDotNode(node.data.alternation.right, writer, node_id, current_id);
            },
            .star => try self.printDotNode(node.data.star.child, writer, node_id, current_id),
            .plus => try self.printDotNode(node.data.plus.child, writer, node_id, current_id),
            .optional => try self.printDotNode(node.data.optional.child, writer, node_id, current_id),
            .repeat => try self.printDotNode(node.data.repeat.child, writer, node_id, current_id),
            .group => try self.printDotNode(node.data.group.child, writer, node_id, current_id),
            .lookahead => try self.printDotNode(node.data.lookahead.child, writer, node_id, current_id),
            .lookbehind => try self.printDotNode(node.data.lookbehind.child, writer, node_id, current_id),
            else => {},
        }
    }

    /// Print in compact single-line format (reconstructs regex)
    fn printCompact(self: *PrettyPrinter, node: *ast.Node, writer: anytype) anyerror!void {
        switch (node.node_type) {
            .literal => {
                const c = node.data.literal;
                if (isSpecialChar(c)) {
                    try writer.print("\\{c}", .{c});
                } else if (c == '\n') {
                    try writer.writeAll("\\n");
                } else if (c == '\r') {
                    try writer.writeAll("\\r");
                } else if (c == '\t') {
                    try writer.writeAll("\\t");
                } else if (std.ascii.isPrint(c)) {
                    try writer.writeByte(c);
                } else {
                    try writer.print("\\x{x:0>2}", .{c});
                }
            },
            .any => try writer.writeAll("."),
            .empty => {},
            .anchor => {
                const anchor_str = switch (node.data.anchor) {
                    .start_line => "^",
                    .end_line => "$",
                    .start_text => "\\A",
                    .end_text => "\\z",
                    .end_text_before_newline => "\\Z",
                    .word_boundary => "\\b",
                    .non_word_boundary => "\\B",
                };
                try writer.writeAll(anchor_str);
            },
            .char_class => {
                const class = node.data.char_class;
                try writer.writeAll("[");
                if (class.negated) try writer.writeAll("^");
                for (class.ranges) |range| {
                    if (range.start == range.end) {
                        try writeClassByte(writer, range.start);
                    } else {
                        try writeClassByte(writer, range.start);
                        try writer.writeByte('-');
                        try writeClassByte(writer, range.end);
                    }
                }
                try writer.writeAll("]");
            },
            .concat => {
                try self.printCompactInConcat(node.data.concat.left, writer);
                try self.printCompactInConcat(node.data.concat.right, writer);
            },
            .alternation => {
                try self.printCompact(node.data.alternation.left, writer);
                try writer.writeAll("|");
                try self.printCompact(node.data.alternation.right, writer);
            },
            .star => {
                try self.printCompactQuantTarget(node.data.star.child, writer);
                try writer.writeAll("*");
                if (!node.data.star.greedy) try writer.writeAll("?");
            },
            .plus => {
                try self.printCompactQuantTarget(node.data.plus.child, writer);
                try writer.writeAll("+");
                if (!node.data.plus.greedy) try writer.writeAll("?");
            },
            .optional => {
                try self.printCompactQuantTarget(node.data.optional.child, writer);
                try writer.writeAll("?");
                if (!node.data.optional.greedy) try writer.writeAll("?");
            },
            .repeat => {
                const repeat = node.data.repeat;
                try self.printCompactQuantTarget(repeat.child, writer);
                if (repeat.bounds.max) |max| {
                    if (repeat.bounds.min == max) {
                        try writer.print("{{{d}}}", .{repeat.bounds.min});
                    } else {
                        try writer.print("{{{d},{d}}}", .{ repeat.bounds.min, max });
                    }
                } else {
                    try writer.print("{{{d},}}", .{repeat.bounds.min});
                }
                if (!repeat.greedy) try writer.writeAll("?");
            },
            .group => {
                const group = node.data.group;
                if (group.capture_index) |_| {
                    if (group.name) |name| {
                        try writer.print("(?<{s}>", .{name});
                    } else {
                        try writer.writeAll("(");
                    }
                } else if (group.atomic) {
                    try writer.writeAll("(?>");
                } else if (group.mod) |mod| {
                    try writer.writeAll("(?");
                    try writeFlagDelta(writer, mod);
                    try writer.writeByte(':');
                } else {
                    try writer.writeAll("(?:");
                }
                try self.printCompact(group.child, writer);
                try writer.writeAll(")");
            },
            .lookahead => {
                if (node.data.lookahead.positive) {
                    try writer.writeAll("(?=");
                } else {
                    try writer.writeAll("(?!");
                }
                try self.printCompact(node.data.lookahead.child, writer);
                try writer.writeAll(")");
            },
            .lookbehind => {
                if (node.data.lookbehind.positive) {
                    try writer.writeAll("(?<=");
                } else {
                    try writer.writeAll("(?<!");
                }
                try self.printCompact(node.data.lookbehind.child, writer);
                try writer.writeAll(")");
            },
            .backref => {
                if (node.data.backref.name) |name| {
                    try writer.print("\\k<{s}>", .{name});
                } else {
                    try writer.print("\\{d}", .{node.data.backref.index});
                }
            },
            .unicode_property => try writeUnicodeProp(writer, node.data.unicode_property),
            .class_set => try writeClassSetCompact(writer, node.data.class_set),
        }
    }

    fn isSpecialChar(c: u8) bool {
        return switch (c) {
            '.', '*', '+', '?', '|', '(', ')', '[', ']', '{', '}', '^', '$', '\\' => true,
            else => false,
        };
    }
};

/// AST statistics for analysis
pub const ASTStats = struct {
    node_count: usize = 0,
    max_depth: usize = 0,
    literal_count: usize = 0,
    quantifier_count: usize = 0,
    group_count: usize = 0,
    alternation_count: usize = 0,
    backref_count: usize = 0,
    assertion_count: usize = 0,

    pub fn compute(node: *ast.Node) ASTStats {
        var stats = ASTStats{};
        computeRecursive(node, &stats, 0);
        return stats;
    }

    fn computeRecursive(node: *ast.Node, stats: *ASTStats, depth: usize) void {
        stats.node_count += 1;
        stats.max_depth = @max(stats.max_depth, depth);

        switch (node.node_type) {
            .literal => stats.literal_count += 1,
            .star, .plus, .optional, .repeat => stats.quantifier_count += 1,
            .group => stats.group_count += 1,
            .alternation => stats.alternation_count += 1,
            .backref => stats.backref_count += 1,
            .lookahead, .lookbehind => stats.assertion_count += 1,
            else => {},
        }

        // Recurse
        switch (node.node_type) {
            .concat => {
                computeRecursive(node.data.concat.left, stats, depth + 1);
                computeRecursive(node.data.concat.right, stats, depth + 1);
            },
            .alternation => {
                computeRecursive(node.data.alternation.left, stats, depth + 1);
                computeRecursive(node.data.alternation.right, stats, depth + 1);
            },
            .star => computeRecursive(node.data.star.child, stats, depth + 1),
            .plus => computeRecursive(node.data.plus.child, stats, depth + 1),
            .optional => computeRecursive(node.data.optional.child, stats, depth + 1),
            .repeat => computeRecursive(node.data.repeat.child, stats, depth + 1),
            .group => computeRecursive(node.data.group.child, stats, depth + 1),
            .lookahead => computeRecursive(node.data.lookahead.child, stats, depth + 1),
            .lookbehind => computeRecursive(node.data.lookbehind.child, stats, depth + 1),
            else => {},
        }
    }

    pub fn print(self: ASTStats, writer: anytype) !void {
        try writer.writeAll("AST Statistics:\n");
        try writer.print("  Total nodes: {d}\n", .{self.node_count});
        try writer.print("  Max depth: {d}\n", .{self.max_depth});
        try writer.print("  Literals: {d}\n", .{self.literal_count});
        try writer.print("  Quantifiers: {d}\n", .{self.quantifier_count});
        try writer.print("  Groups: {d}\n", .{self.group_count});
        try writer.print("  Alternations: {d}\n", .{self.alternation_count});
        try writer.print("  Backreferences: {d}\n", .{self.backref_count});
        try writer.print("  Assertions: {d}\n", .{self.assertion_count});
    }
};

test "pretty print: tree format" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "a+b");
    var tree = try p.parse();
    defer tree.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var printer = PrettyPrinter.init(allocator);
    try printer.print(tree.root, &aw.writer, .tree);

    try std.testing.expect(aw.writer.end > 0);
}

test "pretty print: sexpr format" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "a|b");
    var tree = try p.parse();
    defer tree.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var printer = PrettyPrinter.init(allocator);
    try printer.print(tree.root, &aw.writer, .sexpr);

    try std.testing.expect(aw.writer.end > 0);
}

test "pretty print: compact format" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "a+b*");
    var tree = try p.parse();
    defer tree.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var printer = PrettyPrinter.init(allocator);
    try printer.print(tree.root, &aw.writer, .compact);

    try std.testing.expect(aw.writer.end > 0);
}

test "AST stats" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "(a+|b)*c");
    var tree = try p.parse();
    defer tree.deinit();

    const stats = ASTStats.compute(tree.root);

    try std.testing.expect(stats.node_count > 0);
    try std.testing.expect(stats.quantifier_count >= 2); // + and *
    try std.testing.expect(stats.alternation_count >= 1); // |
}

test "pretty print: compact preserves named/atomic/flag groups, named backrefs, and escaping" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "(?<w>a+)(?>b)(?i:c)\\k<w>[\\]\\-]");
    var tree = try p.parse();
    defer tree.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var printer = PrettyPrinter.init(allocator);
    try printer.print(tree.root, &aw.writer, .compact);

    const compact = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, compact, "(?<w>a+)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "(?>b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "(?i:c)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "\\k<w>") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "[\\]\\-]") != null);
}
