const std = @import("std");
const ast = @import("ast.zig");

/// AST optimization pass
/// Performs semantics-preserving transformations to simplify and optimize the AST.
pub const ASTOptimizer = struct {
    allocator: std.mem.Allocator,
    optimization_count: usize,

    pub fn init(allocator: std.mem.Allocator) ASTOptimizer {
        return .{
            .allocator = allocator,
            .optimization_count = 0,
        };
    }

    /// Optimize an AST tree in place. Returns the number of optimizations performed.
    pub fn optimize(self: *ASTOptimizer, tree: *ast.AST) !usize {
        self.optimization_count = 0;

        var changed = true;
        var iterations: usize = 0;
        const max_iterations = 100;

        while (changed and iterations < max_iterations) {
            changed = false;
            iterations += 1;

            if (try self.constantFold(&tree.root)) changed = true;
            if (try self.removeRedundant(&tree.root)) changed = true;
            if (try self.simplifyQuantifiers(&tree.root)) changed = true;
            if (try self.eliminateDeadCode(&tree.root)) changed = true;
        }

        return self.optimization_count;
    }

    /// Conservative check: does `node` contain any capturing group?
    /// Used to guard quantifier-collapsing rewrites that could alter capture semantics.
    fn containsCapture(node: *const ast.Node) bool {
        var cur: *const ast.Node = node;
        while (true) switch (cur.node_type) {
            .concat => {
                if (containsCapture(cur.data.concat.left)) return true;
                cur = cur.data.concat.right;
            },
            .alternation => {
                if (containsCapture(cur.data.alternation.right)) return true;
                cur = cur.data.alternation.left;
            },
            .group => {
                if (cur.data.group.capture_index != null) return true;
                cur = cur.data.group.child;
            },
            .star => cur = cur.data.star.child,
            .plus => cur = cur.data.plus.child,
            .optional => cur = cur.data.optional.child,
            .repeat => cur = cur.data.repeat.child,
            .lookahead => cur = cur.data.lookahead.child,
            .lookbehind => cur = cur.data.lookbehind.child,
            else => return false,
        };
    }

    /// Constant folding: evaluate constant expressions without leaking replaced subtrees.
    fn constantFold(self: *ASTOptimizer, node: **ast.Node) !bool {
        var changed = false;

        switch (node.*.node_type) {
            .concat => {
                if (try self.constantFold(&node.*.data.concat.left)) changed = true;
                if (try self.constantFold(&node.*.data.concat.right)) changed = true;

                // Fold concat(empty, x) -> x
                if (node.*.data.concat.left.node_type == .empty) {
                    const left_to_free = node.*.data.concat.left;
                    const right = node.*.data.concat.right;
                    node.*.* = right.*;
                    self.allocator.destroy(left_to_free);
                    self.allocator.destroy(right);
                    self.optimization_count += 1;
                    changed = true;
                }
                // Fold concat(x, empty) -> x
                else if (node.*.data.concat.right.node_type == .empty) {
                    const right_to_free = node.*.data.concat.right;
                    const left = node.*.data.concat.left;
                    node.*.* = left.*;
                    self.allocator.destroy(right_to_free);
                    self.allocator.destroy(left);
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .alternation => {
                if (try self.constantFold(&node.*.data.alternation.left)) changed = true;
                if (try self.constantFold(&node.*.data.alternation.right)) changed = true;

                // Fold alt(x, x) -> x (if both branches are identical literals)
                const left = node.*.data.alternation.left;
                const right = node.*.data.alternation.right;
                if (left.node_type == .literal and right.node_type == .literal and
                    left.data.literal == right.data.literal)
                {
                    node.*.* = left.*;
                    self.allocator.destroy(left);
                    self.allocator.destroy(right);
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .star => {
                if (try self.constantFold(&node.*.data.star.child)) changed = true;

                // Fold star(empty) -> empty
                if (node.*.data.star.child.node_type == .empty) {
                    const child = node.*.data.star.child;
                    const span = node.*.span;
                    child.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .empty,
                        .data = .{ .empty = {} },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
                // Fold star(star(x)) -> star(x) when greediness agrees and no captures exist
                else if (node.*.data.star.child.node_type == .star and
                    node.*.data.star.greedy == node.*.data.star.child.data.star.greedy and
                    !containsCapture(node.*.data.star.child))
                {
                    const child = node.*.data.star.child;
                    node.*.* = child.*;
                    self.allocator.destroy(child);
                    self.optimization_count += 1;
                    changed = true;
                }
                // Fold star(non-capturing plain group(star(x))) -> group(star(x)) when sound
                else if (node.*.data.star.child.node_type == .group) {
                    const g = node.*.data.star.child.data.group;
                    if (!g.atomic and g.mod == null and g.capture_index == null and
                        g.child.node_type == .star and
                        g.child.data.star.greedy == node.*.data.star.greedy and
                        !containsCapture(g.child))
                    {
                        const child = node.*.data.star.child;
                        node.*.* = child.*;
                        self.allocator.destroy(child);
                        self.optimization_count += 1;
                        changed = true;
                    }
                }
            },
            .plus => {
                if (try self.constantFold(&node.*.data.plus.child)) changed = true;

                // Fold plus(empty) -> empty
                if (node.*.data.plus.child.node_type == .empty) {
                    const child = node.*.data.plus.child;
                    const span = node.*.span;
                    child.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .empty,
                        .data = .{ .empty = {} },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .optional => {
                if (try self.constantFold(&node.*.data.optional.child)) changed = true;

                // Fold optional(empty) -> empty
                if (node.*.data.optional.child.node_type == .empty) {
                    const child = node.*.data.optional.child;
                    const span = node.*.span;
                    child.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .empty,
                        .data = .{ .empty = {} },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .repeat => {
                if (try self.constantFold(&node.*.data.repeat.child)) changed = true;

                const repeat = node.*.data.repeat;
                // Fold repeat{0,0}(x) -> empty (only when x has no captures, freeing x)
                if (repeat.bounds.min == 0 and repeat.bounds.max != null and repeat.bounds.max.? == 0 and
                    !containsCapture(repeat.child))
                {
                    const span = node.*.span;
                    repeat.child.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .empty,
                        .data = .{ .empty = {} },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
                // Fold repeat{1,1}(x) -> x
                else if (repeat.bounds.min == 1 and repeat.bounds.max != null and repeat.bounds.max.? == 1) {
                    const child = repeat.child;
                    node.*.* = child.*;
                    self.allocator.destroy(child);
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .group => {
                if (try self.constantFold(&node.*.data.group.child)) changed = true;
            },
            .lookahead => {
                if (try self.constantFold(&node.*.data.lookahead.child)) changed = true;
            },
            .lookbehind => {
                if (try self.constantFold(&node.*.data.lookbehind.child)) changed = true;
            },
            else => {},
        }

        return changed;
    }

    /// Remove redundant nested quantifiers when greediness matches and no captures are affected.
    fn removeRedundant(self: *ASTOptimizer, node: **ast.Node) !bool {
        var changed = false;

        switch (node.*.node_type) {
            .concat => {
                if (try self.removeRedundant(&node.*.data.concat.left)) changed = true;
                if (try self.removeRedundant(&node.*.data.concat.right)) changed = true;
            },
            .alternation => {
                if (try self.removeRedundant(&node.*.data.alternation.left)) changed = true;
                if (try self.removeRedundant(&node.*.data.alternation.right)) changed = true;
            },
            .star => {
                if (try self.removeRedundant(&node.*.data.star.child)) changed = true;

                if (node.*.data.star.child.node_type == .star and
                    node.*.data.star.greedy == node.*.data.star.child.data.star.greedy and
                    !containsCapture(node.*.data.star.child))
                {
                    const inner_node = node.*.data.star.child;
                    node.*.data.star.child = inner_node.data.star.child;
                    self.allocator.destroy(inner_node);
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .plus => {
                if (try self.removeRedundant(&node.*.data.plus.child)) changed = true;
            },
            .optional => {
                if (try self.removeRedundant(&node.*.data.optional.child)) changed = true;

                if (node.*.data.optional.child.node_type == .optional and
                    node.*.data.optional.greedy == node.*.data.optional.child.data.optional.greedy and
                    !containsCapture(node.*.data.optional.child))
                {
                    const inner_node = node.*.data.optional.child;
                    node.*.data.optional.child = inner_node.data.optional.child;
                    self.allocator.destroy(inner_node);
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .repeat => {
                if (try self.removeRedundant(&node.*.data.repeat.child)) changed = true;
            },
            .group => {
                if (try self.removeRedundant(&node.*.data.group.child)) changed = true;
            },
            .lookahead => {
                if (try self.removeRedundant(&node.*.data.lookahead.child)) changed = true;
            },
            .lookbehind => {
                if (try self.removeRedundant(&node.*.data.lookbehind.child)) changed = true;
            },
            else => {},
        }

        return changed;
    }

    /// Simplify quantifiers while preserving greediness and capture semantics.
    fn simplifyQuantifiers(self: *ASTOptimizer, node: **ast.Node) !bool {
        var changed = false;

        switch (node.*.node_type) {
            .concat => {
                if (try self.simplifyQuantifiers(&node.*.data.concat.left)) changed = true;
                if (try self.simplifyQuantifiers(&node.*.data.concat.right)) changed = true;
            },
            .alternation => {
                if (try self.simplifyQuantifiers(&node.*.data.alternation.left)) changed = true;
                if (try self.simplifyQuantifiers(&node.*.data.alternation.right)) changed = true;
            },
            .star => {
                if (try self.simplifyQuantifiers(&node.*.data.star.child)) changed = true;
            },
            .plus => {
                if (try self.simplifyQuantifiers(&node.*.data.plus.child)) changed = true;

                // Convert (a?)+ -> a* only when both quantifiers agree on greediness and have no captures.
                if (node.*.data.plus.child.node_type == .optional and
                    node.*.data.plus.greedy == node.*.data.plus.child.data.optional.greedy and
                    !containsCapture(node.*.data.plus.child))
                {
                    const optional_child = node.*.data.plus.child;
                    const child = optional_child.data.optional.child;
                    const greedy = node.*.data.plus.greedy;
                    const span = node.*.span;
                    self.allocator.destroy(optional_child);
                    node.*.* = .{
                        .node_type = .star,
                        .data = .{ .star = .{ .child = child, .greedy = greedy } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .optional => {
                if (try self.simplifyQuantifiers(&node.*.data.optional.child)) changed = true;
            },
            .repeat => {
                if (try self.simplifyQuantifiers(&node.*.data.repeat.child)) changed = true;

                const repeat = node.*.data.repeat;
                if (repeat.bounds.min == 0 and repeat.bounds.max != null and repeat.bounds.max.? == 1) {
                    const span = node.*.span;
                    node.*.* = .{
                        .node_type = .optional,
                        .data = .{ .optional = .{ .child = repeat.child, .greedy = repeat.greedy } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                } else if (repeat.bounds.min == 0 and repeat.bounds.max == null) {
                    const span = node.*.span;
                    node.*.* = .{
                        .node_type = .star,
                        .data = .{ .star = .{ .child = repeat.child, .greedy = repeat.greedy } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                } else if (repeat.bounds.min == 1 and repeat.bounds.max == null) {
                    const span = node.*.span;
                    node.*.* = .{
                        .node_type = .plus,
                        .data = .{ .plus = .{ .child = repeat.child, .greedy = repeat.greedy } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .group => {
                if (try self.simplifyQuantifiers(&node.*.data.group.child)) changed = true;
            },
            .lookahead => {
                if (try self.simplifyQuantifiers(&node.*.data.lookahead.child)) changed = true;
            },
            .lookbehind => {
                if (try self.simplifyQuantifiers(&node.*.data.lookbehind.child)) changed = true;
            },
            else => {},
        }

        return changed;
    }

    /// Simplify alternations with empty branches into equivalent optional nodes.
    fn eliminateDeadCode(self: *ASTOptimizer, node: **ast.Node) !bool {
        var changed = false;

        switch (node.*.node_type) {
            .concat => {
                if (try self.eliminateDeadCode(&node.*.data.concat.left)) changed = true;
                if (try self.eliminateDeadCode(&node.*.data.concat.right)) changed = true;
            },
            .alternation => {
                if (try self.eliminateDeadCode(&node.*.data.alternation.left)) changed = true;
                if (try self.eliminateDeadCode(&node.*.data.alternation.right)) changed = true;

                const left = node.*.data.alternation.left;
                const right = node.*.data.alternation.right;
                const span = node.*.span;
                if (left.node_type == .empty and right.node_type == .empty) {
                    left.destroy(self.allocator);
                    right.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .empty,
                        .data = .{ .empty = {} },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                } else if (right.node_type == .empty) {
                    // (a|) -> a? (greedy: prefers matching `a`, then empty)
                    right.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .optional,
                        .data = .{ .optional = .{ .child = left, .greedy = true } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                } else if (left.node_type == .empty) {
                    // (|a) -> a?? (lazy: prefers empty first, then `a`)
                    left.destroy(self.allocator);
                    node.*.* = .{
                        .node_type = .optional,
                        .data = .{ .optional = .{ .child = right, .greedy = false } },
                        .span = span,
                    };
                    self.optimization_count += 1;
                    changed = true;
                }
            },
            .star => {
                if (try self.eliminateDeadCode(&node.*.data.star.child)) changed = true;
            },
            .plus => {
                if (try self.eliminateDeadCode(&node.*.data.plus.child)) changed = true;
            },
            .optional => {
                if (try self.eliminateDeadCode(&node.*.data.optional.child)) changed = true;
            },
            .repeat => {
                if (try self.eliminateDeadCode(&node.*.data.repeat.child)) changed = true;
            },
            .group => {
                if (try self.eliminateDeadCode(&node.*.data.group.child)) changed = true;
            },
            .lookahead => {
                if (try self.eliminateDeadCode(&node.*.data.lookahead.child)) changed = true;
            },
            .lookbehind => {
                if (try self.eliminateDeadCode(&node.*.data.lookbehind.child)) changed = true;
            },
            else => {},
        }

        return changed;
    }
};

test "ast optimizer: constant folding and leak-free rewrites" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    {
        var p = try parser.Parser.init(allocator, "a{1,1}");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        const count = try optimizer.optimize(&tree);
        try std.testing.expect(count > 0);
        try std.testing.expectEqual(ast.NodeType.literal, tree.root.node_type);
    }

    // repeat{0,0}(abc) folds to empty without leaking `abc`.
    {
        var p = try parser.Parser.init(allocator, "(?:abc){0,0}");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        const count = try optimizer.optimize(&tree);
        try std.testing.expect(count > 0);
        try std.testing.expectEqual(ast.NodeType.empty, tree.root.node_type);
    }
}

test "ast optimizer: simplify quantifiers" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    var p = try parser.Parser.init(allocator, "a{0,1}");
    var tree = try p.parse();
    defer tree.deinit();

    var optimizer = ASTOptimizer.init(allocator);
    const count = try optimizer.optimize(&tree);

    try std.testing.expect(count > 0);
    try std.testing.expectEqual(ast.NodeType.optional, tree.root.node_type);
}

test "ast optimizer: remove redundant preserves captures and greediness" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    // Non-capturing (?:a*)* collapses to a* without leaking.
    {
        var p = try parser.Parser.init(allocator, "(?:a*)*");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        const count = try optimizer.optimize(&tree);
        try std.testing.expect(count > 0);
    }

    // Capturing (a*)* must NOT drop the outer star (preserves capture semantics).
    {
        var p = try parser.Parser.init(allocator, "(a*)*");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        _ = try optimizer.optimize(&tree);
        try std.testing.expectEqual(ast.NodeType.star, tree.root.node_type);
        try std.testing.expectEqual(ast.NodeType.group, tree.root.data.star.child.node_type);
    }
}

test "ast optimizer: empty alternations become optional preserving empty match" {
    const allocator = std.testing.allocator;
    const parser = @import("parser.zig");

    // `a|` -> greedy `a?`
    {
        var p = try parser.Parser.init(allocator, "a|");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        const count = try optimizer.optimize(&tree);
        try std.testing.expect(count > 0);
        try std.testing.expectEqual(ast.NodeType.optional, tree.root.node_type);
        try std.testing.expect(tree.root.data.optional.greedy);
    }

    // `|a` -> lazy `a??`
    {
        var p = try parser.Parser.init(allocator, "|a");
        var tree = try p.parse();
        defer tree.deinit();

        var optimizer = ASTOptimizer.init(allocator);
        const count = try optimizer.optimize(&tree);
        try std.testing.expect(count > 0);
        try std.testing.expectEqual(ast.NodeType.optional, tree.root.node_type);
        try std.testing.expect(!tree.root.data.optional.greedy);
    }
}
