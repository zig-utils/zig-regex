const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const install_benchmarks = b.option(
        bool,
        "install-benchmarks",
        "Install host-specific benchmark executables with the default artifacts",
    ) orelse false;
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("regex", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The version lives in build.zig.zon only; `regex.version`, the CLI and the
    // C API read it from here.
    const build_options = b.addOptions();
    build_options.addOption([:0]const u8, "version", @import("build.zig.zon").version);
    mod.addOptions("build_options", build_options);

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // business logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "regex",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "regex" is the name you will use in your source code to
                // import this module (e.g. `@import("regex")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "regex", .module = mod },
            },
        }),
    });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    const run_arg = b.option([]const u8, "run-arg", "Pass one argument to the run executable") orelse null;
    if (run_arg) |arg| run_cmd.addArg(arg);

    // Creates an executable that will run `test` blocks from src/root.zig.
    // Use an isolated module so linking libc for c_api.zig tests does not
    // mutate the exported library module `mod`.
    const mod_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    mod_tests.root_module.addOptions("build_options", build_options);

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // Add additional test files
    const case_insensitive_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/case_insensitive.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_case_insensitive_tests = b.addRunArtifact(case_insensitive_tests);

    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);

    const posix_classes_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/posix_classes.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_posix_classes_tests = b.addRunArtifact(posix_classes_tests);

    const backreferences_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/backreferences.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_backreferences_tests = b.addRunArtifact(backreferences_tests);

    const iterator_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/iterator.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_iterator_tests = b.addRunArtifact(iterator_tests);

    const non_capturing_groups_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/non_capturing_groups.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_non_capturing_groups_tests = b.addRunArtifact(non_capturing_groups_tests);

    const utf8_unicode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/utf8_unicode.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_utf8_unicode_tests = b.addRunArtifact(utf8_unicode_tests);

    const thread_safety_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/thread_safety.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_thread_safety_tests = b.addRunArtifact(thread_safety_tests);

    const string_anchors_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/string_anchors.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_string_anchors_tests = b.addRunArtifact(string_anchors_tests);

    const anchored_search_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/anchored_search.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_anchored_search_tests = b.addRunArtifact(anchored_search_tests);

    const differential_fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/differential_fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_differential_fuzz_tests = b.addRunArtifact(differential_fuzz_tests);

    const random_fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/random_fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_random_fuzz_tests = b.addRunArtifact(random_fuzz_tests);

    const multiline_dotall_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/multiline_dotall.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_multiline_dotall_tests = b.addRunArtifact(multiline_dotall_tests);

    const bytes_mode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bytes_mode.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_bytes_mode_tests = b.addRunArtifact(bytes_mode_tests);

    const program_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/program.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_program_tests = b.addRunArtifact(program_tests);

    const bt_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bt.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_bt_tests = b.addRunArtifact(bt_tests);

    const factors_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/factors.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_factors_tests = b.addRunArtifact(factors_tests);

    const lazy_quantifiers_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lazy_quantifiers.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_lazy_quantifiers_tests = b.addRunArtifact(lazy_quantifiers_tests);

    const named_captures_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/named_captures.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_named_captures_tests = b.addRunArtifact(named_captures_tests);

    const comprehensive_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/comprehensive.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_comprehensive_tests = b.addRunArtifact(comprehensive_tests);

    const edge_cases_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/edge_cases.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_edge_cases_tests = b.addRunArtifact(edge_cases_tests);

    const lookahead_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lookahead.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_lookahead_tests = b.addRunArtifact(lookahead_tests);

    const lookbehind_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lookbehind.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_lookbehind_tests = b.addRunArtifact(lookbehind_tests);

    const quantifiers_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/quantifiers.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_quantifiers_tests = b.addRunArtifact(quantifiers_tests);

    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);

    const benchmark_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "regex", .module = mod },
        },
    });
    const benchmarks_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/benchmarks.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
                .{ .name = "benchmark", .module = benchmark_mod },
            },
        }),
    });
    benchmarks_tests.root_module.link_libc = true;
    const run_benchmarks_tests = b.addRunArtifact(benchmarks_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_case_insensitive_tests.step);
    test_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_posix_classes_tests.step);
    test_step.dependOn(&run_backreferences_tests.step);
    test_step.dependOn(&run_iterator_tests.step);
    test_step.dependOn(&run_non_capturing_groups_tests.step);
    test_step.dependOn(&run_utf8_unicode_tests.step);
    test_step.dependOn(&run_thread_safety_tests.step);
    test_step.dependOn(&run_string_anchors_tests.step);
    test_step.dependOn(&run_anchored_search_tests.step);
    test_step.dependOn(&run_differential_fuzz_tests.step);
    test_step.dependOn(&run_random_fuzz_tests.step);
    test_step.dependOn(&run_multiline_dotall_tests.step);
    test_step.dependOn(&run_named_captures_tests.step);
    test_step.dependOn(&run_lazy_quantifiers_tests.step);
    test_step.dependOn(&run_bytes_mode_tests.step);
    test_step.dependOn(&run_program_tests.step);
    test_step.dependOn(&run_bt_tests.step);
    test_step.dependOn(&run_factors_tests.step);
    test_step.dependOn(&run_comprehensive_tests.step);
    test_step.dependOn(&run_edge_cases_tests.step);
    test_step.dependOn(&run_lookahead_tests.step);
    test_step.dependOn(&run_lookbehind_tests.step);
    test_step.dependOn(&run_quantifiers_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);
    test_step.dependOn(&run_benchmarks_tests.step);

    // Bounded developer/consumer gate that excludes fuzz, stress, and benchmark
    // suites. The full `test` step remains the issue-boundary qualification gate.
    const test_core_step = b.step("test-core", "Run bounded core correctness tests");
    test_core_step.dependOn(&run_mod_tests.step);
    test_core_step.dependOn(&run_exe_tests.step);
    test_core_step.dependOn(&run_case_insensitive_tests.step);
    test_core_step.dependOn(&run_integration_tests.step);
    test_core_step.dependOn(&run_posix_classes_tests.step);
    test_core_step.dependOn(&run_backreferences_tests.step);
    test_core_step.dependOn(&run_iterator_tests.step);
    test_core_step.dependOn(&run_non_capturing_groups_tests.step);
    test_core_step.dependOn(&run_utf8_unicode_tests.step);
    test_core_step.dependOn(&run_thread_safety_tests.step);
    test_core_step.dependOn(&run_string_anchors_tests.step);
    test_core_step.dependOn(&run_anchored_search_tests.step);
    test_core_step.dependOn(&run_multiline_dotall_tests.step);
    test_core_step.dependOn(&run_named_captures_tests.step);
    test_core_step.dependOn(&run_lazy_quantifiers_tests.step);
    test_core_step.dependOn(&run_bytes_mode_tests.step);
    test_core_step.dependOn(&run_comprehensive_tests.step);
    test_core_step.dependOn(&run_edge_cases_tests.step);
    test_core_step.dependOn(&run_lookahead_tests.step);
    test_core_step.dependOn(&run_lookbehind_tests.step);
    test_core_step.dependOn(&run_quantifiers_tests.step);

    test_core_step.dependOn(&run_program_tests.step);
    test_core_step.dependOn(&run_bt_tests.step);
    test_core_step.dependOn(&run_factors_tests.step);

    const bytes_mode_step = b.step("test-bytes", "Run byte-mode compilation tests");
    bytes_mode_step.dependOn(&run_bytes_mode_tests.step);

    const program_step = b.step("test-program", "Run flat program and scratch matcher tests");
    program_step.dependOn(&run_program_tests.step);

    const bt_step = b.step("test-bt", "Run bounded-backtracking program tests");
    bt_step.dependOn(&run_bt_tests.step);

    const factors_step = b.step("test-factors", "Run required literal factor tests");
    factors_step.dependOn(&run_factors_tests.step);

    // Regression tests for specific fixes
    const regression_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/regression.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    // The findAll-quadratic regression test uses libc's monotonic clock for a
    // time bound (Zig 0.16 std.time has no Timer/nanoTimestamp).
    regression_tests.root_module.link_libc = true;
    const run_regression_tests = b.addRunArtifact(regression_tests);
    test_step.dependOn(&run_regression_tests.step);
    test_core_step.dependOn(&run_regression_tests.step);

    // Stress and edge case tests
    const stress_edge_cases_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/stress_edge_cases.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_stress_edge_cases_tests = b.addRunArtifact(stress_edge_cases_tests);
    test_step.dependOn(&run_stress_edge_cases_tests.step);

    // Advanced feature edge cases
    const advanced_edge_cases_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/advanced_edge_cases.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_advanced_edge_cases_tests = b.addRunArtifact(advanced_edge_cases_tests);
    test_step.dependOn(&run_advanced_edge_cases_tests.step);
    test_core_step.dependOn(&run_advanced_edge_cases_tests.step);

    // Parser and compiler edge cases
    const parser_compiler_edge_cases_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parser_compiler_edge_cases.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_parser_compiler_edge_cases_tests = b.addRunArtifact(parser_compiler_edge_cases_tests);
    test_step.dependOn(&run_parser_compiler_edge_cases_tests.step);
    test_core_step.dependOn(&run_parser_compiler_edge_cases_tests.step);

    // Inline flag groups / scoped modifiers (issue #9)
    const inline_modifiers_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/inline_modifiers.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    const run_inline_modifiers_tests = b.addRunArtifact(inline_modifiers_tests);
    test_step.dependOn(&run_inline_modifiers_tests.step);
    test_core_step.dependOn(&run_inline_modifiers_tests.step);

    addCApi(b, target, optimize, build_options, test_step, test_core_step);
    addLiterals(b, target, optimize, mod, test_step, test_core_step, install_benchmarks);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.

    // Add example executable
    const example = b.addExecutable(.{
        .name = "basic_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/basic.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(example);

    const example_run = b.addRunArtifact(example);
    const example_step = b.step("example", "Run the basic example");
    example_step.dependOn(&example_run.step);

    addBenchSuite(b, target, optimize, mod, test_step, install_benchmarks);

    // Regex API micro-benchmarks (compile once, many small matches).
    const basic_bench = b.addExecutable(.{
        .name = "basic_benchmarks",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/basic.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    if (install_benchmarks) b.installArtifact(basic_bench);
    const basic_bench_step = b.step("bench-basic", "Run Regex API micro-benchmarks");
    basic_bench_step.dependOn(&b.addRunArtifact(basic_bench).step);

    // The zig-regex half of benchmarks/pcre2/diff.sh (leftmost-first
    // programs against PCRE2). ReleaseSafe: a differential run should trip
    // safety checks, not skip them.
    const pcre2_diff = b.addExecutable(.{
        .name = "pcre2_diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/pcre2/diff.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    if (install_benchmarks) b.installArtifact(pcre2_diff);

    // Add prefix optimization benchmark executable
    const prefix_bench = b.addExecutable(.{
        .name = "prefix_benchmarks",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/prefix_optimization.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    if (install_benchmarks) b.installArtifact(prefix_bench);

    const prefix_bench_run = b.addRunArtifact(prefix_bench);
    const prefix_bench_step = b.step("bench-prefix", "Run prefix optimization benchmarks");
    prefix_bench_step.dependOn(&prefix_bench_run.step);

    // findAll throughput benchmark (issue #10) — also the head-to-head program
    // used by benchmarks/compare.sh against the Rust regex crate.
    const findall_bench = b.addExecutable(.{
        .name = "findall_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/findall_throughput.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    // clock_gettime for monotonic timing.
    findall_bench.root_module.link_libc = true;
    if (install_benchmarks) b.installArtifact(findall_bench);

    const findall_bench_run = b.addRunArtifact(findall_bench);
    const findall_bench_arg = b.option([]const u8, "findall-bench-arg", "Pass one argument to the findAll benchmark") orelse null;
    if (findall_bench_arg) |arg| findall_bench_run.addArg(arg);
    const findall_bench_step = b.step("bench-findall", "Run findAll throughput benchmark (issue #10)");
    findall_bench_step.dependOn(&findall_bench_run.step);

    const scratch_bench = b.addExecutable(.{
        .name = "scratch_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/scratch_matcher.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    // clock_gettime for monotonic timing.
    scratch_bench.root_module.link_libc = true;
    if (install_benchmarks) b.installArtifact(scratch_bench);
    const scratch_bench_step = b.step("bench-scratch", "Compare the allocation-free Program/Scratch matcher with Regex.Matcher");
    scratch_bench_step.dependOn(&b.addRunArtifact(scratch_bench).step);

    // `zg` — ripgrep-style grep used to reproduce the issue #10 benchmarks
    // (multi-file corpus and single large file) head to head against `rg`.
    const zg = b.addExecutable(.{
        .name = "zg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/zg.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    if (install_benchmarks) b.installArtifact(zg);

    const line_count_bench = b.addExecutable(.{
        .name = "line_count_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/line_count_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    line_count_bench.root_module.link_libc = true;
    if (install_benchmarks) b.installArtifact(line_count_bench);

    // Add debug visualization example
    const debug_example = b.addExecutable(.{
        .name = "debug_visualization",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/debug_visualization.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(debug_example);

    const debug_example_run = b.addRunArtifact(debug_example);
    const debug_example_step = b.step("debug-example", "Run debug and visualization examples");
    debug_example_step.dependOn(&debug_example_run.step);

    // Add error handling example
    const error_example = b.addExecutable(.{
        .name = "error_handling",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/error_handling.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(error_example);

    const error_example_run = b.addRunArtifact(error_example);
    const error_example_step = b.step("error-example", "Run error handling examples");
    error_example_step.dependOn(&error_example_run.step);

    // Add profiling example
    const profiling_example = b.addExecutable(.{
        .name = "profiling_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/profiling_example.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(profiling_example);

    const profiling_example_run = b.addRunArtifact(profiling_example);
    const profiling_example_step = b.step("profiling-example", "Run profiling examples");
    profiling_example_step.dependOn(&profiling_example_run.step);

    // Add thread safety example
    const thread_safety_example = b.addExecutable(.{
        .name = "thread_safety_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/thread_safety.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(thread_safety_example);

    const thread_safety_example_run = b.addRunArtifact(thread_safety_example);
    const thread_safety_example_step = b.step("thread-safety-example", "Run thread safety examples");
    thread_safety_example_step.dependOn(&thread_safety_example_run.step);

    // Add advanced features example
    const advanced_example = b.addExecutable(.{
        .name = "advanced_features",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/advanced_features.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "regex", .module = mod },
            },
        }),
    });
    b.installArtifact(advanced_example);

    const advanced_example_run = b.addRunArtifact(advanced_example);
    const advanced_example_step = b.step("advanced-example", "Run advanced features examples");
    advanced_example_step.dependOn(&advanced_example_run.step);
}

/// The multi-literal engines in src/literals: a fast `test-literals` loop, the
/// differential suite (part of `test`), and the `bench-literals` benchmark.
/// The unit tests in src/literals also run inside the root module's tests.
fn addLiterals(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mod: *std.Build.Module,
    test_step: *std.Build.Step,
    test_core_step: *std.Build.Step,
    install_benchmarks: bool,
) void {
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/literals/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const diff_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/literals.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    const run_diff_tests = b.addRunArtifact(diff_tests);

    const step = b.step("test-literals", "Run the multi-literal engine tests");
    step.dependOn(&run_unit_tests.step);
    step.dependOn(&run_diff_tests.step);
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_diff_tests.step);
    test_core_step.dependOn(&run_unit_tests.step);
    test_core_step.dependOn(&run_diff_tests.step);

    const bench = b.addExecutable(.{
        .name = "literals_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/literals.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    bench.root_module.link_libc = true;
    if (install_benchmarks) b.installArtifact(bench);
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    const bench_step = b.step("bench-literals", "Run the multi-literal engine benchmarks");
    bench_step.dependOn(&bench_run.step);
}

/// `zig build bench`: the suite behind docs/BENCHMARKS.md (multi-literal
/// matchers with external-process memory sampling, and byte-mode regex
/// programs). Its zig-benchmarks dependency is lazy and only resolved when
/// this package is the root build, so consumers never fetch it.
fn addBenchSuite(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mod: *std.Build.Module,
    test_step: *std.Build.Step,
    install_benchmarks: bool,
) void {
    // The generators are plain std code: test them with everything else.
    const gen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/suite/gen.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gen_tests).step);

    // The CRS benchmark behind benchmarks/crs/compare.sh. It needs a CRS
    // checkout at run time, so it is installed, not run, by the build.
    const crs_bench = b.addExecutable(.{
        .name = "bench_crs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/crs/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "regex", .module = mod }},
        }),
    });
    if (install_benchmarks) b.installArtifact(crs_bench);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/crs/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "regex", .module = mod }},
    }) })).step);

    const bench_step = b.step("bench", "Run the benchmark suite behind docs/BENCHMARKS.md");
    if (!b.isRoot()) return;
    const bench_dep = b.lazyDependency("bench", .{ .target = target, .optimize = .ReleaseFast }) orelse return;
    const suite = b.addExecutable(.{
        .name = "bench_suite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/suite/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "regex", .module = mod },
                .{ .name = "process", .module = bench_dep.module("process") },
            },
        }),
    });
    if (install_benchmarks) b.installArtifact(suite);
    const run = b.addRunArtifact(suite);
    run.addPassthruArgs();
    bench_step.dependOn(&run.step);
}

/// `zig build lib` and `zig build wasm`: src/c_api.zig as a static and a shared
/// library with its header, and as a WebAssembly module.
fn addCApi(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
    test_step: *std.Build.Step,
    test_core_step: *std.Build.Step,
) void {
    const lib_step = b.step("lib", "Build the C libraries and install their header");
    var static: *std.Build.Step.Compile = undefined;
    for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
        const lib = b.addLibrary(.{
            .name = "zig_regex",
            .linkage = linkage,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/c_api.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                // Other linkers put the static library into executables that
                // are position independent, and bring no compiler-rt.
                .pic = true,
            }),
        });
        lib.bundle_compiler_rt = true;
        lib.root_module.addOptions("build_options", build_options);
        lib.installHeader(b.path("src/zig_regex.h"), "zig_regex.h");
        lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
        if (linkage == .static) static = lib;
    }

    // Compiles the header as C and calls the library through it.
    const c_test = b.addExecutable(.{
        .name = "c_api_test",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    c_test.root_module.addCSourceFile(.{ .file = b.path("tests/c_api.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror", "-pedantic" } });
    c_test.root_module.linkLibrary(static);
    const run_c_test = b.addRunArtifact(c_test);
    run_c_test.expectExitCode(0);
    test_step.dependOn(&run_c_test.step);
    test_core_step.dependOn(&run_c_test.step);

    const wasm = b.addExecutable(.{
        .name = "zig_regex",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    wasm.root_module.addOptions("build_options", build_options);
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const wasm_step = b.step("wasm", "Build the C API as a WebAssembly module");
    wasm_step.dependOn(&b.addInstallArtifact(wasm, .{ .dest_dir = .{ .override = .lib } }).step);
}
