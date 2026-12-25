const std = @import("std");

/// Zig Regex Library
///
/// A modern, performant regular expression library for Zig with zero external dependencies.
/// This library implements Thompson NFA construction for efficient pattern matching.
///
/// Example usage:
/// ```zig
/// const Regex = @import("regex").Regex;
/// var regex = try Regex.compile(allocator, "\\d+");
/// defer regex.deinit();
/// if (try regex.find("abc123")) |match| {
///     std.debug.print("Found: {s}\n", .{match.slice});
/// }
/// ```

// Public API exports
pub const Regex = @import("regex.zig").Regex;
pub const Match = @import("regex.zig").Match;
pub const RegexError = @import("errors.zig").RegexError;
pub const CompileErrorReason = @import("errors.zig").CompileErrorReason;
pub const ErrorContext = @import("errors.zig").ErrorContext;
pub const ErrorHelper = @import("errors.zig").ErrorHelper;

// Flat, relocatable programs and the allocation-free matcher
pub const program = @import("program.zig");
pub const Program = program.Program;
pub const Scratch = program.Scratch;
// Bounded-backtracking programs: serialisable, allocation-free and
// step-budgeted, for backreferences, lookaround and atomic groups
pub const bt = @import("bt.zig");

// Required literal factors for prefilters
pub const factors = @import("factors.zig");
pub const requiredFactors = factors.requiredFactors;

// Performance and debugging
pub const Profiler = @import("profiling.zig").Profiler;
pub const ScopedTimer = @import("profiling.zig").ScopedTimer;

// Thread safety
pub const thread_safety = @import("thread_safety.zig");
pub const SharedRegex = @import("thread_safety.zig").SharedRegex(Regex);
pub const RegexCache = @import("thread_safety.zig").RegexCache(Regex);

// Builder API and pattern composition
pub const Builder = @import("builder.zig").Builder;
pub const Patterns = @import("builder.zig").Patterns;
pub const Composer = @import("builder.zig").Composer;

// Linting and analysis
pub const Lint = @import("lint.zig").Lint;
pub const ComplexityAnalyzer = @import("lint.zig").ComplexityAnalyzer;

// Macro system
pub const macros = @import("macros.zig");
pub const MacroRegistry = @import("macros.zig").MacroRegistry;
pub const CommonMacros = @import("macros.zig").CommonMacros;

// AST optimization and visualization
pub const ASTOptimizer = @import("ast_optimizer.zig").ASTOptimizer;
pub const PrettyPrinter = @import("pretty_print.zig").PrettyPrinter;
pub const ASTStats = @import("pretty_print.zig").ASTStats;

// NFA optimization and visualization
pub const NFAOptimizer = @import("nfa_optimizer.zig").NFAOptimizer;
pub const NFAVisualizer = @import("nfa_optimizer.zig").NFAVisualizer;

// Advanced features - Named captures, Unicode, Conditionals, Atomic groups, Possessive quantifiers
pub const named_captures = @import("named_captures.zig");
pub const NamedCaptureRegistry = @import("named_captures.zig").NamedCaptureRegistry;
pub const NamedMatch = @import("named_captures.zig").NamedMatch;

pub const unicode = @import("unicode.zig");
pub const UnicodeProperty = @import("unicode.zig").UnicodeProperty;

pub const advanced = @import("advanced_features.zig");
pub const AtomicGroupNode = @import("advanced_features.zig").AtomicGroupNode;
pub const ConditionalNode = @import("advanced_features.zig").ConditionalNode;
pub const PossessiveQuantifier = @import("advanced_features.zig").PossessiveQuantifier;

// Security - Pattern analysis and vulnerability detection
pub const pattern_analyzer = @import("pattern_analyzer.zig");
pub const PatternAnalyzer = @import("pattern_analyzer.zig").PatternAnalyzer;
pub const AnalysisResult = @import("pattern_analyzer.zig").AnalysisResult;
pub const RiskLevel = @import("pattern_analyzer.zig").RiskLevel;
pub const analyzePattern = @import("pattern_analyzer.zig").analyzePattern;
pub const analyzeAndValidate = @import("pattern_analyzer.zig").analyzeAndValidate;

// Multi-literal search (Teddy, Aho-Corasick, sampled Bloom prefilter)
pub const literals = @import("literals/root.zig");

// C FFI
pub const c_api = @import("c_api.zig");

// Internal modules (for advanced users and debugging)
pub const common = @import("common.zig");
pub const parser = @import("parser.zig");
pub const compiler = @import("compiler.zig");
pub const vm = @import("vm.zig");
pub const utf8_class = @import("utf8_class.zig");
pub const optimizer = @import("optimizer.zig");
pub const reverse = @import("reverse.zig");
pub const debug = @import("debug.zig");
pub const profiling = @import("profiling.zig");

/// The version in build.zig.zon, handed over by build.zig.
pub const version = std.SemanticVersion.parse(@import("build_options").version) catch unreachable;

test {
    // Run all tests from imported modules
    std.testing.refAllDecls(@This());
}
