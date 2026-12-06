const std = @import("std");
const compiler = @import("compiler.zig");

/// NFA Optimization pass
/// Optimizes NFA by removing redundant epsilon transitions, merging equivalent states,
/// and deduplicating state transitions while preserving state IDs, captures, and priority order.
pub const NFAOptimizer = struct {
    allocator: std.mem.Allocator,
    nfa: *compiler.NFA,

    pub fn init(allocator: std.mem.Allocator, nfa: *compiler.NFA) NFAOptimizer {
        return .{
            .allocator = allocator,
            .nfa = nfa,
        };
    }

    /// Run all optimization passes
    pub fn optimize(self: *NFAOptimizer) !usize {
        var total_optimizations: usize = 0;

        total_optimizations += try self.removeRedundantEpsilons();
        total_optimizations += try self.mergeEquivalentStates();
        total_optimizations += try self.optimizeTransitions();

        return total_optimizations;
    }

    /// Remove redundant epsilon transitions.
    /// An epsilon transition with no capture/loop side effects is redundant if
    /// its target is already reachable through another pure-epsilon path whose
    /// intermediate states have no capture or loop markers.
    fn removeRedundantEpsilons(self: *NFAOptimizer) !usize {
        var removed_count: usize = 0;
        var closure_without = std.AutoHashMap(compiler.StateId, void).init(self.allocator);
        defer closure_without.deinit();

        for (self.nfa.states.items) |*state| {
            var i: usize = 0;
            while (i < state.transitions.items.len) {
                const transition = state.transitions.items[i];

                if (transition.transition_type == .epsilon and
                    transition.clear_captures.len == 0 and
                    transition.enters_loop == null)
                {
                    closure_without.clearRetainingCapacity();
                    for (state.transitions.items, 0..) |other_trans, j| {
                        if (i != j and other_trans.transition_type == .epsilon and
                            other_trans.clear_captures.len == 0 and
                            other_trans.enters_loop == null)
                        {
                            try self.buildPureEpsilonClosure(other_trans.to, &closure_without);
                        }
                    }

                    if (closure_without.contains(transition.to)) {
                        var removed = state.transitions.orderedRemove(i);
                        removed.deinit(self.nfa.allocator);
                        removed_count += 1;
                        continue;
                    }
                }

                i += 1;
            }
        }

        return removed_count;
    }

    /// Collect states reachable from `state_id` via pure epsilon edges (no
    /// capture or loop side effects on edges or intermediate states).
    fn buildPureEpsilonClosure(self: *NFAOptimizer, state_id: compiler.StateId, closure: *std.AutoHashMap(compiler.StateId, void)) !void {
        if (closure.contains(state_id)) return;
        try closure.put(state_id, {});

        const state = self.nfa.getState(state_id);
        if (state.capture_start != null or state.capture_end != null or state.loop_exit != null) return;
        for (state.transitions.items) |transition| {
            if (transition.transition_type == .epsilon and
                transition.clear_captures.len == 0 and
                transition.enters_loop == null)
            {
                try self.buildPureEpsilonClosure(transition.to, closure);
            }
        }
    }

    /// Merge equivalent states, compacting state IDs and remapping all
    /// transition targets, `start_state`, and `accept_states`.
    fn mergeEquivalentStates(self: *NFAOptimizer) !usize {
        var merged_count: usize = 0;
        var state_map = std.AutoHashMap(compiler.StateId, compiler.StateId).init(self.allocator);
        defer state_map.deinit();

        var i: usize = 0;
        while (i < self.nfa.states.items.len) : (i += 1) {
            const state_i = &self.nfa.states.items[i];
            if (state_map.contains(state_i.id)) continue;
            var j: usize = i + 1;
            while (j < self.nfa.states.items.len) : (j += 1) {
                const state_j = &self.nfa.states.items[j];
                if (state_map.contains(state_j.id)) continue;

                if (self.statesAreEquivalent(state_i, state_j)) {
                    try state_map.put(state_j.id, state_i.id);
                    merged_count += 1;
                }
            }
        }

        if (merged_count == 0) return 0;

        const old_len = self.nfa.states.items.len;
        const compact_id = try self.allocator.alloc(compiler.StateId, old_len);
        defer self.allocator.free(compact_id);

        // Assign dense compacted IDs to surviving states first.
        var next_id: compiler.StateId = 0;
        for (self.nfa.states.items, 0..) |state, idx| {
            if (!state_map.contains(state.id)) {
                compact_id[idx] = next_id;
                next_id += 1;
            } else {
                compact_id[idx] = 0;
            }
        }
        // Map merged states to their survivor's compacted ID.
        for (self.nfa.states.items, 0..) |state, idx| {
            if (state_map.get(state.id)) |survivor| {
                compact_id[idx] = compact_id[survivor];
            }
        }

        // Build compacted state list and free removed states cleanly.
        var new_states = try std.ArrayList(compiler.State).initCapacity(self.nfa.allocator, next_id);
        errdefer new_states.deinit(self.nfa.allocator);

        for (self.nfa.states.items, 0..) |*state, idx| {
            if (state_map.contains(state.id)) {
                state.deinit();
                continue;
            }
            state.id = compact_id[idx];
            for (state.transitions.items) |*transition| {
                transition.to = compact_id[transition.to];
            }
            new_states.appendAssumeCapacity(state.*);
        }

        self.nfa.states.deinit(self.nfa.allocator);
        self.nfa.states = new_states;
        self.nfa.start_state = compact_id[self.nfa.start_state];

        // Rebuild accept_states with compacted IDs.
        self.nfa.accept_states.clearRetainingCapacity();
        for (self.nfa.states.items) |state| {
            if (state.is_accepting) {
                try self.nfa.accept_states.append(self.nfa.allocator, state.id);
            }
        }

        return merged_count;
    }

    /// Check if two states are equivalent (same accepting/capture/loop metadata
    /// and identical transition lists in priority order).
    fn statesAreEquivalent(self: *NFAOptimizer, state1: *const compiler.State, state2: *const compiler.State) bool {
        if (state1.is_accepting != state2.is_accepting) return false;
        if (state1.capture_start != state2.capture_start) return false;
        if (state1.capture_end != state2.capture_end) return false;
        if (state1.loop_exit != state2.loop_exit) return false;
        if (state1.transitions.items.len != state2.transitions.items.len) return false;

        for (state1.transitions.items, state2.transitions.items) |*trans1, *trans2| {
            if (!self.transitionsAreEquivalent(trans1, trans2)) return false;
        }
        return true;
    }

    /// Check if two transitions are equivalent (including capture clears & loop entry).
    fn transitionsAreEquivalent(_: *NFAOptimizer, trans1: *const compiler.Transition, trans2: *const compiler.Transition) bool {
        if (trans1.transition_type != trans2.transition_type) return false;
        if (trans1.to != trans2.to) return false;
        if (trans1.enters_loop != trans2.enters_loop) return false;
        if (!std.mem.eql(usize, trans1.clear_captures, trans2.clear_captures)) return false;

        return switch (trans1.transition_type) {
            .epsilon, .any => true,
            .char => trans1.data.char == trans2.data.char,
            .char_class => blk: {
                const cc1 = trans1.data.char_class;
                const cc2 = trans2.data.char_class;
                if (cc1.negated != cc2.negated) break :blk false;
                if (cc1.ranges.len != cc2.ranges.len) break :blk false;
                for (cc1.ranges, cc2.ranges) |r1, r2| {
                    if (r1.start != r2.start or r1.end != r2.end) break :blk false;
                }
                break :blk true;
            },
            .anchor => trans1.data.anchor == trans2.data.anchor,
            .literal_assertion => blk: {
                const a = trans1.data.literal_assertion;
                const b = trans2.data.literal_assertion;
                break :blk a.behind == b.behind and a.positive == b.positive and
                    std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
            },
        };
    }

    /// Remove duplicate transitions from each state (verifying full equality,
    /// not hash alone, and freeing owned payloads on removed duplicates).
    fn optimizeTransitions(self: *NFAOptimizer) !usize {
        var optimized_count: usize = 0;

        for (self.nfa.states.items) |*state| {
            var i: usize = 0;
            while (i < state.transitions.items.len) {
                var is_dup = false;
                for (state.transitions.items[0..i]) |*prev| {
                    if (self.transitionsAreEquivalent(prev, &state.transitions.items[i])) {
                        is_dup = true;
                        break;
                    }
                }
                if (is_dup) {
                    var removed = state.transitions.orderedRemove(i);
                    removed.deinit(self.nfa.allocator);
                    optimized_count += 1;
                    continue;
                }
                i += 1;
            }
        }

        return optimized_count;
    }

    /// Compute a hash for a transition (includes all semantic fields).
    fn transitionHash(_: *NFAOptimizer, trans: *const compiler.Transition) u64 {
        var hasher = std.hash.Wyhash.init(0);

        std.hash.autoHash(&hasher, @backingInt(trans.transition_type));
        std.hash.autoHash(&hasher, trans.to);
        std.hash.autoHash(&hasher, trans.enters_loop);
        std.hash.autoHash(&hasher, trans.clear_captures.len);
        for (trans.clear_captures) |idx| std.hash.autoHash(&hasher, idx);

        switch (trans.transition_type) {
            .epsilon, .any => {},
            .char => std.hash.autoHash(&hasher, trans.data.char),
            .char_class => {
                std.hash.autoHash(&hasher, trans.data.char_class.negated);
                for (trans.data.char_class.ranges) |range| {
                    std.hash.autoHash(&hasher, range.start);
                    std.hash.autoHash(&hasher, range.end);
                }
            },
            .anchor => std.hash.autoHash(&hasher, @backingInt(trans.data.anchor)),
            .literal_assertion => {
                const a = trans.data.literal_assertion;
                std.hash.autoHash(&hasher, a.behind);
                std.hash.autoHash(&hasher, a.positive);
                hasher.update(a.bytes[0..a.len]);
            },
        }

        return hasher.final();
    }
};

/// Visualization helpers
pub const NFAVisualizer = struct {
    allocator: std.mem.Allocator,
    nfa: *const compiler.NFA,

    pub fn init(allocator: std.mem.Allocator, nfa: *const compiler.NFA) NFAVisualizer {
        return .{
            .allocator = allocator,
            .nfa = nfa,
        };
    }

    /// Generate DOT format for Graphviz visualization
    pub fn toDot(self: *NFAVisualizer, writer: anytype) !void {
        try writer.writeAll("digraph NFA {\n");
        try writer.writeAll("  rankdir=LR;\n");
        try writer.writeAll("  node [shape=circle];\n");

        try writer.writeAll("  node [shape=doublecircle];\n");
        for (self.nfa.states.items) |state| {
            if (state.is_accepting) {
                try writer.print("  s{d};\n", .{state.id});
            }
        }
        try writer.writeAll("  node [shape=circle];\n");

        try writer.writeAll("  start [shape=none,label=\"\"];\n");
        try writer.print("  start -> s{d};\n", .{self.nfa.start_state});

        for (self.nfa.states.items) |state| {
            for (state.transitions.items) |transition| {
                const label = try self.transitionLabel(&transition);
                defer self.allocator.free(label);

                try writer.print("  s{d} -> s{d} [label=\"{s}\"];\n", .{
                    state.id,
                    transition.to,
                    label,
                });
            }
        }

        try writer.writeAll("}\n");
    }

    /// Get a human-readable label for a transition
    fn transitionLabel(self: *NFAVisualizer, trans: *const compiler.Transition) ![]u8 {
        return switch (trans.transition_type) {
            .epsilon => try self.allocator.dupe(u8, "ε"),
            .char => try std.fmt.allocPrint(self.allocator, "{c}", .{trans.data.char}),
            .char_class => try std.fmt.allocPrint(self.allocator, "[class]", .{}),
            .any => try self.allocator.dupe(u8, "."),
            .anchor => try std.fmt.allocPrint(self.allocator, "{s}", .{@tagName(trans.data.anchor)}),
            .literal_assertion => try std.fmt.allocPrint(self.allocator, "literal {s} {s}", .{
                if (trans.data.literal_assertion.behind) "lookbehind" else "lookahead",
                if (trans.data.literal_assertion.positive) "positive" else "negative",
            }),
        };
    }

    /// Print NFA statistics
    pub fn printStats(self: *NFAVisualizer, writer: anytype) !void {
        var epsilon_count: usize = 0;
        var char_count: usize = 0;
        var class_count: usize = 0;
        var any_count: usize = 0;
        var anchor_count: usize = 0;
        var literal_assertion_count: usize = 0;
        var accepting_count: usize = 0;

        for (self.nfa.states.items) |state| {
            if (state.is_accepting) accepting_count += 1;

            for (state.transitions.items) |transition| {
                switch (transition.transition_type) {
                    .epsilon => epsilon_count += 1,
                    .char => char_count += 1,
                    .char_class => class_count += 1,
                    .any => any_count += 1,
                    .anchor => anchor_count += 1,
                    .literal_assertion => literal_assertion_count += 1,
                }
            }
        }

        try writer.writeAll("NFA Statistics:\n");
        try writer.print("  States: {d}\n", .{self.nfa.states.items.len});
        try writer.print("  Accepting States: {d}\n", .{accepting_count});
        try writer.writeAll("  Transitions:\n");
        try writer.print("    Epsilon: {d}\n", .{epsilon_count});
        try writer.print("    Char: {d}\n", .{char_count});
        try writer.print("    CharClass: {d}\n", .{class_count});
        try writer.print("    Any: {d}\n", .{any_count});
        try writer.print("    Anchor: {d}\n", .{anchor_count});
        try writer.print("    Literal Assertions: {d}\n", .{literal_assertion_count});
        try writer.print("  Total Transitions: {d}\n", .{epsilon_count + char_count + class_count + any_count + anchor_count + literal_assertion_count});
    }
};

// Tests
test "nfa_optimizer: remove redundant epsilons" {
    const allocator = std.testing.allocator;

    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    _ = try nfa.addState(); // 0
    _ = try nfa.addState(); // 1
    _ = try nfa.addState(); // 2

    try nfa.states.items[0].transitions.append(allocator, compiler.Transition.epsilon(1));
    try nfa.states.items[1].transitions.append(allocator, compiler.Transition.epsilon(2));
    try nfa.states.items[0].transitions.append(allocator, compiler.Transition.epsilon(2));

    var optimizer = NFAOptimizer.init(allocator, &nfa);
    const removed = try optimizer.removeRedundantEpsilons();

    try std.testing.expectEqual(@as(usize, 1), removed);
}

test "nfa_optimizer: merge equivalent states compacts IDs and frees removed states" {
    const allocator = std.testing.allocator;

    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    const s0 = try nfa.addState();
    const s1 = try nfa.addState();
    const s2 = try nfa.addState();
    const s3 = try nfa.addState();
    const s4 = try nfa.addState();
    nfa.start_state = s0;
    try nfa.markAccepting(s4);

    // s1, s2, s3 are transitively equivalent (all transition on 'a' -> s4).
    try nfa.states.items[s0].transitions.append(allocator, compiler.Transition.epsilon(s1));
    try nfa.states.items[s0].transitions.append(allocator, compiler.Transition.epsilon(s2));
    try nfa.states.items[s0].transitions.append(allocator, compiler.Transition.epsilon(s3));
    try nfa.states.items[s1].transitions.append(allocator, compiler.Transition.char('a', s4));
    try nfa.states.items[s2].transitions.append(allocator, compiler.Transition.char('a', s4));
    try nfa.states.items[s3].transitions.append(allocator, compiler.Transition.char('a', s4));

    var optimizer = NFAOptimizer.init(allocator, &nfa);
    const merged = try optimizer.mergeEquivalentStates();

    try std.testing.expectEqual(@as(usize, 2), merged);
    try std.testing.expectEqual(@as(usize, 3), nfa.states.items.len);
    for (nfa.states.items, 0..) |st, idx| {
        try std.testing.expectEqual(idx, st.id);
        for (st.transitions.items) |tr| {
            try std.testing.expect(tr.to < nfa.states.items.len);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), nfa.accept_states.items.len);
    try std.testing.expect(nfa.getState(nfa.accept_states.items[0]).is_accepting);
}

test "nfa_optimizer: optimize transitions" {
    const allocator = std.testing.allocator;

    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    _ = try nfa.addState();
    _ = try nfa.addState();

    try nfa.states.items[0].transitions.append(allocator, compiler.Transition.char('a', 1));
    try nfa.states.items[0].transitions.append(allocator, compiler.Transition.char('a', 1));

    var optimizer = NFAOptimizer.init(allocator, &nfa);
    const optimized = try optimizer.optimizeTransitions();

    try std.testing.expectEqual(@as(usize, 1), optimized);
}

test "nfa_optimizer: visualizer toDot and stats" {
    const allocator = std.testing.allocator;

    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    _ = try nfa.addState();
    _ = try nfa.addState();
    try nfa.markAccepting(1);
    try nfa.states.items[0].transitions.append(allocator, compiler.Transition.epsilon(1));

    var visualizer = NFAVisualizer.init(allocator, &nfa);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try visualizer.printStats(&aw.writer);
    try std.testing.expect(aw.writer.end > 0);

    var dot: std.Io.Writer.Allocating = .init(allocator);
    defer dot.deinit();
    try visualizer.toDot(&dot.writer);
    try std.testing.expect(std.mem.indexOf(u8, dot.written(), "digraph NFA") != null);
}
