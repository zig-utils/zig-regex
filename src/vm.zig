const std = @import("std");
const compiler = @import("compiler.zig");
const common = @import("common.zig");
const ast = @import("ast.zig");

/// Capture information for a matched group. `matched` is false for a group
/// that did not participate in the match (e.g. an unmatched optional `(x)?`),
/// distinguishing it from a group that matched the empty string.
pub const Capture = struct {
    start: usize,
    end: usize,
    text: []const u8,
    matched: bool = false,
};

/// Result of a successful match
pub const MatchResult = struct {
    start: usize,
    end: usize,
    captures: []Capture,

    pub fn deinit(self: *MatchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.captures);
    }
};

const unset_slot: usize = std.math.maxInt(usize);

/// Thread in the NFA simulation (represents a possible execution path).
/// Capture slots are packed in a single `2 * num_captures` slice:
/// `caps[2 * i]` is group `i`'s start, `caps[2 * i + 1]` is its end (`unset_slot` if unset).
const Thread = struct {
    state: compiler.StateId,
    start_pos: usize = 0,
    caps: []usize,
};

/// Virtual Machine for executing NFA
pub const VM = struct {
    nfa: *compiler.NFA,
    allocator: std.mem.Allocator,
    num_captures: usize,
    flags: common.CompileFlags,
    /// Generation-stamped "visited" table for epsilon-closure: advancing
    /// `visit_gen` resets it in O(1) without `@memset` on every byte.
    visited: []u32 = &.{},
    visit_gen: u32 = 0,
    /// Reused thread lists for the simulation. Kept on the VM so their backing
    /// capacity survives across the many `matchAt` calls a single `find` /
    /// `findAll` makes, instead of being reallocated each call.
    cur_threads: std.ArrayList(Thread) = .empty,
    nxt_threads: std.ArrayList(Thread) = .empty,
    /// Scratch queue for epsilon-closure expansion in `matchAtLongest`.
    work_threads: std.ArrayList(Thread) = .empty,
    /// Free-list of reusable packed capture buffers (each `2 * num_captures` long).
    cap_pool: std.ArrayList([]usize) = .empty,
    /// ECMAScript leftmost-first simulation (`matchAtLeftmostFirst`): the
    /// explicit depth-first stack for the priority-ordered closure, and the
    /// quantifier loops each path entered since the last consumed byte.
    dfs_stack: std.ArrayList(Frame) = .empty,
    loop_chain: std.ArrayList(LoopLink) = .empty,

    const no_link: u32 = std.math.maxInt(u32);
    const LoopLink = struct { loop: u32, parent: u32 };
    const Frame = struct { thread: Thread, chain: u32 };

    pub fn init(allocator: std.mem.Allocator, nfa: *compiler.NFA, num_captures: usize, flags: common.CompileFlags) VM {
        return .{
            .nfa = nfa,
            .allocator = allocator,
            .num_captures = num_captures,
            .flags = flags,
        };
    }

    /// Release scratch buffers. Safe to call on a VM that never ran.
    pub fn deinit(self: *VM) void {
        if (self.visited.len != 0) self.allocator.free(self.visited);
        self.visited = &.{};
        self.visit_gen = 0;
        self.clearThreadList(&self.cur_threads);
        self.clearThreadList(&self.nxt_threads);
        self.clearThreadList(&self.work_threads);
        self.cur_threads.deinit(self.allocator);
        self.nxt_threads.deinit(self.allocator);
        self.work_threads.deinit(self.allocator);
        for (self.cap_pool.items) |buf| self.allocator.free(buf);
        self.cap_pool.deinit(self.allocator);
        for (self.dfs_stack.items) |*frame| self.freeThread(&frame.thread);
        self.dfs_stack.deinit(self.allocator);
        self.loop_chain.deinit(self.allocator);
    }

    fn nextVisitGen(self: *VM) !struct { buf: []u32, gen: u32 } {
        const num_states = self.nfa.states.items.len;
        if (self.visited.len < num_states) {
            if (self.visited.len != 0) self.allocator.free(self.visited);
            self.visited = try self.allocator.alloc(u32, num_states);
            @memset(self.visited, 0);
            self.visit_gen = 0;
        }
        self.visit_gen +%= 1;
        if (self.visit_gen == 0) {
            @memset(self.visited, 0);
            self.visit_gen = 1;
        }
        return .{ .buf = self.visited[0..num_states], .gen = self.visit_gen };
    }

    /// Take a packed capture buffer from the pool, or allocate one.
    fn acquireCaps(self: *VM) ![]usize {
        if (self.cap_pool.pop()) |buf| return buf;
        return try self.allocator.alloc(usize, self.num_captures * 2);
    }

    /// Return a capture buffer to the pool (or free it if the pool can't grow).
    fn releaseCaps(self: *VM, buf: []usize) void {
        self.cap_pool.append(self.allocator, buf) catch self.allocator.free(buf);
    }

    /// Create a fresh thread (capture slots cleared), using a pooled buffer.
    fn newThread(self: *VM, state: compiler.StateId, start_pos: usize) !Thread {
        if (self.num_captures == 0) return .{ .state = state, .start_pos = start_pos, .caps = &.{} };
        const buf = try self.acquireCaps();
        @memset(buf, unset_slot);
        return .{ .state = state, .start_pos = start_pos, .caps = buf };
    }

    /// Clone a thread (copying packed capture slots), using a pooled buffer.
    fn cloneThread(self: *VM, t: Thread) !Thread {
        if (self.num_captures == 0) return .{ .state = t.state, .start_pos = t.start_pos, .caps = &.{} };
        const buf = try self.acquireCaps();
        @memcpy(buf, t.caps);
        return .{ .state = t.state, .start_pos = t.start_pos, .caps = buf };
    }

    /// Return a thread's capture buffer to the pool.
    fn freeThread(self: *VM, t: *Thread) void {
        if (t.caps.len != 0) {
            self.releaseCaps(t.caps);
            t.caps = &.{};
        }
    }

    /// Free the per-thread state in a list and reset its length (keeping the
    /// backing capacity for reuse by the next matchAt).
    fn clearThreadList(self: *VM, list: *std.ArrayList(Thread)) void {
        for (list.items) |*thread| self.freeThread(thread);
        list.clearRetainingCapacity();
    }

    /// Helper to compare characters with case-insensitive support
    fn charsMatch(self: *const VM, pattern_char: u8, input_char: u8) bool {
        if (!self.flags.case_insensitive) {
            return pattern_char == input_char;
        }

        // Convert both to lowercase for comparison
        const p_lower = if (pattern_char >= 'A' and pattern_char <= 'Z')
            pattern_char + ('a' - 'A')
        else
            pattern_char;

        const i_lower = if (input_char >= 'A' and input_char <= 'Z')
            input_char + ('a' - 'A')
        else
            input_char;

        return p_lower == i_lower;
    }

    fn applyTransitionCaptures(self: *const VM, thread: *Thread, transition: compiler.Transition, pos: usize) void {
        if (self.num_captures == 0) return;
        for (transition.clear_captures) |cap_idx| {
            if (cap_idx > 0 and cap_idx <= self.num_captures) {
                const idx = (cap_idx - 1) * 2;
                thread.caps[idx] = unset_slot;
                thread.caps[idx + 1] = unset_slot;
            }
        }

        const state = self.nfa.getState(transition.to);
        if (state.capture_start) |cap_idx| {
            if (cap_idx > 0 and cap_idx <= self.num_captures) {
                thread.caps[(cap_idx - 1) * 2] = pos;
            }
        }
        if (state.capture_end) |cap_idx| {
            if (cap_idx > 0 and cap_idx <= self.num_captures) {
                thread.caps[(cap_idx - 1) * 2 + 1] = pos;
            }
        }
    }

    fn applyStateStartCaptures(self: *const VM, thread: *Thread, state_id: compiler.StateId, pos: usize) void {
        if (self.num_captures == 0) return;
        const state = self.nfa.getState(state_id);
        if (state.capture_start) |cap_idx| {
            if (cap_idx > 0 and cap_idx <= self.num_captures) {
                thread.caps[(cap_idx - 1) * 2] = pos;
            }
        }
        if (state.capture_end) |cap_idx| {
            if (cap_idx > 0 and cap_idx <= self.num_captures) {
                thread.caps[(cap_idx - 1) * 2 + 1] = pos;
            }
        }
    }

    fn buildMatchResult(self: *VM, input: []const u8, start_pos: usize, end_pos: usize, best: Thread) !MatchResult {
        const captures = try self.allocator.alloc(Capture, self.num_captures);
        for (0..self.num_captures) |k| {
            captures[k] = .{ .start = 0, .end = 0, .text = "", .matched = false };
            const cap_start = best.caps[k * 2];
            const cap_end = best.caps[k * 2 + 1];
            if (cap_start != unset_slot and cap_end != unset_slot) {
                captures[k] = .{
                    .start = cap_start,
                    .end = cap_end,
                    .text = input[cap_start..cap_end],
                    .matched = true,
                };
            }
        }
        return MatchResult{ .start = start_pos, .end = end_pos, .captures = captures };
    }

    /// Check if the pattern matches at a specific position in the input
    pub fn matchAt(self: *VM, input: []const u8, start_pos: usize) !?MatchResult {
        if (self.flags.ecmascript or (self.flags.bytes and self.num_captures > 0)) return self.matchAtLeftmostFirst(input, start_pos);
        return self.matchAtLongest(input, start_pos);
    }

    /// ECMAScript semantics: the match and captures of the highest-priority
    /// path, as the spec's backtracking order would find them (leftmost-first;
    /// 22.2.2.3 MatchTwoAlternatives, 22.2.2.3.1 RepeatMatcher). For an NFA
    /// compiled without `ecmascript` it is the plain leftmost-first rule of a
    /// backtracking engine (no RepeatMatcher empty-iteration rule), which
    /// leftmost-first programs are tested against. A Pike VM:
    /// each step's threads are kept in priority order, each thread's closure
    /// is explored depth-first in transition order (the compiler emits the
    /// preferred edge first), a state belongs to the first path that reaches it
    /// in a step, and once a thread accepts every lower-priority thread is
    /// dropped. Only higher-priority threads keep running, so a later accept
    /// always outranks the one it replaces.
    pub fn matchAtLeftmostFirst(self: *VM, input: []const u8, start_pos: usize) !?MatchResult {
        return self.runLeftmostFirst(input, start_pos, true);
    }

    fn runLeftmostFirst(self: *VM, input: []const u8, start_pos: usize, anchored: bool) !?MatchResult {
        if (start_pos > input.len) return null;
        if (anchored and !common.isMatchStart(input, start_pos, self.flags)) return null;
        var current_threads = self.cur_threads;
        var next_threads = self.nxt_threads;
        defer {
            self.clearThreadList(&current_threads);
            self.clearThreadList(&next_threads);
            self.cur_threads = current_threads;
            self.nxt_threads = next_threads;
            for (self.dfs_stack.items) |*frame| self.freeThread(&frame.thread);
            self.dfs_stack.clearRetainingCapacity();
            self.loop_chain.clearRetainingCapacity();
        }

        var best_end: ?usize = null;
        var best: Thread = .{ .state = 0, .start_pos = start_pos, .caps = &.{} };
        defer self.freeThread(&best);

        const init_v = try self.nextVisitGen();
        self.loop_chain.clearRetainingCapacity();
        var seed = try self.newThread(self.nfa.start_state, start_pos);
        self.applyStateStartCaptures(&seed, self.nfa.start_state, start_pos);
        _ = try self.addThreadInPriority(&current_threads, seed, start_pos, input, init_v.buf, init_v.gen);

        var pos = start_pos;
        while (pos <= input.len) {
            if (current_threads.items.len == 0) {
                if (anchored or best_end != null or pos >= input.len) break;
            }
            const step_v = try self.nextVisitGen();
            self.loop_chain.clearRetainingCapacity();
            var next_has_accept = false;
            var i: usize = 0;
            while (i < current_threads.items.len) : (i += 1) {
                const thread = &current_threads.items[i];
                const state = self.nfa.getState(thread.state);
                if (state.is_accepting) {
                    // This path outranks every thread after it: keep its match
                    // and drop them (they are freed with the list).
                    self.freeThread(&best);
                    best = thread.*;
                    thread.caps = &.{};
                    best_end = pos;
                    break;
                }
                if (pos >= input.len) continue;
                const c = input[pos];
                for (state.transitions.items) |transition| {
                    const matches = switch (transition.transition_type) {
                        .char => self.charsMatch(transition.data.char, c),
                        .any => if (self.flags.dot_all) true else c != '\n',
                        .char_class => if (self.flags.case_insensitive)
                            transition.data.char_class.matchesCI(c)
                        else
                            transition.data.char_class.matches(c),
                        .anchor, .epsilon, .literal_assertion => false,
                    };
                    if (!matches or step_v.buf[transition.to] == step_v.gen) continue;
                    var moved = try self.cloneThread(thread.*);
                    moved.state = transition.to;
                    self.applyTransitionCaptures(&moved, transition, pos + 1);
                    if (try self.addThreadInPriority(&next_threads, moved, pos + 1, input, step_v.buf, step_v.gen)) {
                        next_has_accept = true;
                        break;
                    }
                }
                if (next_has_accept) break;
            }
            if (pos >= input.len) break;
            // Unanchored single-pass: seed a fresh start at pos + 1 until a match is found.
            if (!anchored and best_end == null and !next_has_accept and common.isMatchStart(input, pos + 1, self.flags)) {
                var fresh = try self.newThread(self.nfa.start_state, pos + 1);
                self.applyStateStartCaptures(&fresh, self.nfa.start_state, pos + 1);
                _ = try self.addThreadInPriority(&next_threads, fresh, pos + 1, input, step_v.buf, step_v.gen);
            }
            self.clearThreadList(&current_threads);
            const tmp = current_threads;
            current_threads = next_threads;
            next_threads = tmp;
            pos += 1;
            if (best_end != null and current_threads.items.len == 0) break;
        }

        const end = best_end orelse return null;
        return try self.buildMatchResult(input, best.start_pos, end, best);
    }

    fn addThreadInPriority(self: *VM, list: *std.ArrayList(Thread), seed: Thread, pos: usize, input: []const u8, visited: []u32, gen: u32) !bool {
        const base = self.dfs_stack.items.len;
        self.dfs_stack.append(self.allocator, .{ .thread = seed, .chain = no_link }) catch |err| {
            var owned = seed;
            self.freeThread(&owned);
            return err;
        };
        while (self.dfs_stack.items.len > base) {
            var frame = self.dfs_stack.pop().?;
            const id = frame.thread.state;
            if (visited[id] == gen) {
                self.freeThread(&frame.thread);
                continue;
            }
            const state = self.nfa.getState(id);
            if (state.loop_exit) |loop| {
                if (self.chainHas(frame.chain, loop)) {
                    self.freeThread(&frame.thread);
                    continue;
                }
            }
            visited[id] = gen;

            if (state.is_accepting) {
                list.append(self.allocator, frame.thread) catch |err| {
                    self.freeThread(&frame.thread);
                    return err;
                };
                while (self.dfs_stack.items.len > base) {
                    var dropped = self.dfs_stack.pop().?;
                    self.freeThread(&dropped.thread);
                }
                return true;
            }

            // Successors, pushed last-first so the preferred edge pops first.
            var t = state.transitions.items.len;
            while (t > 0) {
                t -= 1;
                const transition = state.transitions.items[t];
                const follow = switch (transition.transition_type) {
                    .epsilon => true,
                    .anchor => self.anchorHolds(transition.data.anchor, input, pos),
                    .literal_assertion => transition.data.literal_assertion.matches(input, pos),
                    else => false,
                };
                if (!follow or visited[transition.to] == gen) continue;
                var next = self.cloneThread(frame.thread) catch |err| {
                    self.freeThread(&frame.thread);
                    return err;
                };
                next.state = transition.to;
                self.applyTransitionCaptures(&next, transition, pos);
                var chain = frame.chain;
                if (transition.enters_loop) |loop| {
                    self.loop_chain.append(self.allocator, .{ .loop = loop, .parent = chain }) catch |err| {
                        self.freeThread(&next);
                        self.freeThread(&frame.thread);
                        return err;
                    };
                    chain = @intCast(self.loop_chain.items.len - 1);
                }
                self.dfs_stack.append(self.allocator, .{ .thread = next, .chain = chain }) catch |err| {
                    self.freeThread(&next);
                    self.freeThread(&frame.thread);
                    return err;
                };
            }

            if (hasConsuming(state)) {
                list.append(self.allocator, frame.thread) catch |err| {
                    self.freeThread(&frame.thread);
                    return err;
                };
            } else {
                self.freeThread(&frame.thread);
            }
        }
        return false;
    }

    fn chainHas(self: *const VM, chain: u32, loop: u32) bool {
        var link = chain;
        while (link != no_link) {
            const node = self.loop_chain.items[link];
            if (node.loop == loop) return true;
            link = node.parent;
        }
        return false;
    }

    fn hasConsuming(state: *const compiler.State) bool {
        for (state.transitions.items) |transition| switch (transition.transition_type) {
            .char, .char_class, .any => return true,
            .epsilon, .anchor, .literal_assertion => {},
        };
        return false;
    }

    fn anchorHolds(self: *VM, anchor_type: ast.AnchorType, input: []const u8, pos: usize) bool {
        return switch (anchor_type) {
            .start_line => pos == 0 or (self.flags.multiline and common.lineTerminatorBefore(input, pos, self.flags)),
            .end_line => pos == input.len or (self.flags.multiline and common.lineTerminatorAt(input, pos, self.flags)),
            .start_text => pos == 0,
            .end_text => pos == input.len,
            .end_text_before_newline => pos == input.len or (pos + 1 == input.len and input[pos] == '\n'),
            .word_boundary => self.isWordBoundary(input, pos),
            .non_word_boundary => !self.isWordBoundary(input, pos),
        };
    }

    /// Leftmost-longest simulation used outside ECMAScript mode.
    fn matchAtLongest(self: *VM, input: []const u8, start_pos: usize) !?MatchResult {
        return self.runLongest(input, start_pos, true);
    }

    fn runLongest(self: *VM, input: []const u8, start_pos: usize, anchored: bool) !?MatchResult {
        if (start_pos > input.len) return null;
        if (anchored and !common.isMatchStart(input, start_pos, self.flags)) return null;
        var current_threads = self.cur_threads;
        var next_threads = self.nxt_threads;
        defer {
            self.clearThreadList(&current_threads);
            self.clearThreadList(&next_threads);
            self.clearThreadList(&self.work_threads);
            self.cur_threads = current_threads;
            self.nxt_threads = next_threads;
        }

        const init_v = try self.nextVisitGen();
        var initial_thread = try self.newThread(self.nfa.start_state, start_pos);
        self.applyStateStartCaptures(&initial_thread, self.nfa.start_state, start_pos);
        try self.addClosureThread(&current_threads, initial_thread, start_pos, input, init_v.buf, init_v.gen);

        var pos = start_pos;
        var best_end: ?usize = null;
        var best: Thread = .{ .state = 0, .start_pos = start_pos, .caps = &.{} };
        defer self.freeThread(&best);

        while (pos <= input.len) {
            if (current_threads.items.len == 0) {
                if (anchored or best_end != null or pos >= input.len) break;
            }
            // Check accepting threads; in unanchored mode keep only threads whose
            // start_pos <= best.start_pos (later starts can never beat an earlier start).
            for (current_threads.items) |*thread| {
                const state = self.nfa.getState(thread.state);
                if (state.is_accepting) {
                    if (best_end == null or thread.start_pos < best.start_pos or
                        (thread.start_pos == best.start_pos and pos >= best_end.?))
                    {
                        const cloned = try self.cloneThread(thread.*);
                        self.freeThread(&best);
                        best = cloned;
                        best_end = pos;
                    }
                    break;
                }
            }

            if (pos >= input.len) break;

            const c = input[pos];
            const step_v = try self.nextVisitGen();

            for (current_threads.items) |*thread| {
                if (best_end != null and thread.start_pos > best.start_pos) continue;
                const state = self.nfa.getState(thread.state);

                for (state.transitions.items) |transition| {
                    const matches = switch (transition.transition_type) {
                        .char => self.charsMatch(transition.data.char, c),
                        .any => if (self.flags.dot_all)
                            true
                        else
                            c != '\n',
                        .char_class => if (self.flags.case_insensitive)
                            transition.data.char_class.matchesCI(c)
                        else
                            transition.data.char_class.matches(c),
                        .anchor, .literal_assertion => false,
                        .epsilon => false,
                    };

                    if (matches) {
                        if (step_v.buf[transition.to] == step_v.gen) continue;
                        var new_thread = try self.cloneThread(thread.*);
                        new_thread.state = transition.to;
                        self.applyTransitionCaptures(&new_thread, transition, pos + 1);
                        try self.addClosureThread(&next_threads, new_thread, pos + 1, input, step_v.buf, step_v.gen);
                    }
                }
            }

            if (!anchored and best_end == null and common.isMatchStart(input, pos + 1, self.flags)) {
                if (step_v.buf[self.nfa.start_state] != step_v.gen) {
                    var fresh = try self.newThread(self.nfa.start_state, pos + 1);
                    self.applyStateStartCaptures(&fresh, self.nfa.start_state, pos + 1);
                    try self.addClosureThread(&next_threads, fresh, pos + 1, input, step_v.buf, step_v.gen);
                }
            }

            self.clearThreadList(&current_threads);
            const tmp = current_threads;
            current_threads = next_threads;
            next_threads = tmp;

            pos += 1;

            if (best_end != null and current_threads.items.len == 0) break;
        }

        const end_pos = best_end orelse return null;
        return try self.buildMatchResult(input, best.start_pos, end_pos, best);
    }

    /// Find the first match anywhere in the input in a single O(n) pass.
    pub fn find(self: *VM, input: []const u8) !?MatchResult {
        if (self.flags.ecmascript or (self.flags.bytes and self.num_captures > 0)) return self.runLeftmostFirst(input, 0, false);
        return self.runLongest(input, 0, false);
    }

    /// Check if the pattern matches anywhere in the input
    pub fn isMatch(self: *VM, input: []const u8) !bool {
        if (try self.find(input)) |result| {
            defer {
                var mut_result = result;
                mut_result.deinit(self.allocator);
            }
            return true;
        }
        return false;
    }

    /// Expand `seed` through epsilon, anchor, and literal-assertion edges,
    /// deduplicating via O(1) generation stamps and keeping only accepting or
    /// byte-consuming states in `out`.
    fn addClosureThread(
        self: *VM,
        out: *std.ArrayList(Thread),
        seed: Thread,
        pos: usize,
        input: []const u8,
        visited: []u32,
        gen: u32,
    ) !void {
        if (visited[seed.state] == gen) {
            var owned = seed;
            self.freeThread(&owned);
            return;
        }
        visited[seed.state] = gen;
        self.clearThreadList(&self.work_threads);
        self.work_threads.append(self.allocator, seed) catch |err| {
            var owned = seed;
            self.freeThread(&owned);
            return err;
        };

        var i: usize = 0;
        while (i < self.work_threads.items.len) : (i += 1) {
            const thread = self.work_threads.items[i];
            const state = self.nfa.getState(thread.state);
            var consuming = false;

            for (state.transitions.items) |transition| {
                const follow = switch (transition.transition_type) {
                    .epsilon => true,
                    .literal_assertion => transition.data.literal_assertion.matches(input, pos),
                    .anchor => self.anchorHolds(transition.data.anchor, input, pos),
                    .char, .char_class, .any => blk: {
                        consuming = true;
                        break :blk false;
                    },
                };
                if (!follow or visited[transition.to] == gen) continue;
                visited[transition.to] = gen;
                var next = try self.cloneThread(thread);
                next.state = transition.to;
                self.applyTransitionCaptures(&next, transition, pos);
                self.work_threads.append(self.allocator, next) catch |err| {
                    self.freeThread(&next);
                    return err;
                };
            }

            if (state.is_accepting or consuming) {
                const owned = self.work_threads.items[i];
                self.work_threads.items[i].caps = &.{};
                out.append(self.allocator, owned) catch |err| {
                    var t = owned;
                    self.freeThread(&t);
                    return err;
                };
            }
        }
        self.clearThreadList(&self.work_threads);
    }

    fn isWordBoundary(self: *VM, input: []const u8, pos: usize) bool {
        _ = self;

        const before_is_word = if (pos > 0) common.CharClasses.word.matches(input[pos - 1]) else false;
        const after_is_word = if (pos < input.len) common.CharClasses.word.matches(input[pos]) else false;

        return before_is_word != after_is_word;
    }
};

test "vm match literal" {
    const allocator = std.testing.allocator;

    // Create simple NFA for "a"
    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    const s0 = try nfa.addState();
    const s1 = try nfa.addState();

    nfa.start_state = s0;
    try nfa.markAccepting(s1);

    var state0 = nfa.getState(s0);
    try state0.addTransition(compiler.Transition.char('a', s1));

    var vm = VM.init(allocator, &nfa, 0, .{});
    defer vm.deinit();
    const result = try vm.matchAt("a", 0);
    try std.testing.expect(result != null);
    if (result) |res| {
        var mut_res = res;
        defer mut_res.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), res.start);
        try std.testing.expectEqual(@as(usize, 1), res.end);
    }
}

test "vm find in string" {
    const allocator = std.testing.allocator;

    // Create simple NFA for "b"
    var nfa = compiler.NFA.init(allocator);
    defer nfa.deinit();

    const s0 = try nfa.addState();
    const s1 = try nfa.addState();

    nfa.start_state = s0;
    try nfa.markAccepting(s1);

    var state0 = nfa.getState(s0);
    try state0.addTransition(compiler.Transition.char('b', s1));

    var vm = VM.init(allocator, &nfa, 0, .{});
    defer vm.deinit();
    const result = try vm.find("abc");
    try std.testing.expect(result != null);
    if (result) |res| {
        var mut_res = res;
        defer mut_res.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), res.start);
        try std.testing.expectEqual(@as(usize, 2), res.end);
    }
    // Out-of-bounds start_pos returns null cleanly instead of panicking.
    try std.testing.expectEqual(@as(?MatchResult, null), try vm.matchAt("abc", 4));
    try std.testing.expectEqual(@as(?MatchResult, null), try vm.matchAtLeftmostFirst("abc", 4));
}
