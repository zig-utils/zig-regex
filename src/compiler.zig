const std = @import("std");
const ast = @import("ast.zig");
const common = @import("common.zig");
const utf8_class = @import("utf8_class.zig");
const RegexError = @import("errors.zig").RegexError;

/// State ID in the NFA
pub const StateId = usize;

/// Special value for no state
pub const NO_STATE: StateId = std.math.maxInt(StateId);

/// Transition type
pub const TransitionType = enum {
    epsilon, // ε transition
    char, // Match a specific character
    char_class, // Match a character class
    any, // Match any character (.)
    anchor, // Anchor (^, $, \b, \B)
    literal_assertion, // Bounded ASCII lookahead/lookbehind, without captures
};

/// A small literal predicate owns its bytes after the parse tree is freed.
/// Restricting admission to ASCII without folding keeps byte/code-point
/// direction and Canonicalize out of this path; other assertions backtrack.
pub const LiteralAssertion = struct {
    bytes: [32]u8 = undefined,
    len: u8 = 0,
    behind: bool = false,
    positive: bool = true,

    // ECMA-262 22.2.2.4 CompileAssertion: test at the current position
    // (backwards for lookbehind), invert negative predicates, consume nothing.
    pub fn matches(self: *const LiteralAssertion, input: []const u8, pos: usize) bool {
        if (pos > input.len) return false;
        const text = self.bytes[0..self.len];
        const matched = if (self.behind)
            pos >= text.len and std.mem.eql(u8, input[pos - text.len .. pos], text)
        else
            input.len - pos >= text.len and std.mem.eql(u8, input[pos..][0..text.len], text);
        return matched == self.positive;
    }
};

pub fn fixedAsciiLiteral(root: *ast.Node) ?LiteralAssertion {
    var result = LiteralAssertion{};
    var pending: [128]*ast.Node = undefined;
    pending[0] = root;
    var count: usize = 1;
    while (count != 0) {
        count -= 1;
        const node = pending[count];
        switch (node.node_type) {
            .empty => {},
            .literal => {
                if (node.data.literal >= 0x80 or result.len == result.bytes.len) return null;
                result.bytes[result.len] = node.data.literal;
                result.len += 1;
            },
            .concat => {
                if (count + 2 > pending.len) return null;
                pending[count] = node.data.concat.right;
                pending[count + 1] = node.data.concat.left;
                count += 2;
            },
            .group => {
                if (node.data.group.capture_index != null or node.data.group.mod != null) return null;
                pending[count] = node.data.group.child;
                count += 1;
            },
            else => return null,
        }
    }
    return result;
}

/// Transition in the NFA
pub const Transition = struct {
    transition_type: TransitionType,
    to: StateId,
    data: TransitionData,
    clear_captures: []const usize = &.{},
    /// ECMAScript only: this edge starts a non-mandatory iteration of the
    /// quantifier with this loop id (see `State.loop_exit`).
    enters_loop: ?u32 = null,

    pub const TransitionData = union(TransitionType) {
        epsilon: void,
        char: u8,
        char_class: common.CharClass,
        any: void,
        anchor: ast.AnchorType,
        literal_assertion: *const LiteralAssertion,
    };

    pub fn epsilon(to: StateId) Transition {
        return .{
            .transition_type = .epsilon,
            .to = to,
            .data = .{ .epsilon = {} },
        };
    }

    pub fn epsilonClearing(to: StateId, captures: []const usize) Transition {
        return .{
            .transition_type = .epsilon,
            .to = to,
            .data = .{ .epsilon = {} },
            .clear_captures = captures,
        };
    }

    pub fn char(c: u8, to: StateId) Transition {
        return .{
            .transition_type = .char,
            .to = to,
            .data = .{ .char = c },
        };
    }

    pub fn charClass(allocator: std.mem.Allocator, class: common.CharClass, to: StateId) !Transition {
        // Duplicate the ranges so we own them and can free them later
        const ranges_copy = try allocator.dupe(common.CharRange, class.ranges);
        return .{
            .transition_type = .char_class,
            .to = to,
            .data = .{ .char_class = .{
                .ranges = ranges_copy,
                .negated = class.negated,
            } },
        };
    }

    pub fn any(to: StateId) Transition {
        return .{
            .transition_type = .any,
            .to = to,
            .data = .{ .any = {} },
        };
    }

    pub fn anchor(anchor_type: ast.AnchorType, to: StateId) Transition {
        return .{
            .transition_type = .anchor,
            .to = to,
            .data = .{ .anchor = anchor_type },
        };
    }

    pub fn deinit(self: *Transition, allocator: std.mem.Allocator) void {
        if (self.transition_type == .char_class) allocator.free(self.data.char_class.ranges);
        if (self.clear_captures.len != 0) allocator.free(self.clear_captures);
    }
};

/// NFA State
pub const State = struct {
    id: StateId,
    transitions: std.ArrayList(Transition),
    allocator: std.mem.Allocator,
    is_accepting: bool = false,
    capture_start: ?usize = null, // Capture group start marker
    capture_end: ?usize = null, // Capture group end marker
    /// ECMAScript only: the end of one iteration of the quantifier with this
    /// loop id. A path that reaches it having entered that iteration since the
    /// last consumed byte matched the empty string, and RepeatMatcher
    /// (22.2.2.3.1) fails such an iteration unless it is mandatory.
    loop_exit: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator, id: StateId) State {
        return .{
            .id = id,
            .transitions = .empty,
            .allocator = allocator,
            .is_accepting = false,
        };
    }

    pub fn deinit(self: *State) void {
        // Free owned transition payloads.
        for (self.transitions.items) |*transition| transition.deinit(self.allocator);
        self.transitions.deinit(self.allocator);
    }

    pub fn addTransition(self: *State, transition: Transition) !void {
        var owned = transition;
        self.transitions.append(self.allocator, owned) catch |err| {
            owned.deinit(self.allocator);
            return err;
        };
    }
};

/// NFA Fragment - intermediate structure during Thompson construction
pub const Fragment = struct {
    start: StateId,
    accept: StateId,
};

/// The most states an ECMAScript NFA may have. Counted repeats expand into
/// copies of their operand, so nested ones multiply: `(a{10000}){10000}` would
/// need about 10^8 states. ECMAScript patterns bound for the Thompson engines
/// skip the pattern analyzer (their matching is linear), so this caps their
/// compile time and memory instead -- a state and its edges take a couple of
/// hundred bytes -- and a pattern over it fails with PatternTooComplex, as other
/// engines report too-large patterns. Other dialects keep the analyzer's
/// refusal and no cap, so large keyword alternations still compile there.
pub const max_nfa_states: usize = 200_000;

/// Non-deterministic Finite Automaton
pub const NFA = struct {
    states: std.ArrayList(State),
    start_state: StateId,
    accept_states: std.ArrayList(StateId),
    allocator: std.mem.Allocator,
    max_states: usize = std.math.maxInt(usize),
    has_literal_assertions: bool = false,
    // Transition payloads borrow these immutable predicates. Keeping them out
    // of the union avoids enlarging every consuming/epsilon transition.
    literal_assertions: std.ArrayList(*LiteralAssertion) = .empty,

    pub fn init(allocator: std.mem.Allocator) NFA {
        return .{
            .states = .empty,
            .start_state = 0,
            .accept_states = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *NFA) void {
        for (self.states.items) |*state| {
            state.deinit();
        }
        self.states.deinit(self.allocator);
        self.accept_states.deinit(self.allocator);
        for (self.literal_assertions.items) |predicate| self.allocator.destroy(predicate);
        self.literal_assertions.deinit(self.allocator);
    }

    pub fn addState(self: *NFA) !StateId {
        const id = self.states.items.len;
        if (id >= self.max_states) return RegexError.PatternTooComplex;
        try self.states.append(self.allocator, State.init(self.allocator, id));
        return id;
    }

    pub fn getState(self: *NFA, id: StateId) *State {
        return &self.states.items[id];
    }

    pub fn markAccepting(self: *NFA, state_id: StateId) !void {
        self.states.items[state_id].is_accepting = true;
        try self.accept_states.append(self.allocator, state_id);
    }
};

/// Compiler that converts AST to NFA using Thompson's construction
pub const Compiler = struct {
    nfa: NFA,
    allocator: std.mem.Allocator,
    flags: common.CompileFlags,
    has_captures: bool = true,
    next_loop: u32 = 0,
    /// Set by `initScopedModes`: case folding, `.` and the line anchors are
    /// compiled into the automaton from `modes`, the flags in force where
    /// each atom sits, so inline modifiers (`(?i)`, `(?s:..)`, `(?-m:..)`)
    /// need no match-time flags.
    scoped_modes: bool = false,
    modes: Modes = .{},

    /// The match-time flags an inline modifier can change.
    pub const Modes = struct { i: bool = false, m: bool = false, s: bool = false };

    pub fn init(allocator: std.mem.Allocator) Compiler {
        return initWithFlags(allocator, .{});
    }

    pub fn initWithFlags(allocator: std.mem.Allocator, flags: common.CompileFlags) Compiler {
        var nfa = NFA.init(allocator);
        nfa.max_states = max_nfa_states;
        return .{
            .nfa = nfa,
            .allocator = allocator,
            .flags = flags,
        };
    }

    /// A byte-mode compiler for a pattern with inline modifiers. The NFA is
    /// meant to run with `scopedModesFlags(flags)`: no case folding, no
    /// `dot_all`, multiline line anchors. Every literal and class is folded,
    /// every `.` is a byte set, and every `^`/`$` outside a multiline scope is
    /// a text anchor, according to `flags` and the modifiers around it.
    pub fn initScopedModes(allocator: std.mem.Allocator, flags: common.CompileFlags) Compiler {
        var self = initWithFlags(allocator, scopedModesFlags(flags));
        self.scoped_modes = true;
        self.modes = .{ .i = flags.case_insensitive, .m = flags.multiline, .s = flags.dot_all };
        return self;
    }

    /// The match-time flags an NFA from `initScopedModes` runs with.
    pub fn scopedModesFlags(flags: common.CompileFlags) common.CompileFlags {
        var out = flags;
        out.case_insensitive = false;
        out.dot_all = false;
        out.multiline = true;
        return out;
    }

    fn foldsCase(self: *const Compiler) bool {
        return if (self.scoped_modes) self.modes.i else self.flags.case_insensitive;
    }

    pub fn deinit(self: *Compiler) void {
        self.nfa.deinit();
    }

    /// Compile an AST into an NFA
    pub fn compile(self: *Compiler, tree: *ast.AST) !*NFA {
        self.has_captures = tree.capture_count > 0;
        const fragment = try self.compileNode(tree.root);

        // Set start state
        self.nfa.start_state = fragment.start;

        // Mark accept state
        try self.nfa.markAccepting(fragment.accept);

        return &self.nfa;
    }

    /// Compile a single AST node into an NFA fragment
    fn compileNode(self: *Compiler, node: *ast.Node) anyerror!Fragment {
        return switch (node.node_type) {
            .literal => try self.compileLiteral(node.data.literal),
            .any => try self.compileAny(),
            .concat => try self.compileConcat(node.data.concat),
            .alternation => try self.compileAlternation(node.data.alternation),
            .star => try self.compileStar(node.data.star.child, node.data.star.greedy),
            .plus => try self.compilePlus(node.data.plus.child, node.data.plus.greedy),
            .optional => try self.compileOptional(node.data.optional.child, node.data.optional.greedy),
            .repeat => try self.compileRepeat(node.data.repeat),
            .char_class => try self.compileCharClass(node.data.char_class),
            .group => try self.compileGroup(node.data.group),
            .anchor => try self.compileAnchor(node.data.anchor),
            .empty => try self.compileEmpty(),
            // A `class_set` of code-point ranges (e.g. `\s`, `\S`, `/v` Unicode
            // brackets) lowers to a UTF-8 byte automaton so it runs on the fast
            // byte engine; unrepresentable shapes are kept on the backtracker by
            // `requiresBacktracking`, so this only fires when lowerable.
            .class_set => try self.compileClassSet(node.data.class_set),
            // These features require backtracking engine
            .lookahead => try self.compileLiteralAssertion(node.data.lookahead, false),
            .lookbehind => try self.compileLiteralAssertion(node.data.lookbehind, true),
            .backref, .unicode_property => @import("errors.zig").RegexError.NotImplemented,
        };
    }

    fn compileLiteralAssertion(self: *Compiler, assertion: ast.Node.Assertion, behind: bool) !Fragment {
        if (!self.flags.ecmascript or self.flags.case_insensitive or self.flags.unicode or self.flags.unicode_sets)
            return RegexError.NotImplemented;
        var literal = fixedAsciiLiteral(assertion.child) orelse return RegexError.NotImplemented;
        literal.behind = behind;
        literal.positive = assertion.positive;
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();
        const owned = try self.allocator.create(LiteralAssertion);
        owned.* = literal;
        self.nfa.literal_assertions.append(self.allocator, owned) catch |err| {
            self.allocator.destroy(owned);
            return err;
        };
        try self.nfa.getState(start).addTransition(.{
            .transition_type = .literal_assertion,
            .to = accept,
            .data = .{ .literal_assertion = owned },
        });
        self.nfa.has_literal_assertions = true;
        return .{ .start = start, .accept = accept };
    }

    /// Compile a literal character
    /// ASCII-case-fold byte ranges: add each range's opposite-case letter span,
    /// so a folded class matched case-*sensitively* (`.matches`) accepts both
    /// cases. Lets case-insensitive patterns run on the byte NFA / lazy DFA
    /// instead of the per-position NFA. (`negated` is carried unchanged: folding
    /// the *set* and keeping the negation gives the correct `[^a]`→`[^aA]`.)
    fn caseFoldByteRanges(allocator: std.mem.Allocator, ranges: []const common.CharRange, negated: bool) !common.CharClass {
        var list: std.ArrayList(common.CharRange) = .empty;
        errdefer list.deinit(allocator);
        for (ranges) |r| {
            try list.append(allocator, r);
            const lo_a = @max(r.start, 'a');
            const hi_a = @min(r.end, 'z');
            if (lo_a <= hi_a) try list.append(allocator, .{ .start = lo_a - 'a' + 'A', .end = hi_a - 'a' + 'A' });
            const lo_b = @max(r.start, 'A');
            const hi_b = @min(r.end, 'Z');
            if (lo_b <= hi_b) try list.append(allocator, .{ .start = lo_b - 'A' + 'a', .end = hi_b - 'A' + 'a' });
        }
        return .{ .ranges = try list.toOwnedSlice(allocator), .negated = negated };
    }

    fn compileLiteral(self: *Compiler, c: u8) !Fragment {
        // Under `i`, an ASCII letter matches both cases — emit a folded class.
        if (self.foldsCase() and ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z'))) {
            const folded = try caseFoldByteRanges(self.allocator, &[_]common.CharRange{.{ .start = c, .end = c }}, false);
            defer self.allocator.free(folded.ranges);
            return self.compileCharClassValue(folded);
        }
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);
        try start_state.addTransition(Transition.char(c, accept));

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile any character (`.`) as a UTF-8 code-point automaton, matching
    /// `common.dotMatchLen` for valid UTF-8: one code point in `[0, max]` (max =
    /// `0x10FFFF` with the `u` flag, else `0xFFFF`), excluding the ECMAScript
    /// line terminators `\n \r    ` unless `dot_all`. This keeps `.` on
    /// the fast byte engine instead of forcing the whole pattern to backtrack.
    fn compileAny(self: *Compiler) !Fragment {
        // Byte mode: `.` is one byte (every engine reads `.any` as any byte but
        // `\n`, or any byte at all under `dot_all`).
        if (self.flags.bytes and self.scoped_modes) {
            const ranges = if (self.modes.s)
                &[_]common.CharRange{.{ .start = 0x00, .end = 0xff }}
            else
                &[_]common.CharRange{ .{ .start = 0x00, .end = '\n' - 1 }, .{ .start = '\n' + 1, .end = 0xff } };
            return self.compileCharClassValue(.{ .ranges = ranges, .negated = false });
        }
        if (self.flags.bytes) {
            const start = try self.nfa.addState();
            const accept = try self.nfa.addState();
            try self.nfa.getState(start).addTransition(Transition.any(accept));
            return Fragment{ .start = start, .accept = accept };
        }
        const max: u21 = if (self.flags.unicode or self.flags.unicode_sets) 0x10FFFF else 0xFFFF;
        const dot_all = if (self.scoped_modes) self.modes.s else self.flags.dot_all;
        if (dot_all) {
            const ranges = [_]ast.Node.CpRange{.{ .lo = 0, .hi = max }};
            return self.compileCodepointRanges(&ranges);
        }
        // [0, max] minus { 0x0A, 0x0D, 0x2028, 0x2029 }.
        var buf: [5]ast.Node.CpRange = undefined;
        var n: usize = 0;
        const cuts = [_]u21{ 0x0A, 0x0D, 0x2028, 0x2029 };
        var lo: u21 = 0;
        for (cuts) |cut| {
            if (cut > max) break;
            if (cut > lo) {
                buf[n] = .{ .lo = lo, .hi = cut - 1 };
                n += 1;
            }
            lo = cut + 1;
        }
        if (lo <= max) {
            buf[n] = .{ .lo = lo, .hi = max };
            n += 1;
        }
        return self.compileCodepointRanges(buf[0..n]);
    }

    /// Compile concatenation
    /// Compile a concatenation by walking its spine.
    ///
    /// A concatenation contributes no states of its own -- it only links one
    /// element's accept to the next element's start -- so chaining the elements
    /// of a whole sequence here builds exactly the automaton the pairwise
    /// recursion built, for either associativity, without one native frame per
    /// element. `/a{30000}/` written out longhand is an ordinary pattern that
    /// other engines compile, and it used to overflow the stack (#23).
    fn compileConcat(self: *Compiler, concat: ast.Node.Concat) !Fragment {
        var pending: std.ArrayList(*ast.Node) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, concat.right);
        try pending.append(self.allocator, concat.left);

        var start: ?StateId = null;
        var previous_accept: StateId = undefined;
        while (pending.pop()) |current| {
            if (current.node_type == .concat) {
                // Elements pop in source order; nesting inside an element still
                // recurses, which is bounded by how deep the pattern nests.
                try pending.append(self.allocator, current.data.concat.right);
                try pending.append(self.allocator, current.data.concat.left);
                continue;
            }
            const fragment = try self.compileNode(current);
            if (start == null) {
                start = fragment.start;
            } else {
                try self.nfa.getState(previous_accept).addTransition(Transition.epsilon(fragment.start));
            }
            previous_accept = fragment.accept;
        }

        return Fragment{ .start = start.?, .accept = previous_accept };
    }

    /// Compile an alternation by walking its spine.
    ///
    /// Unlike a concatenation, each `|` node contributes its own start/accept
    /// pair and clears the capture groups of the branch it skips, so the shape
    /// of the tree is observable. This evaluates the same tree bottom-up with an
    /// explicit stack -- identical states, transitions and branch order -- so a
    /// 15,000-branch alternation compiles in one native frame instead of one per
    /// branch (#23).
    fn compileAlternation(self: *Compiler, alt: ast.Node.Alternation) !Fragment {
        const Frame = struct { alt: ast.Node.Alternation, left: ?Fragment = null };
        var pending: std.ArrayList(Frame) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, .{ .alt = alt });

        // Carries a finished child fragment back to the frame that asked for it.
        var completed: ?Fragment = null;
        while (pending.items.len > 0) {
            const frame = &pending.items[pending.items.len - 1];
            if (frame.left == null) {
                if (completed) |child| {
                    frame.left = child;
                    completed = null;
                } else if (frame.alt.left.node_type == .alternation) {
                    try pending.append(self.allocator, .{ .alt = frame.alt.left.data.alternation });
                } else {
                    frame.left = try self.compileNode(frame.alt.left);
                }
                continue;
            }
            const right_frag = if (completed) |child| blk: {
                completed = null;
                break :blk child;
            } else if (frame.alt.right.node_type == .alternation) {
                try pending.append(self.allocator, .{ .alt = frame.alt.right.data.alternation });
                continue;
            } else try self.compileNode(frame.alt.right);
            const finished = try self.joinAlternation(frame.alt, frame.left.?, right_frag);
            _ = pending.pop();
            completed = finished;
        }
        return completed.?;
    }

    /// Join two compiled branches the way the pairwise recursion did: a fresh
    /// start and accept, the left branch preferred, and each branch clearing the
    /// captures of the one it skips.
    fn joinAlternation(self: *Compiler, alt: ast.Node.Alternation, left_frag: Fragment, right_frag: Fragment) !Fragment {
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        // Start state has epsilon transitions to both branches
        const start_state = self.nfa.getState(start);
        try self.addBranchTransition(start_state, left_frag.start, alt.right);
        try self.addBranchTransition(start_state, right_frag.start, alt.left);

        // Both branch accepts transition to final accept
        const left_accept = self.nfa.getState(left_frag.accept);
        try left_accept.addTransition(Transition.epsilon(accept));

        const right_accept = self.nfa.getState(right_frag.accept);
        try right_accept.addTransition(Transition.epsilon(accept));

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile Kleene star (*) or lazy star (*?)
    fn compileStar(self: *Compiler, child: *ast.Node, greedy: bool) !Fragment {
        const child_frag = try self.compileNode(child);

        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);
        const child_accept = self.nfa.getState(child_frag.accept);

        if (self.flags.ecmascript) {
            // Every iteration clears the atom's captures and may not match
            // the empty string (RepeatMatcher, 22.2.2.3.1).
            const loop = self.newLoop(child_accept);
            if (greedy) {
                try self.addIterationTransition(start_state, child_frag.start, child, loop);
                try start_state.addTransition(Transition.epsilon(accept));
                try self.addIterationTransition(child_accept, child_frag.start, child, loop);
                try child_accept.addTransition(Transition.epsilon(accept));
            } else {
                try start_state.addTransition(Transition.epsilon(accept));
                try self.addIterationTransition(start_state, child_frag.start, child, loop);
                try child_accept.addTransition(Transition.epsilon(accept));
                try self.addIterationTransition(child_accept, child_frag.start, child, loop);
            }
            return Fragment{ .start = start, .accept = accept };
        }

        if (greedy) {
            // Greedy: try to match first, then skip
            // Start can go to child or skip to accept
            try start_state.addTransition(Transition.epsilon(child_frag.start));
            try start_state.addTransition(Transition.epsilon(accept));
            // Child accept can loop back or go to final accept
            try child_accept.addTransition(Transition.epsilon(child_frag.start));
            try child_accept.addTransition(Transition.epsilon(accept));
        } else {
            // Lazy: try to skip first, then match
            // Start can skip to accept or go to child
            try start_state.addTransition(Transition.epsilon(accept));
            try start_state.addTransition(Transition.epsilon(child_frag.start));
            // Child accept can go to final accept or loop back
            try child_accept.addTransition(Transition.epsilon(accept));
            try child_accept.addTransition(Transition.epsilon(child_frag.start));
        }

        return Fragment{ .start = start, .accept = accept };
    }

    fn nodeCanMatchEmpty(node: *ast.Node) bool {
        return switch (node.node_type) {
            .empty, .anchor, .lookahead, .lookbehind, .star, .optional => true,
            .literal, .any, .char_class, .backref, .unicode_property, .class_set => false,
            .plus => nodeCanMatchEmpty(node.data.plus.child),
            .repeat => node.data.repeat.bounds.min == 0 or nodeCanMatchEmpty(node.data.repeat.child),
            .group => nodeCanMatchEmpty(node.data.group.child),
            .concat => blk: {
                var cur = node;
                while (cur.node_type == .concat) {
                    const step = ast.spine(cur);
                    if (!nodeCanMatchEmpty(step.side)) break :blk false;
                    cur = step.next;
                }
                break :blk nodeCanMatchEmpty(cur);
            },
            .alternation => blk: {
                var cur = node;
                while (cur.node_type == .alternation) {
                    const step = ast.spine(cur);
                    if (nodeCanMatchEmpty(step.side)) break :blk true;
                    cur = step.next;
                }
                break :blk nodeCanMatchEmpty(cur);
            },
        };
    }

    /// Compile plus (+) or lazy plus (+?)
    fn compilePlus(self: *Compiler, child: *ast.Node, greedy: bool) !Fragment {
        if (self.flags.ecmascript and nodeCanMatchEmpty(child)) {
            // Separate the mandatory first iteration from the star tail so an
            // empty first iteration does not collide in `visited` with the loop
            // back-edge at the same byte offset (e.g. /(?:|a)+/, /(?:a??)+/).
            const first = try self.compileNode(child);
            const tail = try self.compileStar(child, greedy);
            try self.nfa.getState(first.accept).addTransition(Transition.epsilon(tail.start));
            return Fragment{ .start = first.start, .accept = tail.accept };
        }

        const child_frag = try self.compileNode(child);

        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        // Start goes to child (at least one match required)
        const start_state = self.nfa.getState(start);
        try start_state.addTransition(Transition.epsilon(child_frag.start));

        const child_accept = self.nfa.getState(child_frag.accept);

        if (self.flags.ecmascript) {
            // The first iteration is mandatory; later ones clear the atom's
            // captures and may not match empty (RepeatMatcher, 22.2.2.3.1).
            const loop = self.newLoop(child_accept);
            if (greedy) {
                try self.addIterationTransition(child_accept, child_frag.start, child, loop);
                try child_accept.addTransition(Transition.epsilon(accept));
            } else {
                try child_accept.addTransition(Transition.epsilon(accept));
                try self.addIterationTransition(child_accept, child_frag.start, child, loop);
            }
            return Fragment{ .start = start, .accept = accept };
        }

        if (greedy) {
            // Greedy: try to loop back first, then accept
            try child_accept.addTransition(Transition.epsilon(child_frag.start));
            try child_accept.addTransition(Transition.epsilon(accept));
        } else {
            // Lazy: try to accept first, then loop back
            try child_accept.addTransition(Transition.epsilon(accept));
            try child_accept.addTransition(Transition.epsilon(child_frag.start));
        }

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile optional (?) or lazy optional (??)
    fn compileOptional(self: *Compiler, child: *ast.Node, greedy: bool) !Fragment {
        const child_frag = try self.compileNode(child);

        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);

        if (self.flags.ecmascript) {
            // `x?` is one non-mandatory iteration: entering it clears x's
            // captures and it may not match empty; skipping it keeps the
            // captures it found -- an expanded `x{m,n}`'s earlier copy set them
            // (RepeatMatcher, 22.2.2.3.1).
            const loop = self.newLoop(self.nfa.getState(child_frag.accept));
            if (greedy) {
                try self.addIterationTransition(start_state, child_frag.start, child, loop);
                try start_state.addTransition(Transition.epsilon(accept));
            } else {
                try start_state.addTransition(Transition.epsilon(accept));
                try self.addIterationTransition(start_state, child_frag.start, child, loop);
            }
            try self.nfa.getState(child_frag.accept).addTransition(Transition.epsilon(accept));
            return Fragment{ .start = start, .accept = accept };
        }

        if (greedy) {
            // Greedy: try to match first, then skip
            try start_state.addTransition(Transition.epsilon(child_frag.start));
            try self.addBranchTransition(start_state, accept, child);
        } else {
            // Lazy: try to skip first, then match
            try self.addBranchTransition(start_state, accept, child);
            try start_state.addTransition(Transition.epsilon(child_frag.start));
        }

        // Child accept goes to final accept
        const child_accept = self.nfa.getState(child_frag.accept);
        try child_accept.addTransition(Transition.epsilon(accept));

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile repetition {m,n} or lazy repetition {m,n}?
    fn compileRepeat(self: *Compiler, repeat: ast.Node.Repeat) !Fragment {
        // Implement {m,n} as m mandatory copies concatenated with (n-m) optional copies

        const min = repeat.bounds.min;
        const max = repeat.bounds.max;
        const greedy = repeat.greedy;

        // SECURITY: Defense-in-depth - prevent excessive state allocation
        // Parser should already limit quantifiers to 100,000, but check again
        const MAX_REPEAT_EXPANSION: usize = 10_000; // Conservative limit for actual NFA expansion
        if (max) |max_val| {
            if (max_val > MAX_REPEAT_EXPANSION) {
                return RegexError.PatternTooComplex;
            }
        }
        if (min > MAX_REPEAT_EXPANSION) {
            return RegexError.PatternTooComplex;
        }

        if (min == 0 and max == null) {
            // {0,} is equivalent to * or *?
            return self.compileStar(repeat.child, greedy);
        }

        if (min == 1 and max == null) {
            // {1,} is equivalent to + or +?
            return self.compilePlus(repeat.child, greedy);
        }

        // Handle min == 0 with bounded max: all copies are optional
        if (min == 0) {
            if (max) |max_val| {
                // {0,0}: matches empty string only
                if (max_val == 0) {
                    const start = try self.nfa.addState();
                    const accept = try self.nfa.addState();
                    const start_state = self.nfa.getState(start);
                    try start_state.addTransition(Transition.epsilon(accept));
                    return Fragment{ .start = start, .accept = accept };
                }

                // {0,n}: n optional copies
                if (try self.nestsOptionalCopies(repeat.child)) return self.compileNestedOptionals(repeat.child, max_val, greedy);
                var current_frag = try self.compileOptional(repeat.child, greedy);
                var i: usize = 1;
                while (i < max_val) : (i += 1) {
                    const opt_fragment = try self.compileOptional(repeat.child, greedy);
                    const accept_state = self.nfa.getState(current_frag.accept);
                    try accept_state.addTransition(Transition.epsilon(opt_fragment.start));
                    current_frag.accept = opt_fragment.accept;
                }
                return current_frag;
            }
        }

        // Build min required (mandatory) copies
        var current_frag = try self.compileNode(repeat.child);

        const iter_captures: ?[]usize = if (min > 1 and self.flags.ecmascript and self.has_captures)
            try self.captureIndicesIn(repeat.child)
        else
            null;
        defer if (iter_captures) |caps| self.allocator.free(caps);

        var i: usize = 1;
        while (i < min) : (i += 1) {
            const next_frag = try self.compileNode(repeat.child);
            const accept_state = self.nfa.getState(current_frag.accept);
            // ECMAScript clears the atom's captures at every iteration, the
            // mandatory ones included (RepeatMatcher, 22.2.2.3.1).
            if (iter_captures) |caps| {
                if (caps.len > 0) {
                    const dup = try self.nfa.allocator.dupe(usize, caps);
                    try accept_state.addTransition(Transition.epsilonClearing(next_frag.start, dup));
                } else {
                    try accept_state.addTransition(Transition.epsilon(next_frag.start));
                }
            } else {
                try accept_state.addTransition(Transition.epsilon(next_frag.start));
            }
            current_frag.accept = next_frag.accept;
        }

        if (max) |max_val| {
            // Add optional copies for the difference (max - min)
            const diff = max_val - min;
            if (diff > 0 and try self.nestsOptionalCopies(repeat.child)) {
                const tail = try self.compileNestedOptionals(repeat.child, diff, greedy);
                try self.nfa.getState(current_frag.accept).addTransition(Transition.epsilon(tail.start));
                current_frag.accept = tail.accept;
                return current_frag;
            }
            i = 0;
            while (i < diff) : (i += 1) {
                const opt_fragment = try self.compileOptional(repeat.child, greedy);
                const accept_state = self.nfa.getState(current_frag.accept);
                try accept_state.addTransition(Transition.epsilon(opt_fragment.start));
                current_frag.accept = opt_fragment.accept;
            }
        } else {
            // {min,} - unbounded: add a star after the mandatory copies
            const star_frag = try self.compileStar(repeat.child, greedy);
            const accept_state = self.nfa.getState(current_frag.accept);
            try accept_state.addTransition(Transition.epsilon(star_frag.start));
            current_frag.accept = star_frag.accept;
        }

        return current_frag;
    }

    /// Whether the optional copies of a bounded repeat of `atom` are nested
    /// (`x{0,3}` as `(?:x(?:x(?:x)?)?)?`) rather than chained (`x?x?x?`).
    /// Both match the same strings and, for a capture-free atom, report the
    /// same matches under any priority order, as RE2 and Rust's regex-syntax
    /// rewrite them. The chain lets every copy be skipped independently, so
    /// the closure after each copy holds every later copy: `.{0,256}` made
    /// each lazy-DFA state list hundreds of NFA states. ECMAScript keeps the
    /// chain, whose iterations carry RepeatMatcher's capture and empty-match
    /// rules, and so does an atom with captures, whose last iteration a
    /// capture reports.
    fn nestsOptionalCopies(self: *Compiler, atom: *ast.Node) !bool {
        if (self.flags.ecmascript) return true;
        const captures = try self.captureIndicesIn(atom);
        defer self.allocator.free(captures);
        return captures.len == 0;
    }

    /// `count` (at least 1) optional copies of `atom`, nested: each copy is
    /// followed by an optional rest, built from the innermost copy out. A
    /// greedy repeat tries the copy before skipping; a lazy one skips first.
    /// All levels share a single `accept` state. Under ECMAScript, each copy
    /// carries RepeatMatcher's capture-clearing & non-empty-iteration guard.
    fn compileNestedOptionals(self: *Compiler, atom: *ast.Node, count: usize, greedy: bool) !Fragment {
        const accept = try self.nfa.addState();
        var rest_start: StateId = accept;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const copy = try self.compileNode(atom);
            try self.nfa.getState(copy.accept).addTransition(Transition.epsilon(rest_start));
            const start = try self.nfa.addState();
            const start_state = self.nfa.getState(start);
            if (self.flags.ecmascript) {
                const loop = self.newLoop(self.nfa.getState(copy.accept));
                if (greedy) {
                    try self.addIterationTransition(start_state, copy.start, atom, loop);
                    try start_state.addTransition(Transition.epsilon(accept));
                } else {
                    try start_state.addTransition(Transition.epsilon(accept));
                    try self.addIterationTransition(start_state, copy.start, atom, loop);
                }
            } else if (greedy) {
                try start_state.addTransition(Transition.epsilon(copy.start));
                try start_state.addTransition(Transition.epsilon(accept));
            } else {
                try start_state.addTransition(Transition.epsilon(accept));
                try start_state.addTransition(Transition.epsilon(copy.start));
            }
            rest_start = start;
        }
        return .{ .start = rest_start, .accept = accept };
    }

    fn allAsciiRanges(ranges: []const common.CharRange) bool {
        for (ranges) |r| {
            if (r.end >= 0x80) return false;
        }
        return true;
    }

    /// Compile character class
    fn compileCharClass(self: *Compiler, char_class: common.CharClass) !Fragment {
        // In non-bytes (UTF-8) mode, a negated ASCII class (`[^a]`, `\D`, `\W`)
        // must match a full UTF-8 code point (e.g. 2-byte "é") rather than a
        // single raw byte. Lower its complement over [0, max] via UTF-8 ranges.
        if (!self.flags.bytes and char_class.negated and allAsciiRanges(char_class.ranges)) {
            const folded = if (self.foldsCase())
                try caseFoldByteRanges(self.allocator, char_class.ranges, true)
            else
                char_class;
            defer if (self.foldsCase()) self.allocator.free(folded.ranges);

            var excluded: [128]bool = @splat(false);
            for (folded.ranges) |r| {
                var b: usize = r.start;
                const top: usize = @min(@as(usize, r.end), 127);
                while (b <= top) : (b += 1) excluded[b] = true;
            }
            const max: u21 = if (!self.flags.ecmascript or self.flags.unicode or self.flags.unicode_sets) 0x10FFFF else 0xFFFF;
            var cp_ranges: [66]ast.Node.CpRange = undefined;
            var n: usize = 0;
            var cp: u21 = 0;
            while (cp < 128) {
                while (cp < 128 and excluded[cp]) cp += 1;
                if (cp >= 128) break;
                const lo = cp;
                while (cp < 128 and !excluded[cp]) cp += 1;
                cp_ranges[n] = .{ .lo = lo, .hi = cp - 1 };
                n += 1;
            }
            if (n > 0 and cp_ranges[n - 1].hi == 127) {
                cp_ranges[n - 1].hi = max;
            } else {
                cp_ranges[n] = .{ .lo = 0x80, .hi = max };
                n += 1;
            }
            return self.compileCodepointRanges(cp_ranges[0..n]);
        }

        // Under `i`, fold the class so it matches both cases case-sensitively.
        if (self.foldsCase()) {
            const folded = try caseFoldByteRanges(self.allocator, char_class.ranges, char_class.negated);
            defer self.allocator.free(folded.ranges);
            return self.compileCharClassValue(folded);
        }
        return self.compileCharClassValue(char_class);
    }

    fn compileCharClassValue(self: *Compiler, char_class: common.CharClass) !Fragment {
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);
        try start_state.addTransition(try Transition.charClass(self.nfa.allocator, char_class, accept));

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile a code-point `class_set` into a UTF-8 byte automaton: an
    /// alternation of byte-range sequences, one per range produced by the
    /// utf8-ranges decomposition. Each sequence is a chain of single-range
    /// `char_class` byte transitions, all sharing one start/accept pair. A set
    /// that matches nothing yields an (unreachable-accept) dead fragment.
    fn compileClassSet(self: *Compiler, set: *ast.Node.ClassSet) !Fragment {
        // Folding happens on the positive set before any complement (inside
        // toCodepointRanges), so negated classes stay correct under `i`.
        const ranges = (try utf8_class.toCodepointRanges(self.allocator, set, self.foldsCase())) orelse
            return RegexError.NotImplemented;
        defer self.allocator.free(ranges);
        return self.compileCodepointRanges(ranges);
    }

    /// Build a UTF-8 byte automaton accepting exactly the code points in
    /// `ranges`: an alternation of byte-range sequences (utf8-ranges
    /// decomposition), each a chain of single-range `char_class` byte
    /// transitions sharing one start/accept pair. An empty set yields an
    /// (unreachable-accept) dead fragment.
    fn compileCodepointRanges(self: *Compiler, ranges: []const ast.Node.CpRange) !Fragment {
        const seqs = try utf8_class.toUtf8Sequences(self.allocator, ranges);
        defer self.allocator.free(seqs);

        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        // Share common UTF-8 continuation suffix chains ([80..BF]^1..3 -> accept).
        // `cont_suffix[k]` is a state that accepts `k` continuation bytes then `accept`.
        var cont_suffix: [4]?StateId = .{ accept, null, null, null };

        for (seqs) |seq| {
            // Count trailing full continuation ranges [0x80..0xBF] (keeping at least
            // the leading byte separate so we emit at least one edge from `start`).
            var tail: usize = 0;
            while (tail + 1 < seq.len and tail < 3) : (tail += 1) {
                const br = seq.ranges[seq.len - 1 - tail];
                if (br.lo != 0x80 or br.hi != 0xBF) break;
            }
            // Lazily materialize the needed continuation suffix chain.
            var s: usize = 1;
            while (s <= tail) : (s += 1) {
                if (cont_suffix[s] == null) {
                    const st = try self.nfa.addState();
                    const cc = common.CharClass{
                        .ranges = &[_]common.CharRange{.{ .start = 0x80, .end = 0xBF }},
                        .negated = false,
                    };
                    try self.nfa.getState(st).addTransition(try Transition.charClass(self.nfa.allocator, cc, cont_suffix[s - 1].?));
                    cont_suffix[s] = st;
                }
            }

            const prefix_len = seq.len - tail;
            const target = cont_suffix[tail].?;
            var cur = start;
            var k: usize = 0;
            while (k < prefix_len) : (k += 1) {
                const dst = if (k + 1 == prefix_len) target else try self.nfa.addState();
                const br = seq.ranges[k];
                const cc = common.CharClass{
                    .ranges = &[_]common.CharRange{.{ .start = br.lo, .end = br.hi }},
                    .negated = false,
                };
                // `charClass` dupes the ranges, so the stack slice is fine here.
                try self.nfa.getState(cur).addTransition(try Transition.charClass(self.nfa.allocator, cc, dst));
                cur = dst;
            }
        }

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile capture group
    fn compileGroup(self: *Compiler, group: ast.Node.Group) !Fragment {
        const saved_modes = self.modes;
        if (self.scoped_modes) if (group.mod) |mod| {
            if (mod.i) |on| self.modes.i = on;
            if (mod.m) |on| self.modes.m = on;
            if (mod.s) |on| self.modes.s = on;
        };
        const child_frag = self.compileNode(group.child) catch |err| {
            self.modes = saved_modes;
            return err;
        };
        self.modes = saved_modes;

        if (group.capture_index) |capture_idx| {
            // Create new states to mark capture boundaries
            // This is needed for nested groups to work correctly
            const start = try self.nfa.addState();
            const accept = try self.nfa.addState();

            // Mark the new states with capture markers
            const start_state = self.nfa.getState(start);
            start_state.capture_start = capture_idx;
            try start_state.addTransition(Transition.epsilon(child_frag.start));

            // Connect child accept to our accept state
            const child_accept = self.nfa.getState(child_frag.accept);
            try child_accept.addTransition(Transition.epsilon(accept));

            const accept_state = self.nfa.getState(accept);
            accept_state.capture_end = capture_idx;

            return Fragment{ .start = start, .accept = accept };
        }

        return child_frag;
    }

    /// A new quantifier loop id, recorded on the state that ends one iteration.
    fn newLoop(self: *Compiler, iteration_end: *State) u32 {
        const loop = self.next_loop;
        self.next_loop += 1;
        iteration_end.loop_exit = loop;
        return loop;
    }

    /// An epsilon edge that starts an iteration of `atom`: it clears the
    /// atom's captures and, for a non-mandatory iteration, names its loop.
    /// Each edge owns its own index slice (`Transition.deinit` frees it).
    fn addIterationTransition(self: *Compiler, state: *State, to: StateId, atom: *ast.Node, loop: ?u32) !void {
        const captures = try self.captureIndicesIn(atom);
        var transition = if (captures.len == 0) blk: {
            self.allocator.free(captures);
            break :blk Transition.epsilon(to);
        } else Transition.epsilonClearing(to, captures);
        transition.enters_loop = loop;
        try state.addTransition(transition);
    }

    fn addBranchTransition(self: *Compiler, state: *State, to: StateId, skipped: *ast.Node) !void {
        if (!self.has_captures) {
            try state.addTransition(Transition.epsilon(to));
            return;
        }
        const captures = try self.captureIndicesIn(skipped);
        if (captures.len == 0) {
            self.allocator.free(captures);
            try state.addTransition(Transition.epsilon(to));
        } else {
            try state.addTransition(Transition.epsilonClearing(to, captures));
        }
    }

    fn captureIndicesIn(self: *Compiler, node: *ast.Node) ![]usize {
        var captures: std.ArrayList(usize) = .empty;
        errdefer captures.deinit(self.allocator);
        try self.collectCaptureIndices(node, &captures);
        return captures.toOwnedSlice(self.allocator);
    }

    /// Append the capture indices inside `node`, in source order.
    ///
    /// Walked with an explicit stack rather than recursively: this runs over a
    /// skipped alternation branch, which for a flat pattern is as deep as the
    /// pattern is long, and one native frame per element overflowed the stack
    /// on patterns other engines accept (#23).
    fn collectCaptureIndices(self: *Compiler, node: *ast.Node, captures: *std.ArrayList(usize)) !void {
        var pending: std.ArrayList(*ast.Node) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, node);
        // Children are pushed right-to-left, so they pop in source order and the
        // collected indices keep the order the recursive walk produced.
        while (pending.pop()) |current| switch (current.node_type) {
            .group => {
                const group = current.data.group;
                if (group.capture_index) |index| try captures.append(self.allocator, index);
                try pending.append(self.allocator, group.child);
            },
            .concat => {
                try pending.append(self.allocator, current.data.concat.right);
                try pending.append(self.allocator, current.data.concat.left);
            },
            .alternation => {
                try pending.append(self.allocator, current.data.alternation.right);
                try pending.append(self.allocator, current.data.alternation.left);
            },
            .star => try pending.append(self.allocator, current.data.star.child),
            .plus => try pending.append(self.allocator, current.data.plus.child),
            .optional => try pending.append(self.allocator, current.data.optional.child),
            .repeat => try pending.append(self.allocator, current.data.repeat.child),
            .lookahead => try pending.append(self.allocator, current.data.lookahead.child),
            .lookbehind => try pending.append(self.allocator, current.data.lookbehind.child),
            else => {},
        };
    }

    /// Compile anchor
    fn compileAnchor(self: *Compiler, anchor: ast.AnchorType) !Fragment {
        // With scoped modes the NFA runs multiline, so a line anchor outside
        // a multiline scope becomes the text anchor it means there.
        const anchor_type: ast.AnchorType = if (self.scoped_modes and !self.modes.m) switch (anchor) {
            .start_line => .start_text,
            .end_line => .end_text,
            else => anchor,
        } else anchor;
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);
        try start_state.addTransition(Transition.anchor(anchor_type, accept));

        return Fragment{ .start = start, .accept = accept };
    }

    /// Compile empty node
    fn compileEmpty(self: *Compiler) !Fragment {
        const start = try self.nfa.addState();
        const accept = try self.nfa.addState();

        const start_state = self.nfa.getState(start);
        try start_state.addTransition(Transition.epsilon(accept));

        return Fragment{ .start = start, .accept = accept };
    }
};

test "compile literal" {
    const allocator = std.testing.allocator;
    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    const span = common.Span.init(0, 1);
    const node = try ast.Node.createLiteral(allocator, 'a', span);
    defer allocator.destroy(node);

    const frag = try compiler.compileLiteral('a');
    try std.testing.expect(frag.start != frag.accept);
}

test "compile concatenation" {
    const allocator = std.testing.allocator;
    var parser = try @import("parser.zig").Parser.init(allocator, "ab");
    var tree = try parser.parse();
    defer tree.deinit();

    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    _ = try compiler.compile(&tree);
    try std.testing.expect(compiler.nfa.states.items.len > 0);
}

test "compile alternation" {
    const allocator = std.testing.allocator;
    var parser = try @import("parser.zig").Parser.init(allocator, "a|b");
    var tree = try parser.parse();
    defer tree.deinit();

    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    _ = try compiler.compile(&tree);
    try std.testing.expect(compiler.nfa.states.items.len > 0);
}

test "compile star" {
    const allocator = std.testing.allocator;
    var parser = try @import("parser.zig").Parser.init(allocator, "a*");
    var tree = try parser.parse();
    defer tree.deinit();

    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    _ = try compiler.compile(&tree);
    try std.testing.expect(compiler.nfa.states.items.len > 0);
}

test "compiler: repeat expansion limit" {
    const allocator = std.testing.allocator;

    // Pattern with quantifier exceeding MAX_REPEAT_EXPANSION (10,000)
    // Parser allows up to 100,000, but compiler should reject > 10,000
    var parser = try @import("parser.zig").Parser.init(allocator, "a{50000}");
    var tree = try parser.parse();
    defer tree.deinit();

    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    const result = compiler.compile(&tree);
    try std.testing.expectError(RegexError.PatternTooComplex, result);
}

test "compiler: acceptable repeat expansion" {
    const allocator = std.testing.allocator;

    // Pattern with quantifier within MAX_REPEAT_EXPANSION
    var parser = try @import("parser.zig").Parser.init(allocator, "a{100}");
    var tree = try parser.parse();
    defer tree.deinit();

    var compiler = Compiler.init(allocator);
    defer compiler.deinit();

    _ = try compiler.compile(&tree);
    try std.testing.expect(compiler.nfa.states.items.len > 0);
}

fn literalPredicateAllocationWitness(allocator: std.mem.Allocator) !void {
    var parser = try @import("parser.zig").Parser.init(allocator, "(?<=pre)(a+)(?=!)");
    var tree = try parser.parse();
    defer tree.deinit();
    var compiled = Compiler.initWithFlags(allocator, .{ .ecmascript = true });
    defer compiled.deinit();
    _ = try compiled.compile(&tree);
    try std.testing.expectEqual(@as(usize, 2), compiled.nfa.literal_assertions.items.len);
}

test "compiler: literal predicates retain compact transitions and free failed allocations" {
    try std.testing.expect(@sizeOf(Transition) <= 72);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, literalPredicateAllocationWitness, .{});
}
