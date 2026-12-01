// SPDX-License-Identifier: EPL-2.0
//! TreeWalk — evaluate the Node tree by recursive descent.
//!
//! This is the simplest possible interpreter. It is also the
//! differential oracle the bytecode VM (`vm.zig`) is checked against:
//! `Evaluator.compare` runs both backends over the same source and
//! requires bit-for-bit identical Values (dual-backend verification,
//! ADR-0005 / ADR-0022).
//!
//! ### Scope
//!
//! - Constants / locals / vars.
//! - Special forms: def, if, do, quote, fn*, let*, letfn*, loop*,
//!   recur, binding, try/throw, in-ns/ns/require.
//! - Function call: dispatched through `Runtime.vtable.callFn`, which
//!   `installVTable(rt)` populates with `treeWalkCall` from this file.
//!   Multi-arity dispatch, closures over locals, deftype/protocol/
//!   multimethod dispatch, and interop are all handled here.
//! - Built-ins: `Value.builtin_fn` invoked directly via the
//!   `dispatch.BuiltinFn` signature.
//!
//! ### Function representation
//!
//! `Function` is a heap-allocated struct wrapped in a NaN-boxed
//! `.fn_val` Value. A fn nested inside `let*` / `fn*` snapshots its
//! enclosing locals into `closure_bindings` at allocation time and
//! replays them on every call; top-level fns capture nothing.
//!
//! ### Locals
//!
//! Every call frame uses a fixed-size 256-slot stack array. A future
//! pass may tighten this to the analyser-known frame size.

const std = @import("std");
const root_set = @import("../../runtime/gc/root_set.zig");
const Value = @import("../../runtime/value/value.zig").Value;
const HeapHeader = @import("../../runtime/value/value.zig").HeapHeader;
const Runtime = @import("../../runtime/runtime.zig").Runtime;
const eval_budget_mod = @import("../../runtime/concurrency/eval_budget.zig");
const runtime_thread = @import("../../runtime/concurrency/runtime_thread.zig");
const env_mod = @import("../../runtime/env.zig");
const Env = env_mod.Env;
const Var = env_mod.Var;
const error_mod = @import("../../runtime/error/info.zig");
const print_mod = @import("../../runtime/print.zig");
const error_catalog = @import("../../runtime/error/catalog.zig");
const lookup_mod = @import("../../runtime/collection/lookup.zig");
const host_class = @import("../../runtime/error/host_class.zig");
const vector_collection = @import("../../runtime/collection/vector.zig");
const map_collection = @import("../../runtime/collection/map.zig");
const ex_info_collection = @import("../../runtime/collection/ex_info.zig");
const keyword_mod = @import("../../runtime/keyword.zig");
const set_collection = @import("../../runtime/collection/set.zig");
const list_mod = @import("../../runtime/collection/list.zig");
const multimethod_mod = @import("../../runtime/multimethod.zig");
const protocol_mod = @import("../../runtime/protocol.zig");
const symbol_mod = @import("../../runtime/symbol.zig");
const method_table = @import("../../runtime/dispatch/method_table.zig");
const SourceLocation = error_mod.SourceLocation;
const dispatch = @import("../../runtime/dispatch.zig");
const meta_mod = @import("../../runtime/meta.zig");
const node_mod = @import("../node.zig");
const loader = @import("../loader.zig");
const Node = node_mod.Node;
const special_forms = @import("../analyzer/special_forms.zig");
const opcode_mod = @import("vm/opcode.zig");
const BytecodeChunk = opcode_mod.BytecodeChunk;
const tag_ops = @import("../../runtime/gc/tag_ops.zig");
const mark_sweep = @import("../../runtime/gc/mark_sweep.zig");
const gc_heap_mod = @import("../../runtime/gc/gc_heap.zig");

/// Per-frame slot-array size. Generous so the analyser can lay out
/// `let*` chains without checking; a future pass may switch to a
/// frame-size known at analyse time.
pub const MAX_LOCALS: u16 = 256;

/// A stack scratch array the caller writes before it reads. Plain `undefined`
/// costs a 0xAA memset in ReleaseSafe, not only in Debug: for a
/// `[MAX_LOCALS]Value` window that is 2 KB written on EVERY fn call, measured
/// at 19% of all instructions in `(reduce + (map * xs xs))`. Each user reads
/// only a prefix it has just written (a frame's `locals[0..fs]`, a published
/// args prefix), so the poison catches nothing there. Debug keeps it: safety
/// is switched off outside Debug and only inside this fn, so the caller's own
/// checks are untouched.
// PERF: skip the safe-mode 0xAA fill of the per-call frame/arg windows [refs: O-064]
pub fn uninitScratch(comptime T: type) T {
    @setRuntimeSafety(@import("builtin").mode == .Debug);
    return undefined;
}

/// Per-thread scratch for the per-call windows that used to be native-stack
/// arrays: a fn activation's locals window (`callMethodImpl`) and a call's
/// evaluated args + their source locs (`evalCall` & co.). Each borrower takes
/// a window at the watermark and restores it on return (normal or error), the
/// same discipline as vm.zig's `VmArena`. Off the native stack because these
/// frames are paid once per native `eval` re-entry, and a HOF recursing
/// through Zig (chunked `map`, `reduce`) re-enters per level: the budget
/// ADR-0195 meters is native bytes, so a 2 KB window per frame was a 2 KB
/// slice of every level of user recursion. Threadlocal static (tbss): nothing
/// to allocate or free.
const TwScratch = struct {
    vals: [TW_SCRATCH_VALS]Value = undefined,
    val_top: u32 = 0,
    locs: [TW_SCRATCH_LOCS]SourceLocation = undefined,
    loc_top: u32 = 0,
};
const TW_SCRATCH_VALS: usize = 32 * 1024;
const TW_SCRATCH_LOCS: usize = 8 * 1024;
threadlocal var tw_scratch: TwScratch = .{};

/// Static TLS this file adds; vm.zig asserts it together with `VmArena`
/// against the ADR-0195 reserve.
pub const TLS_BYTES: usize = @sizeOf(TwScratch);

/// Borrow `n` Values at the scratch watermark; the caller restores
/// `tw_scratch.val_top` to the returned base on exit. Exhaustion is deep
/// recursion: a catchable StackOverflowError, like the native guard.
fn borrowVals(n: usize, loc: SourceLocation) ![]Value {
    const base = tw_scratch.val_top;
    if (@as(usize, base) + n > TW_SCRATCH_VALS)
        return error_catalog.raise(.stack_overflow, loc, .{ .max = TW_SCRATCH_VALS });
    tw_scratch.val_top = base + @as(u32, @intCast(n));
    return tw_scratch.vals[base..][0..n];
}

fn borrowLocs(n: usize, loc: SourceLocation) ![]SourceLocation {
    const base = tw_scratch.loc_top;
    if (@as(usize, base) + n > TW_SCRATCH_LOCS)
        return error_catalog.raise(.stack_overflow, loc, .{ .max = TW_SCRATCH_LOCS });
    tw_scratch.loc_top = base + @as(u32, @intCast(n));
    return tw_scratch.locs[base..][0..n];
}

/// TreeWalk error surface. Aliases `error_mod.ClojureWasmError` so
/// calls to `error_catalog.raise(.code, loc, args)` type-check; the
/// backend still only **emits** `error.TypeError` (non-callable
/// callee), `error.ArityError` (wrong number of args),
/// `error.IndexError` (slot out of range), `error.NotImplemented`
/// (defensive guard, e.g. invoking a deserialized VM-only fn with no
/// evalChunk), `error.InternalError` (defensive runtime
/// invariants), and `error.OutOfMemory`. Mirrors the `ReadError` /
/// `AnalyzeError` treatment in §9.5/3.2 / 3.3.
pub const EvalError = error_mod.ClojureWasmError;

// --- §9.5/3.11 control-flow signals ---
//
// `recur` and `throw` use Zig errors purely as a non-local control
// channel; they carry no payload (errors don't in Zig). Per-thread
// scratch state holds the actual Values:
//
//   - `pending_recur_buf` / `pending_recur_len` — recur args, drained
//     by the matching `evalLoop` / `callFunction` frame.
//   - `dispatch.last_thrown_exception` — the thrown Value, drained by
//     the matching `evalTry`'s catch handler.
//
// Buffer is fixed-size (matches `MAX_LOCALS`) so recur cannot allocate
// during the unwind. This uses the `error.RecurSignaled` idiom and
// satisfies ROADMAP P10 (Zig 0.16 idioms).
threadlocal var pending_recur_buf: [MAX_LOCALS]Value = [_]Value{.nil_val} ** MAX_LOCALS;
threadlocal var pending_recur_len: u16 = 0;

// --- Function (heap object representing a Clojure fn) ---

/// Closure object emitted by `fn*`. `slot_base` and `closure_bindings`
/// let a fn nested inside `let*` / `fn*` snapshot its enclosing locals
/// at allocation time and replay them on every call. Top-level fns have `slot_base == 0` and `closure_bindings ==
/// null`. The `body` and `params` slices borrow from the analyser's
/// per-eval arena. Since ADR-0184 the Function is a collectable GC cell:
/// `methods` + `closure_bindings` live inline in the cell's tail and are
/// freed with it by sweep.
/// Row 7.8 cycle 1 (ADR-0041) runtime-side per-arity record. Mirrors
/// `node_mod.FnMethod` plus an optional bytecode chunk (the VM
/// compile arm stamps one chunk per method).
pub const FunctionMethod = struct {
    arity: u16,
    has_rest: bool,
    /// Parameter names (debug + error frames). Borrowed from the
    /// analyser arena.
    params: []const []const u8,
    /// Body Node — borrowed too. The TreeWalk backend evaluates it
    /// directly when `bytecode == null`.
    body: *const Node,
    /// Compiled bytecode body. `null` means TreeWalk evaluates the
    /// `body` Node directly; non-null means the VM dispatcher uses
    /// this chunk and ignores `body`. The two paths produce bit-for-
    /// bit identical Values under `Evaluator.compare` (ADR-0005 /
    /// ADR-0022). The chunk lives in the analyser arena alongside
    /// `body`/`params`.
    bytecode: ?*const BytecodeChunk = null,
    /// ADR-0130 frame-rooting: exact local-slot count from the analyzer
    /// (`node.FnMethod.frame_slots`), propagated at construction. `callMethodImpl`
    /// inits + GC-roots only `locals[0..frame_slots]`. Sentinel 0 → full
    /// MAX_LOCALS init (safe fallback for any construction site that doesn't set it).
    frame_slots: u16 = 0,
};

pub const Function = struct {
    // `align(8)` forces `header` into the struct's max-alignment group so
    // Zig's auto field-ordering keeps it at offset 0 (asserted below AND by
    // `gc.alloc`'s assertHeaderAtOffsetZero — ADR-0184 moved Functions onto
    // the GC heap as ONE variable-length cell: struct + methods array +
    // closure bindings in the trailing bytes, laid out by
    // `allocFunctionCell`). The slice fields point into the cell's own
    // tail; sweep frees the whole cell, no finaliser.
    header: HeapHeader align(8),
    /// Number of locals the analyser allocated above this fn — these
    /// are the slots the closure snapshot fills, and the active
    /// method's params land at `[slot_base, slot_base + method.arity)`.
    slot_base: u16,
    /// Fixed-arity methods, sorted by arity ascending (analyser-time).
    /// Single-arity ships as a 1-element slice. JVM rule 2 (no two
    /// same-arity fixed) enforced at analyzer-time. Points into this
    /// cell's own tail (ADR-0184); never resized post-alloc.
    methods: []const FunctionMethod,
    /// Variadic body, separate slot per ADR-0041 — JVM allows ≤ 1
    /// variadic per fn (rule 1).
    variadic: ?FunctionMethod,
    /// Captured outer locals; null when the fn closes over nothing
    /// (top-level fn) so the common case stays a single null check
    /// rather than an empty-slice round-trip. Non-null points into this
    /// cell's own tail (ADR-0184); `patchLetfnClosures` mutates CONTENTS
    /// only, never the length.
    closure_bindings: ?[]Value,
    /// Qualified name + defining namespace for traces / `pr` / metadata
    /// (ADR-0119). Both borrow the analyzer arena (same lifetime as
    /// `FunctionMethod.params`); static `[]const u8`, so GC-inert (no
    /// `traceFunction` change). Copied from the `FnNode` at every alloc
    /// site AND through the VM closure reconstruct (vm.zig op_make_fn).
    name: ?[]const u8 = null,
    defining_ns: ?[]const u8 = null,
    /// Native closures use the same GC-traced captures and fn identity as
    /// interpreted functions, but do not need a bytecode or local frame.
    native_call: ?*const fn (*Runtime, *Env, Value, []const Value, SourceLocation, RestMode) anyerror!Value = null,

    comptime {
        std.debug.assert(@offsetOf(Function, "header") == 0);
        // ADR-0184 tail layout: [Function][methods…][bindings…]. Both tail
        // element types must keep 8-alignment so the arrays start aligned.
        std.debug.assert(@sizeOf(Function) % 8 == 0);
        std.debug.assert(@alignOf(FunctionMethod) <= 8);
        std.debug.assert(@sizeOf(FunctionMethod) % 8 == 0);
        std.debug.assert(@alignOf(Value) <= 8);
    }
};

/// ADR-0184: allocate the Function + its methods array + closure-bindings
/// array as ONE variable-length GC cell. The returned slices alias the
/// cell's trailing bytes; the caller fills them and stitches the slice
/// fields. NEWBORN WINDOW: the cell is unrooted until the caller's returned
/// Value reaches a rooted slot — no alloc path below performs another
/// `gc.alloc` between this call and its return, so a same-thread collect
/// cannot fire inside the window (a worker-thread tree_walk newborn joins
/// the pre-existing D-556 residual class, priced in ADR-0184).
fn allocFunctionCell(
    rt: *Runtime,
    method_count: usize,
    binding_count: usize,
) !struct { f: *Function, methods: []FunctionMethod, bindings: []Value } {
    const tail = method_count * @sizeOf(FunctionMethod) + binding_count * @sizeOf(Value);
    const f = try rt.gc.allocWithTail(Function, tail);
    const base: [*]u8 = @ptrCast(f);
    const methods_ptr: [*]FunctionMethod = @ptrCast(@alignCast(base + @sizeOf(Function)));
    const bindings_ptr: [*]Value = @ptrCast(@alignCast(base + @sizeOf(Function) + method_count * @sizeOf(FunctionMethod)));
    return .{ .f = f, .methods = methods_ptr[0..method_count], .bindings = bindings_ptr[0..binding_count] };
}

/// Allocate a native closure with ordinary Function identity and traced captures.
pub fn allocNativeFunction(
    rt: *Runtime,
    captures: []const Value,
    variadic_arity: ?u16,
    call: *const fn (*Runtime, *Env, Value, []const Value, SourceLocation, RestMode) anyerror!Value,
) !Value {
    const cell = try allocFunctionCell(rt, 0, captures.len);
    @memcpy(cell.bindings, captures);
    cell.f.* = .{
        .header = HeapHeader.init(.fn_val),
        .slot_base = 0,
        .methods = cell.methods,
        .variadic = if (variadic_arity) |arity| .{
            .arity = arity,
            .has_rest = true,
            .params = &.{},
            .body = &deserialized_fn_body,
        } else null,
        .closure_bindings = cell.bindings,
        .defining_ns = "clojure.core",
        .native_call = call,
    };
    return Value.encodeHeapPtr(.fn_val, cell.f);
}

/// Per-tag GC trace for `.fn_val` (D-251 rooting-gap class). A `Function`
/// owns GC Values reachable ONLY through it: the `closure_bindings`
/// snapshot, and the constant pools of its compiled method / variadic
/// bytecode (literal collections / strings the body refers to). Without
/// this the fn is treated as a leaf and those captures are swept under a
/// collect (the cause of swept-intermediate failures D-250 torture
/// surfaced). Since ADR-0184 the Function is an ordinary swept GC cell
/// (methods + bindings inline in its tail) — still no finaliser, because
/// the cell owns nothing outside itself. `header` aliases `*Function`
/// because header is at offset 0 (asserted above). Nested `fn_val`
/// constants recurse safely via mark's cycle bit.
pub fn traceFunction(gc_ptr: *anyopaque, header: *HeapHeader) void {
    const gc: *gc_heap_mod.GcHeap = @ptrCast(@alignCast(gc_ptr));
    const f: *Function = @ptrCast(@alignCast(header));
    if (f.closure_bindings) |caps| {
        for (caps) |cap| if (cap.heapHeader()) |hdr| mark_sweep.mark(gc, hdr);
    }
    // Mark each compiled method / variadic chunk's literal CONSTANTS (D-251 /
    // ADR-0095 Alt D). Literal *values* are `gc.alloc`'d but sit in the
    // run-lifetime analyser arena's constant pool; while this fn is DORMANT
    // (reachable via a var but not executing) its pool has no `EvalFrame` root,
    // so without this trace a literal in a not-currently-running fn is swept and
    // the next call loads a dangling pointer (`(defn g [x] (str "n=" x))
    // (mapv g …)` swept "n="). Safe now that `heapHeader()` consults the total
    // `isGcManaged` membrane: `symbol`/`keyword`/`var_ref`/`ns` constants are
    // filtered before decode, so the prior `tag_trace_table` OOB cannot recur.
    // Nested `fn_val` template constants recurse via mark's cycle bit + the
    // persistent-waypoint re-clear.
    for (f.methods) |m| {
        if (m.bytecode) |chunk| {
            for (chunk.constants) |c| if (c.heapHeader()) |hdr| mark_sweep.mark(gc, hdr);
        }
    }
    if (f.variadic) |v| {
        if (v.bytecode) |chunk| {
            for (chunk.constants) |c| if (c.heapHeader()) |hdr| mark_sweep.mark(gc, hdr);
        }
    }
}

/// Read a `.fn_val`'s `{ns, name}` for `print.printCallable` (ADR-0121 / D-328).
/// `Function` is a Layer-1 type Layer-0 `print.zig` must not import, so the
/// printer reaches it through this injected accessor (set in `registerGcHooks`),
/// mirroring `info.context_provider`. Both fields are analyzer-arena-static.
fn fnIdentity(v: Value) print_mod.FnIdentity {
    const f = v.decodePtr(*const Function);
    return .{ .ns = f.defining_ns, .name = f.name };
}

/// Register the `.fn_val` Layer-0 cross-zone hooks. Called from
/// `driver.installVTable` (a Layer-1 startup hook) rather than `runtime.zig`'s
/// `registerGcHooks` aggregator, because `Function` lives in this Layer-1 module
/// and Layer 0 must not import it (zone rule): the GC trace (D-251) AND the
/// print-name accessor (ADR-0121) both need the `Function` type.
pub fn registerGcHooks() void {
    tag_ops.registerTrace(.fn_val, &traceFunction);
    print_mod.setFnNameAccessor(&fnIdentity);
}

/// Heap-allocate a Function and wrap it in a NaN-boxed Value. The
/// caller's `locals` array supplies the snapshot for closure capture:
/// slots `[0, fn_node.slot_base)` are copied into the cell's tail and
/// replayed on every call. Top-level fns (`slot_base == 0`) carry no
/// bindings. The cell is an ordinary collectable GC object (ADR-0184).
pub fn allocFunction(rt: *Runtime, fn_node: node_mod.FnNode, locals: []const Value) !Value {
    return allocFunctionWithBytecodes(rt, fn_node, locals, null);
}

/// Same as `allocFunction` but stamps per-method bytecode chunks onto
/// the Function. The slice length must equal `fn_node.methods.len` (a
/// `null` entry within the slice means "no bytecode for that method";
/// useful when a future per-method JIT can lazily fill chunks).
/// `variadic_chunk` covers `fn_node.variadic` when present.
pub fn allocFunctionWithBytecode(
    rt: *Runtime,
    fn_node: node_mod.FnNode,
    locals: []const Value,
    method_chunks: []const ?*const BytecodeChunk,
    variadic_chunk: ?*const BytecodeChunk,
) !Value {
    std.debug.assert(method_chunks.len == fn_node.methods.len);
    return allocFunctionWithBytecodes(rt, fn_node, locals, .{
        .method_chunks = method_chunks,
        .variadic_chunk = variadic_chunk,
    });
}

const Bytecodes = struct {
    method_chunks: []const ?*const BytecodeChunk,
    variadic_chunk: ?*const BytecodeChunk,
};

/// Allocate a Function that carries `fn_node.slot_base` for the VM's
/// `op_make_fn` dispatcher to read at run time, but defers the actual
/// closure snapshot until then. `closure_bindings` is `null` even when
/// `slot_base > 0`. The dispatcher calls `allocFunctionWithBytecode`
/// with the live `locals` to produce the per-evaluation Function from
/// this template.
pub fn allocFunctionTemplate(
    rt: *Runtime,
    fn_node: node_mod.FnNode,
    method_chunks: []const ?*const BytecodeChunk,
    variadic_chunk: ?*const BytecodeChunk,
) !Value {
    std.debug.assert(method_chunks.len == fn_node.methods.len);
    const cell = try allocFunctionCell(rt, fn_node.methods.len, 0);
    for (fn_node.methods, 0..) |m, i| {
        cell.methods[i] = methodFromNode(m, method_chunks[i]);
    }
    var variadic: ?FunctionMethod = null;
    if (fn_node.variadic) |v| variadic = methodFromNode(v, variadic_chunk);

    cell.f.* = .{
        .header = HeapHeader.init(.fn_val),
        .slot_base = fn_node.slot_base,
        .methods = cell.methods,
        .variadic = variadic,
        .closure_bindings = null,
        .name = fn_node.name,
        .defining_ns = fn_node.defining_ns,
    };
    return Value.encodeHeapPtr(.fn_val, cell.f);
}

fn allocFunctionWithBytecodes(
    rt: *Runtime,
    fn_node: node_mod.FnNode,
    locals: []const Value,
    bytecodes: ?Bytecodes,
) !Value {
    const method_chunks: []const ?*const BytecodeChunk = if (bytecodes) |bc| bc.method_chunks else &.{};
    const variadic_chunk: ?*const BytecodeChunk = if (bytecodes) |bc| bc.variadic_chunk else null;
    const cell = try allocFunctionCell(rt, fn_node.methods.len, fn_node.slot_base);
    for (fn_node.methods, 0..) |m, i| {
        cell.methods[i] = methodFromNode(m, if (bytecodes != null) method_chunks[i] else null);
    }
    var variadic: ?FunctionMethod = null;
    if (fn_node.variadic) |v| variadic = methodFromNode(v, variadic_chunk);
    if (fn_node.slot_base > 0) @memcpy(cell.bindings, locals[0..fn_node.slot_base]);

    cell.f.* = .{
        .header = HeapHeader.init(.fn_val),
        .slot_base = fn_node.slot_base,
        .methods = cell.methods,
        .variadic = variadic,
        .closure_bindings = if (fn_node.slot_base > 0) cell.bindings else null,
        .name = fn_node.name,
        .defining_ns = fn_node.defining_ns,
    };
    return Value.encodeHeapPtr(.fn_val, cell.f);
}

fn methodFromNode(m: node_mod.FnMethod, bytecode: ?*const BytecodeChunk) FunctionMethod {
    return .{
        .arity = m.arity,
        .has_rest = m.has_rest,
        .params = m.params,
        .body = m.body,
        .bytecode = bytecode,
        .frame_slots = m.frame_slots, // ADR-0130 frame-rooting
    };
}

/// Sentinel body for deserialized (VM-only) functions (ADR-0034 am2 A2-D3).
/// A deserialized fn carries `bytecode`, so the VM `evalChunk` path runs and
/// the body Node is never walked; it has no source Node. This immortal
/// module-const stands in for `FunctionMethod.body`; the guard at the
/// tree_walk fn-body site raises if it is ever reached.
const deserialized_fn_body: Node = .{ .constant = .{ .value = .nil_val } };

/// One method's worth of deserialized data (ADR-0034 am2 A2-D3). Param names
/// are dropped (D-139); `bytecode` is an `allocator`-owned chunk the caller
/// (`serialize.zig`) frees via `freeChunk` recursion.
pub const SerializedMethod = struct {
    arity: u16,
    has_rest: bool,
    /// The method's exact frame high-water (ADR-0130); 0 = full MAX_LOCALS.
    frame_slots: u16 = 0,
    bytecode: ?*const BytecodeChunk,
};

/// Reconstruct a Function from deserialized data (ADR-0034 am2 A2-D3). A
/// GC cell like every Function (ADR-0184; kept alive by the analysis-root
/// bracket around deserialize, like a compiled top-level fn),
/// `closure_bindings = null` (a constant fn never captures runtime locals),
/// `params = &.{}` (D-139), `body = &deserialized_fn_body`. The method
/// `bytecode` chunks are borrowed — owned by `serialize.zig`'s allocator and
/// freed by `freeChunk` recursion before `rt.deinit`.
pub fn allocFunctionFromSerialized(
    rt: *Runtime,
    slot_base: u16,
    methods: []const SerializedMethod,
    variadic: ?SerializedMethod,
) !Value {
    const cell = try allocFunctionCell(rt, methods.len, 0);
    for (methods, 0..) |m, i| {
        cell.methods[i] = .{
            .arity = m.arity,
            .has_rest = m.has_rest,
            .params = &.{},
            .body = &deserialized_fn_body,
            .bytecode = m.bytecode,
            .frame_slots = m.frame_slots,
        };
    }
    var variadic_method: ?FunctionMethod = null;
    if (variadic) |vm| variadic_method = .{
        .arity = vm.arity,
        .has_rest = vm.has_rest,
        .params = &.{},
        .body = &deserialized_fn_body,
        .bytecode = vm.bytecode,
        .frame_slots = vm.frame_slots,
    };

    cell.f.* = .{
        .header = HeapHeader.init(.fn_val),
        .slot_base = slot_base,
        .methods = cell.methods,
        .variadic = variadic_method,
        .closure_bindings = null,
    };
    return Value.encodeHeapPtr(.fn_val, cell.f);
}

// --- Top-level eval ---

/// ADR-0157 2a (tree_walk arm): per-thread native-stack guard, the sibling of
/// vm.zig's. The tree-walk evaluator recurses NATIVE frames per Node, so a
/// deep user recursion (or a self-triggering watch's notify→swap!→notify
/// chain) overflows the native stack → SIGSEGV where the VM raises the
/// catchable stack_overflow. Anchor to the shallowest `eval` entry seen on
/// this thread and raise once the REAL bytes consumed exceed the budget
/// `runtime_thread.zig` owns (ADR-0195, shared with vm.zig). The anchor
/// LIVES in root_set (`conservative_stack_top`): it doubles as the D-556
/// conservative-scan upper bound, one anchor for both concerns. Per-node
/// cost is a threadlocal read + two compares.
const STACK_BUDGET_BYTES = runtime_thread.STACK_BUDGET_BYTES;

/// Evaluate one Node into a Value. `locals` is the slot array owned
/// by the caller — typically a fixed 256-entry stack array.
pub fn eval(
    rt: *Runtime,
    env: *Env,
    locals: []Value,
    node: *const Node,
) anyerror!Value {
    {
        const sp = @frameAddress();
        if (root_set.conservative_stack_top == 0 or sp > root_set.conservative_stack_top) {
            root_set.conservative_stack_top = sp; // (re-)anchor to the shallowest (highest) entry seen
        } else if (root_set.conservative_stack_top - sp > STACK_BUDGET_BYTES) {
            return error_catalog.raise(.stack_overflow, .{}, .{ .max = STACK_BUDGET_BYTES });
        }
    }
    return switch (node.*) {
        .constant => |n| n.value,
        .local_ref => |n| {
            if (n.index >= locals.len)
                return error_catalog.raise(.slot_out_of_range, n.loc, .{ .form = "Local", .index = n.index, .max = locals.len });
            return locals[n.index];
        },
        .var_ref => |n| n.var_ptr.deref(),
        .def_node => |n| try evalDef(rt, env, locals, n),
        .if_node => |n| try evalIf(rt, env, locals, n),
        .do_node => |n| try evalDo(rt, env, locals, n.forms),
        .quote_node => |n| n.quoted,
        .fn_node => |n| try allocFunction(rt, n, locals),
        .let_node => |n| try evalLet(rt, env, locals, n),
        .letfn_node => |n| try evalLetfn(rt, env, locals, n),
        .call_node => |n| try evalCall(rt, env, locals, n),
        .loop_node => |n| try evalLoop(rt, env, locals, n),
        .binding_node => |n| try evalBinding(rt, env, locals, n),
        .recur_node => |n| try evalRecur(rt, env, locals, n),
        .try_node => |n| try evalTry(rt, env, locals, n),
        .throw_node => |n| try evalThrow(rt, env, locals, n),
        .interop_call_node => |n| try evalInteropCall(rt, env, locals, n),
        .in_ns_node => |n| try evalInNs(env, n),
        .require_node => |n| try evalRequire(rt, env, n),
        .ns_node => |n| try evalNs(rt, env, n),
        .vector_literal_node => |n| try evalVectorLiteral(rt, env, locals, n),
        .map_literal_node => |n| try evalMapLiteral(rt, env, locals, n),
        .set_literal_node => |n| try evalSetLiteral(rt, env, locals, n),
        .set_node => |n| try evalSet(rt, env, locals, n),
        .set_field_node => |n| try evalSetField(rt, env, locals, n),
    };
}

/// `(set! *v* value)` — evaluate value, then update the innermost active
/// thread binding for the Var; if none is active, set the Var root (covers
/// top-level compiler-flag vars like `*warn-on-reflection*`). Returns the
/// assigned value.
fn evalSet(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.SetNode) anyerror!Value {
    const val = try eval(rt, env, locals, n.value_expr);
    // ADR-0096: `set!` only mutates a thread binding (JVM Var.set parity); an
    // unbound var (dynamic-and-unbound OR non-dynamic) raises — set! never
    // touches a root. Standard config vars are thread-bound by the baseline
    // frame (bootstrap.installBaselineBindings), so set! on them works at top.
    if (!env_mod.setBinding(n.var_ptr, val)) {
        const full = try std.fmt.allocPrint(rt.gpa, "{s}/{s}", .{ n.var_ptr.ns.name, n.var_ptr.name });
        defer rt.gpa.free(full);
        return error_catalog.raise(.var_set_not_bound, n.loc, .{ .@"var" = full });
    }
    return val;
}

/// `(set! field v)` on a deftype mutable field (ADR-0104 / D-288). The receiver
/// (`this`) is read from a method local — already GC-rooted by the eval frame —
/// so evaluating the value (which may GC) cannot collect it. Writes the slot in
/// place and returns the value (clj `set!` semantics).
fn evalSetField(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.SetFieldNode) anyerror!Value {
    const receiver = try eval(rt, env, locals, n.target);
    const td = try receiverDescriptor(rt, receiver);
    const value = try eval(rt, env, locals, n.value_expr);
    if (td.field_layout) |layout| {
        for (layout) |fe| {
            if (std.mem.eql(u8, fe.name, n.field_name)) {
                // D-444 / ADR-0152: `^:volatile-mutable` → atomic release store.
                const inst = receiver.decodePtr(*const type_descriptor_mod.TypedInstance);
                if (fe.is_volatile) inst.setFieldVolatile(fe.index, value) else inst.setField(fe.index, value);
                return value;
            }
        }
    }
    return error_catalog.raise(.symbol_unresolved, n.loc, .{ .sym = n.field_name });
}

/// `(in-ns 'foo.bar)` — switch `env.current_ns` to the named namespace,
/// creating it if absent. Returns the namespace value (clj parity +
/// consistency with the in-ns runtime fn, ADR-0083 / ADR-0085).
///
/// Naked ns switch — no auto-refer (ADR-0035 D9 second amendment). User
/// code reaches `clojure.core` / `rt/` vars via `(ns foo
/// (:refer-clojure))` (which fires the widened refer semantic) or
/// explicit `(refer ...)` calls.
fn evalInNs(env: *Env, n: node_mod.InNsNode) !Value {
    const ns = try env.findOrCreateNs(n.ns_name);
    env.setCurrentNs(ns);
    // Return the namespace value (clj parity + consistency with the in-ns
    // runtime fn, ADR-0083 / ADR-0085) — not nil.
    return env_mod.Env.nsValue(ns);
}

/// `(ns foo)` / `(ns foo (:refer-clojure))`. ADR-0035 D1 + D9
/// second amendment. When `:refer-clojure` is in effect (default
/// true), `clojure.core`'s publics are referred into the entering ns
/// (the mainline shape; Zig builtins live there per ADR-0171). When
/// `refer_clojure = false`, the ns switch is naked — same shape as
/// `(in-ns 'foo)`. Boot-time fan-out for user/ remains in
/// bootstrap.zig + primitive.zig + macro_transforms.zig.
fn evalNs(rt: *Runtime, env: *Env, n: node_mod.NsNode) !Value {
    env.setCurrentNs(try env.findOrCreateNs(n.name));
    // `(ns ^{…} name {:attr …} "doc" …)` → ns meta: attr merge first, then
    // the docstring (an explicit doc wins over an attr :doc) — D-239/D-554.
    if (!n.attr_meta.isNil()) try meta_mod.mergeNsMeta(rt, env.current_ns.?, n.attr_meta);
    if (n.doc) |d| try meta_mod.setNsDoc(rt, env.current_ns.?, d);
    if (n.refer_clojure) {
        // Row 14.7 (D-098): the `:exclude`/`:only` filter applies to
        // clojure.core — the single auto-refer source (Zig builtins
        // intern there directly per ADR-0171).
        if (env.findNs("clojure.core")) |cc_ns| {
            try env.referAllWithFilter(cc_ns, env.current_ns.?, n.refer_clojure_exclude, n.refer_clojure_only);
        }
    }
    // Row 14.7 (D-098): walk ns-level (:require [...]) libspecs. Each
    // mirrors the top-level (require '[...]) shape; evalRequire is
    // factored so RequireNode can be applied directly.
    for (n.libspecs) |libspec| {
        _ = try evalRequire(rt, env, libspec);
    }
    // D-235: register `(:import …)` simple-name → FQCN into the entering ns.
    for (n.imports) |imp| {
        try env.current_ns.?.addImport(env.alloc, imp.simple, imp.fqcn);
    }
    return .nil_val;
}

/// `(require 'foo.bar)` / `(require '[foo.bar :as a :refer [x y]])`.
/// ADR-0035 D2/D3/D4/D5/D8. Vector-libspec support: `:as` installs an
/// alias in the calling ns; `:refer` installs explicit per-name refers
/// (raising `private_access_error` on private targets,
/// `symbol_unresolved` when the source ns lacks the name).
/// Already-loaded namespaces skip the load step but still apply
/// :as/:refer; a not-yet-loaded namespace is source-loaded via
/// `loader.loadNamespace`.
fn evalRequire(rt: *Runtime, env: *Env, n: node_mod.RequireNode) !Value {
    // ADR-0163 D-516: route through the ONE load path. `loadOrFindNs` keys
    // "already loaded" off `rt.loaded_libs` (not `mappings.count() > 0`, which
    // mis-fires when `registerAll` pre-interned a ns's private Pattern-B leaves —
    // e.g. clojure.string's `-upper-case` — so the ns exists with mappings yet its
    // `.clj` body never ran) and replays a lazy bootstrap ns from its bytecode
    // region before the source resolver. The old inline copy did neither.
    const target_ns = try loader.loadOrFindNs(rt, env, n.ns_name, n.loc);

    const here = env.current_ns orelse
        return error_catalog.raise(.current_namespace_missing, n.loc, .{ .sym = n.ns_name });

    if (n.alias) |alias_name| {
        try env.setAlias(here, alias_name, target_ns);
    }
    if (n.refer_all) {
        // `:refer :all` / `:use` — refer every public var (skips privates),
        // honouring a `:exclude` blacklist when present.
        try env.referAllWithFilter(target_ns, here, n.exclude, null);
    }
    for (n.refers) |refer_name| {
        const outcome = try env.referOne(target_ns, here, refer_name);
        switch (outcome) {
            .installed => {},
            .private_blocked => {
                const full = try std.fmt.allocPrint(rt.gpa, "{s}/{s}", .{ n.ns_name, refer_name });
                defer rt.gpa.free(full);
                return error_catalog.raise(.private_access_error, n.loc, .{
                    .sym = full,
                    .ns = n.ns_name,
                });
            },
            .not_found => {
                const full = try std.fmt.allocPrint(rt.gpa, "{s}/{s}", .{ n.ns_name, refer_name });
                defer rt.gpa.free(full);
                return error_catalog.raise(.symbol_unresolved, n.loc, .{ .sym = full });
            },
        }
    }
    return .nil_val;
}

/// `[expr1 expr2 ...]` — evaluate each child, conj into an empty
/// PersistentVector. ROADMAP §9.7 PersistentVector is the heap shape;
/// `vector_collection.empty()` + `conj` produces the Phase 5 HAMT-
/// backed Value.
fn evalVectorLiteral(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.VectorLiteralNode) !Value {
    var v = vector_collection.empty();
    // GC-ROOT: A6b — the building accumulator is reachable only here while a
    // LATER element's eval allocates (D-556; the analyzer's formToValue twin
    // is the §C bracket). conj stores each element immediately, so only the
    // accumulator slot needs refreshing.
    var gc_roots: [1]Value = .{v};
    var gc_sp: u16 = 1;
    var gc_frame: root_set.EvalFrame = .{ .stack = &gc_roots, .sp = &gc_sp, .locals = &.{}, .parent = root_set.eval_frame_head };
    root_set.eval_frame_head = &gc_frame;
    defer root_set.eval_frame_head = gc_frame.parent;
    for (n.elements) |*elt| {
        const elt_val = try eval(rt, env, locals, elt);
        v = try vector_collection.conj(rt, v, elt_val);
        gc_roots[0] = v;
    }
    return v;
}

/// `{k1 v1 k2 v2 ...}` — evaluate each child, assoc the k/v pair
/// into an empty ArrayMap. Flat element layout per MapLiteralNode
/// (reader guarantees even count).
fn evalMapLiteral(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.MapLiteralNode) !Value {
    var m = map_collection.empty();
    // GC-ROOT: A6b — accumulator + the evaluated KEY across the VALUE's eval
    // (D-556; see evalVectorLiteral).
    var gc_roots: [2]Value = .{ m, .nil_val };
    var gc_sp: u16 = 2;
    var gc_frame: root_set.EvalFrame = .{ .stack = &gc_roots, .sp = &gc_sp, .locals = &.{}, .parent = root_set.eval_frame_head };
    root_set.eval_frame_head = &gc_frame;
    defer root_set.eval_frame_head = gc_frame.parent;
    var i: usize = 0;
    while (i < n.elements.len) : (i += 2) {
        const k = try eval(rt, env, locals, &n.elements[i]);
        gc_roots[1] = k;
        const v = try eval(rt, env, locals, &n.elements[i + 1]);
        m = try map_collection.assoc(rt, m, k, v);
        gc_roots[0] = m;
        gc_roots[1] = .nil_val;
    }
    return m;
}

/// `#{e1 e2 ...}` — evaluate each child, conj into an empty HashSet.
/// Duplicates collapse via set semantics.
fn evalSetLiteral(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.SetLiteralNode) !Value {
    var s = set_collection.empty();
    // GC-ROOT: A6b — the building accumulator (D-556; see evalVectorLiteral).
    var gc_roots: [1]Value = .{s};
    var gc_sp: u16 = 1;
    var gc_frame: root_set.EvalFrame = .{ .stack = &gc_roots, .sp = &gc_sp, .locals = &.{}, .parent = root_set.eval_frame_head };
    root_set.eval_frame_head = &gc_frame;
    defer root_set.eval_frame_head = gc_frame.parent;
    for (n.elements) |*elt| {
        const elt_val = try eval(rt, env, locals, elt);
        s = try set_collection.conj(rt, s, elt_val);
        gc_roots[0] = s;
    }
    return s;
}

const type_descriptor_mod = @import("../../runtime/type_descriptor.zig");
const object_method = @import("object_method.zig");
const clojure_lang_method = @import("clojure_lang_method.zig");

/// Unified Java/host interop dispatch arm (ADR-0050, am1). Routes on
/// `n.kind` to the three kind-specific helpers below.
fn evalInteropCall(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.InteropCallNode) !Value {
    return switch (n.kind) {
        .constructor => evalConstructorCall(rt, env, locals, n),
        .instance_member => evalInstanceMember(rt, env, locals, n),
        .static_method => evalStaticMethodCall(rt, env, locals, n),
    };
}

fn evalConstructorCall(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.InteropCallNode) !Value {
    // Eval the ctor args, then delegate to the shared resolver/dispatcher
    // (special_forms.constructInstance) so TreeWalk + VM construct
    // identically — incl. the java-surface `<init>` path `(java.io.File.
    // "path")` rides (ADR-0036 dual-backend parity; D-196 blocker 3).
    if (n.args.len > MAX_LOCALS)
        return error_catalog.raise(.call_args_exceed_max_locals, n.loc, .{ .got = n.args.len, .max = MAX_LOCALS });
    const scratch_base = tw_scratch.val_top;
    defer tw_scratch.val_top = scratch_base;
    const buf = try borrowVals(n.args.len, n.loc);
    // GC-ROOT: A6b — progressive arg publication (see ArgsFrame).
    var af: ArgsFrame = undefined;
    af.push(buf.ptr);
    defer af.pop();
    for (n.args, 0..) |arg_node, i| {
        buf[i] = try eval(rt, env, locals, &arg_node);
        af.publish(i + 1);
    }
    return special_forms.constructInstance(rt, env, n.type_name, n.definer_ns, buf[0..n.args.len], n.loc);
}

/// `(.member recv args...)` / `(.-field recv)` unified instance member
/// dispatch (ADR-0050 am1). Resolves the receiver's TypeDescriptor and
/// applies the field-first resolver: deftype/record receivers carry a
/// `field_layout`, so a name matching a declared field reads that field;
/// native types (`field_layout == null`) skip straight to `method_table`.
/// `field_only` (the `.-name` form) stops after the field attempt — it
/// never falls back to a method. A non-field name otherwise looks up the
/// `method_table` (Path A2 — `lookupMethod(null, name)`) and calls via
/// `vt.callFn` with `[receiver, ...args]`. Field-first keying eliminates
/// the field/method name-collision silent-shadow (am1 caveat 1).
fn evalInstanceMember(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.InteropCallNode) !Value {
    const target = n.target orelse return error.InternalError;
    const receiver = try eval(rt, env, locals, target);
    const td = try receiverDescriptor(rt, receiver);

    // FIELD-FIRST: `field_layout` is non-null only for deftype/record, so a
    // hit here implies the receiver is a `.typed_instance` (reify + native
    // both carry `field_layout == null`), making the decode below safe.
    if (td.field_layout) |layout| {
        for (layout) |fe| {
            if (std.mem.eql(u8, fe.name, n.name)) {
                // D-444 / ADR-0152: a `^:volatile-mutable` field reads via an
                // atomic acquire load (cross-thread happens-before); a plain /
                // unsynchronized field is a direct slot read.
                const inst = receiver.decodePtr(*const type_descriptor_mod.TypedInstance);
                return if (fe.is_volatile) inst.getFieldVolatile(fe.index) else inst.fields()[fe.index];
            }
        }
    }
    if (n.field_only) {
        return error_catalog.raise(.symbol_unresolved, n.loc, .{ .sym = n.name });
    }

    // Build the args buffer (receiver + analysed args) BEFORE the lookup:
    // both the method call and the Object-method fallback (D-207) need the
    // evaluated args, and clj evaluates args before dispatch.
    const total = 1 + n.args.len;
    const args_buf = try rt.gpa.alloc(Value, total);
    defer rt.gpa.free(args_buf);
    args_buf[0] = receiver;
    // GC-ROOT: A6b — progressive receiver+arg publication (see ArgsFrame; the
    // gpa buffer is NOT otherwise visible to the collector).
    var af: ArgsFrame = undefined;
    af.push(args_buf.ptr);
    defer af.pop();
    af.publish(1);
    for (n.args, 0..) |*a, i| {
        args_buf[1 + i] = try eval(rt, env, locals, a);
        af.publish(2 + i);
    }

    const me = td.lookupMethod(null, n.name) orelse {
        // ADR-0203: a core wasm module handle answers `(.export h …)` through
        // wasm/call's path (hook installed only under -Dwasm).
        if (receiver.tag() == .wasm_module) if (rt.wasm_member_call) |call| return call(rt, receiver, n.name, args_buf[1..], n.loc);
        // Universal java.lang.Object method fallback (D-207): str/=/hash/class.
        if (try object_method.tryObjectMethod(rt, env, receiver, td, n.name, args_buf[1..])) |r| return r;
        // clojure.lang read/op methods on a NATIVE collection (D-371): `.valAt`/
        // `.cons`/`.count`/… delegate to the clojure.core equivalent (get/conj/…).
        if (try clojure_lang_method.tryClojureLangMethod(rt, env, receiver, n.name, args_buf[1..], n.loc)) |r| return r;
        return error_catalog.raise(.protocol_no_satisfies, n.loc, .{
            .protocol = "<.member>",
            .method = n.name,
            .type_name = td.fqcn orelse "<anonymous>",
        });
    };
    if (me.method_val.tag() == .nil) return error_catalog.raise(.feature_not_supported, n.loc, .{
        .name = "method declared but not implemented",
    });
    const vt = rt.vtable orelse return error.NoVTable;
    // D-326: frame the user-meaningful `<protocol>/<method>` for the interop form
    // `(.m inst)` so its trace matches the protocol-fn call form `(m inst)` (which
    // frames via `calleeFrame`). The shared helper gates on the trace-visibility
    // SSOT (host interface methods + host java.* interop elide); the deftype/extend
    // body fn is framed separately by `calleeFrame` inside `vt.callFn`, so this
    // adds only the dispatch frame (parity, not a double). The VM mirrors this at
    // op_method_call (dual-backend parity).
    const pushed = error_mod.pushUserMethodFrame(me.protocol_name, me.method_name, n.loc);
    defer if (pushed) error_mod.popFrame();
    return vt.callFn(rt, env, me.method_val, args_buf, n.loc);
}

/// Resolve the dispatch descriptor for an instance-member receiver.
/// `.typed_instance` / `.reified_instance` carry their descriptor inline;
/// every other tag uses the per-Runtime native descriptor (lazily
/// allocated, `method_table` populated by `String.installNativeMethods`
/// at runtime init). Mirrors the VM's `op_method_call` resolution.
fn receiverDescriptor(rt: *Runtime, receiver: Value) !*const type_descriptor_mod.TypeDescriptor {
    return switch (receiver.tag()) {
        .typed_instance => receiver.decodePtr(*const type_descriptor_mod.TypedInstance).descriptor,
        .reified_instance => receiver.decodePtr(*const type_descriptor_mod.ReifiedInstance).descriptor,
        // ADR-0106: a stateful host object carries its surface descriptor inline.
        .host_instance => @import("../../runtime/host_instance.zig").asHostInstance(receiver).descriptor,
        else => try rt.nativeDescriptor(receiver.tag()),
    };
}

/// `(Class/method args...)` static method dispatch (D-121 + ADR-0050).
/// Descriptor pointer was resolved at analyze time; only the
/// method-table linear lookup runs here. Eval is symmetric to
/// `evalInstanceMember`'s method branch minus the receiver — no
/// `args[0]` insert, just user args.
fn evalStaticMethodCall(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.InteropCallNode) !Value {
    const td = n.descriptor orelse return error.InternalError;
    const me = td.lookupMethod(null, n.name) orelse {
        return error_catalog.raise(.protocol_no_satisfies, n.loc, .{
            .protocol = "<static>",
            .method = n.name,
            .type_name = td.fqcn orelse "<anonymous>",
        });
    };
    if (me.method_val.tag() == .nil) return error_catalog.raise(.feature_not_supported, n.loc, .{
        .name = "static method declared but not implemented",
    });
    const buf = try rt.gpa.alloc(Value, n.args.len);
    defer rt.gpa.free(buf);
    // GC-ROOT: A6b — progressive arg publication (see ArgsFrame).
    var af: ArgsFrame = undefined;
    af.push(buf.ptr);
    defer af.pop();
    for (n.args, 0..) |*a, i| {
        buf[i] = try eval(rt, env, locals, a);
        af.publish(i + 1);
    }
    const vt = rt.vtable orelse return error.NoVTable;
    return vt.callFn(rt, env, me.method_val, buf, n.loc);
}

fn evalDef(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.DefNode) !Value {
    const var_ptr = n.var_ptr;
    // Evaluate first: a throwing initializer leaves the previous root intact.
    // A no-init def returns the declared Var without changing its bound state.
    if (n.has_init) {
        var_ptr.root = try eval(rt, env, locals, n.value_expr);
        var_ptr.bound = true;
    }
    var_ptr.flags.dynamic = n.is_dynamic;
    var_ptr.flags.macro_ = n.is_macro;
    var_ptr.flags.private = n.is_private;
    // D-563(b): the merged def-meta (user ^meta/:doc under the compiler's
    // :line/:column/:file) is set at DEF time so it also rides the AOT wire
    // (the VM twin is op_var_meta).
    if (n.meta_expr) |me| {
        var_ptr.meta = try eval(rt, env, locals, me);
    }
    return Value.encodeHeapPtr(.var_ref, var_ptr);
}

fn evalIf(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.IfNode) !Value {
    const cond = try eval(rt, env, locals, n.cond);
    if (cond.isTruthy()) {
        return eval(rt, env, locals, n.then_branch);
    }
    if (n.else_branch) |eb| {
        return eval(rt, env, locals, eb);
    }
    return .nil_val;
}

fn evalDo(rt: *Runtime, env: *Env, locals: []Value, forms: []const Node) !Value {
    var last: Value = .nil_val;
    for (forms) |*f| {
        last = try eval(rt, env, locals, f);
    }
    return last;
}

fn evalLet(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.LetNode) !Value {
    for (n.bindings) |b| {
        if (b.index >= locals.len)
            return error_catalog.raise(.slot_out_of_range, n.loc, .{ .form = "let*", .index = b.index, .max = locals.len });
        locals[b.index] = try eval(rt, env, locals, b.value_expr);
    }
    return eval(rt, env, locals, n.body);
}

fn evalLetfn(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.LetfnNode) !Value {
    // Step 1: nil-init every letfn slot so the closures (which snapshot
    // their enclosing locals by value at allocation) see a defined — if
    // not-yet-real — sibling.
    for (n.bindings) |b| {
        if (b.index >= locals.len)
            return error_catalog.raise(.slot_out_of_range, n.loc, .{ .form = "letfn*", .index = b.index, .max = locals.len });
        locals[b.index] = .nil_val;
    }
    // Step 2: allocate each closure and store it in its slot.
    for (n.bindings) |b| {
        locals[b.index] = try eval(rt, env, locals, b.value_expr);
    }
    // Step 3: patch every closure's captured letfn slots with the real
    // siblings so mutual (and self) recursion resolves at call time. The
    // analyser declares the names consecutively, so the slots are the
    // contiguous range [base, base+count).
    if (n.bindings.len > 0)
        patchLetfnClosures(locals, n.bindings[0].index, @intCast(n.bindings.len));
    return eval(rt, env, locals, n.body);
}

/// Wire a letfn group's by-value closures together: for each bound fn in
/// the contiguous slot range `[base, base+count)`, overwrite the captured
/// copies of those slots with the now-final sibling fns. Shared by the
/// TreeWalk `evalLetfn` arm and the VM `op_letfn_patch` dispatch arm so
/// both backends agree by construction.
pub fn patchLetfnClosures(locals: []const Value, base: u16, count: u16) void {
    var i: u16 = 0;
    while (i < count) : (i += 1) {
        const fv = locals[base + i];
        if (fv.tag() != .fn_val) continue;
        const f = fv.decodePtr(*Function);
        const cb = f.closure_bindings orelse continue;
        var j: u16 = 0;
        while (j < count) : (j += 1) {
            if (base + j < cb.len) cb[base + j] = locals[base + j];
        }
    }
}

/// `(binding [*v* e ...] body)` — push a per-thread dynamic frame.
/// JVM parallel-eval: all inits evaluate in the OUTER context first,
/// then all targets are validated dynamic (mirroring
/// `pushThreadBindings`'s per-Var check), then one frame is pushed for
/// the body. `defer popFrame()` pops on both normal return and an
/// error unwind (= JVM `finally`).
fn evalBinding(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.BindingNode) anyerror!Value {
    var frame: env_mod.BindingFrame = .{};
    defer frame.bindings.deinit(rt.gpa);
    // Pass 1: eval inits in the outer scope (side effects happen here,
    // before any validation — matches JVM hash-map construction order).
    // GC-ROOT: A6b — the frame's bindings map is OUTSIDE the walked
    // current_frame chain until pushFrame below, so already-evaluated init
    // values must root progressively while later inits allocate (D-556).
    const init_vals = try rt.gpa.alloc(Value, n.pairs.len);
    defer rt.gpa.free(init_vals);
    var af: ArgsFrame = undefined;
    af.push(init_vals.ptr);
    defer af.pop();
    for (n.pairs, 0..) |pair, i| {
        init_vals[i] = try eval(rt, env, locals, pair.value_expr);
        af.publish(i + 1);
        try frame.bindings.put(rt.gpa, pair.var_ptr, init_vals[i]);
    }
    // Pass 2: validate dynamic-ness before installing the frame.
    for (n.pairs) |pair| {
        if (!pair.var_ptr.flags.dynamic) {
            var name_buf: [512]u8 = undefined;
            const qualified = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ pair.var_ptr.ns.name, pair.var_ptr.name }) catch pair.var_ptr.name;
            return error_catalog.raise(.binding_target_not_dynamic, n.loc, .{ .@"var" = qualified });
        }
    }
    env_mod.pushFrame(&frame);
    // current_ns is a materialised view of *ns* (ADR-0085): if this frame
    // rebinds *ns*, refresh now so the body sees the bound ns; the deferred
    // refresh (declared before popFrame, so it runs AFTER it) restores the
    // outer ns on pop.
    defer env.refreshCurrentNs();
    defer env_mod.popFrame();
    env.refreshCurrentNs();
    return eval(rt, env, locals, n.body);
}

fn evalLoop(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.LoopNode) anyerror!Value {
    // Initial bindings — same shape as `let*`, but every recur returns
    // here to rewrite the same slots and re-enter the body.
    for (n.bindings) |b| {
        if (b.index >= locals.len)
            return error_catalog.raise(.slot_out_of_range, n.loc, .{ .form = "loop*", .index = b.index, .max = locals.len });
        locals[b.index] = try eval(rt, env, locals, b.value_expr);
    }
    // PERF: budget threadlocal hoisted out of the back-edge loop (a dyld TLV
    // call per iteration otherwise); writers are stack-disciplined around
    // callFn re-entries, so it cannot change between iterations — same
    // invariant as the vm.eval hoist [refs: O-055, D-450].
    const budget = eval_budget_mod.current;
    while (true) {
        // ADR-0125: in-process eval budget — TreeWalk loop back-edge (parity
        // with the VM back-edge poll). Unmetered = one optional unwrap.
        if (budget) |b| try b.tick(rt.io);
        if (eval(rt, env, locals, n.body)) |result| {
            return result;
        } else |err| switch (err) {
            error.RecurSignaled => {
                if (pending_recur_len != n.bindings.len)
                    return error_catalog.raise(.recur_arity_mismatch, n.loc, .{ .target = "loop*", .expected = n.bindings.len, .got = pending_recur_len });
                for (n.bindings, 0..) |b, i| {
                    locals[b.index] = pending_recur_buf[i];
                }
                pending_recur_len = 0;
            },
            else => return err,
        }
    }
}

fn evalRecur(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.RecurNode) anyerror!Value {
    if (n.args.len > pending_recur_buf.len)
        return error_catalog.raise(.recur_args_exceed_buffer, n.loc, .{ .got = n.args.len, .max = pending_recur_buf.len });
    // Evaluate **all** args before mutating any slot — otherwise a
    // recur arg that referenced an earlier binding would see the
    // partially-rewritten frame.
    //
    // D-557 REENTRANCY: evaluate into a LOCAL buffer, not the threadlocal
    // scratch — an arg's eval can force a lazy seq whose iterator loop
    // recurs (the `for` lowering's `:when`-miss arm), and that INNER recur
    // writes the same threadlocal, clobbering the outer recur's
    // already-evaluated args (the two-list-BFS `-nth on Long` corruption;
    // vm is immune — its recur args ride the operand stack). The
    // threadlocal is only written in the no-eval window between here and
    // the matching loop frame's drain, where no nested recur can fire.
    //
    // GC-ROOT: A6b — already-evaluated recur values are reachable only
    // through this buffer while a LATER arg's eval allocates (D-556).
    const scratch_base = tw_scratch.val_top;
    defer tw_scratch.val_top = scratch_base;
    const local_buf = try borrowVals(n.args.len, n.loc);
    var af: ArgsFrame = undefined;
    af.push(local_buf.ptr);
    defer af.pop();
    for (n.args, 0..) |*a, i| {
        local_buf[i] = try eval(rt, env, locals, a);
        af.publish(i + 1);
    }
    @memcpy(pending_recur_buf[0..n.args.len], local_buf[0..n.args.len]);
    pending_recur_len = @intCast(n.args.len);
    return error.RecurSignaled;
}

fn evalThrow(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.ThrowNode) anyerror!Value {
    const v = try eval(rt, env, locals, n.expr);
    dispatch.last_thrown_exception = v;
    // Stamp the live call stack onto a trace-less exception so the
    // throw carries frames like a catalog raise (ADR-0170 am1).
    ex_info_collection.stampTraceIfAbsent(rt, v, error_mod.currentStack());
    // Snapshot *error-context* now — the `binding` frame is still live
    // here, but is popped by `defer popFrame` as this error unwinds, so
    // the renderer cannot deref it later (ADR-0055 am2 / D-144).
    dispatch.last_thrown_context = error_mod.snapshotContext();
    return error.ThrownValue;
}

fn evalTry(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.TryNode) anyerror!Value {
    if (eval(rt, env, locals, n.body)) |result| {
        // Success path — finally still runs unconditionally. If
        // finally itself throws, that exception propagates and the
        // original result is dropped (matches Clojure JVM semantics).
        if (n.finally_body) |fb| {
            _ = try eval(rt, env, locals, fb);
        }
        return result;
    } else |err| {
        // Determine the thrown Value for catch-matching. Two sources
        // funnel into the SAME catch-clause loop (F-011 commonisation):
        //  - user `(throw v)`: error.ThrownValue + last_thrown_exception.
        //  - ADR-0060: a user-domain internal error (error_catalog) whose
        //    Kind maps to an exception class → synthesize a class-name-
        //    bearing ex_info from the threadlocal Info. internal_error /
        //    out_of_memory / not_implemented map to null = uncatchable.
        var thrown: ?Value = null;
        if (err == error.ThrownValue) {
            thrown = dispatch.last_thrown_exception orelse return error_catalog.raiseInternal(n.loc, "ThrownValue without last_thrown_exception");
        } else if (error_mod.peekLastError()) |info| {
            if (host_class.kindToHostClass(info.kind)) |class| {
                // Synthesize ONCE: the internal error becomes a thrown
                // exception Value and propagates as error.ThrownValue
                // thereafter — identical to a user throw, identical to the
                // VM handler path (parity). A truly uncaught error (no
                // enclosing try) never reaches here, so it keeps its raw
                // Zig error + `[kind]` CLI header.
                const synth = try ex_info_collection.allocExceptionLoc(rt, info.message, class, info.location, info.trace);
                dispatch.last_thrown_exception = synth;
                error_mod.clearLastError();
                thrown = synth;
            }
        }
        if (thrown) |tv| {
            for (n.catch_clauses) |cc| {
                if (try catchMatches(rt, cc.target, tv)) {
                    dispatch.last_thrown_exception = null;
                    dispatch.last_thrown_context = null;
                    if (cc.binding_index >= locals.len)
                        return error_catalog.raise(.slot_out_of_range, cc.loc, .{ .form = "catch", .index = cc.binding_index, .max = locals.len });
                    locals[cc.binding_index] = tv;
                    const caught = eval(rt, env, locals, cc.body);
                    if (n.finally_body) |fb| {
                        _ = try eval(rt, env, locals, fb);
                    }
                    return caught;
                }
            }
            // No catch matched — finally runs, then re-raise as a thrown
            // value (last_thrown_exception holds `tv`), so the outer frame's
            // ThrownValue arm matches it.
            if (n.finally_body) |fb| {
                _ = try eval(rt, env, locals, fb);
            }
            return error.ThrownValue;
        }
        // Uncatchable (internal_error / out_of_memory / not_implemented /
        // a non-catalog Zig error such as OOM) — finally for resource
        // release, then bubble with the `[kind]` Info intact.
        if (n.finally_body) |fb| {
            _ = eval(rt, env, locals, fb) catch {};
        }
        return err;
    }
}

fn catchMatches(rt: *Runtime, target: node_mod.TryNode.CatchTarget, thrown: Value) !bool {
    return switch (target) {
        // Row 7.11 cycle 2 (D-077): delegate to the shared host-class
        // hierarchy. The VM backend mirrors this arm at vm.zig:594.
        .class_name => |name| host_class.matches(thrown, name),
        // Row 14.5 (D-014b): keyword target matches when the thrown
        // is an ex-info whose data map carries `:type` equal (by
        // interned identity) to the catch keyword. The VM lowering
        // for this arm rides ADR-0036 VM-DEFER per compiler.zig.
        .type_keyword => |kw_val| blk: {
            if (thrown.tag() != .ex_info) break :blk false;
            const data_v = ex_info_collection.data(thrown);
            const type_kw = (try keyword_mod.intern(rt, null, "type"));
            const got = map_collection.get(data_v, type_kw) catch break :blk false;
            break :blk @intFromEnum(got) == @intFromEnum(kw_val);
        },
    };
}

/// GC-ROOT: A6b — a progressive argument-evaluation root frame (D-555/D-556).
/// The vm's operand stack (A1) roots partially-evaluated call arguments; the
/// tree_walk twin is this frame over the caller's stack buffer. `publish`
/// after each evaluated slot, so a mid-eval collect during a LATER argument's
/// evaluation marks every earlier result (and the callee/receiver in slot 0).
/// Without it, a fresh heap value (e.g. a `(str …)` result) held only in the
/// args buffer is swept and its cell recycled — the corrupted-string
/// integer-overflow panic class. [ref: .dev/gc_rooting.md §A]
const ArgsFrame = struct {
    sp: u16,
    frame: root_set.EvalFrame,

    fn push(self: *ArgsFrame, buf: [*]const Value) void {
        self.sp = 0;
        self.frame = .{ .stack = buf, .sp = &self.sp, .locals = &.{}, .parent = root_set.eval_frame_head };
        root_set.eval_frame_head = &self.frame;
    }
    fn publish(self: *ArgsFrame, filled: usize) void {
        self.sp = @intCast(filled);
    }
    fn pop(self: *ArgsFrame) void {
        root_set.eval_frame_head = self.frame.parent;
    }
};

fn evalCall(rt: *Runtime, env: *Env, locals: []Value, n: node_mod.CallNode) !Value {
    const callee = try eval(rt, env, locals, n.callee);
    // Slot 0 carries the callee; args fill 1..; the frame publishes each.
    if (n.args.len > MAX_LOCALS)
        return error_catalog.raise(.call_args_exceed_max_locals, n.loc, .{ .got = n.args.len, .max = MAX_LOCALS });
    const val_base = tw_scratch.val_top;
    const loc_base = tw_scratch.loc_top;
    defer {
        tw_scratch.val_top = val_base;
        tw_scratch.loc_top = loc_base;
    }
    const args_buf = try borrowVals(n.args.len + 1, n.loc);
    const arg_locs = try borrowLocs(n.args.len, n.loc);
    args_buf[0] = callee;
    var af: ArgsFrame = undefined;
    af.push(args_buf.ptr);
    defer af.pop();
    af.publish(1);
    for (n.args, 0..) |*a, i| {
        args_buf[1 + i] = try eval(rt, env, locals, a);
        af.publish(2 + i);
        arg_locs[i] = a.loc();
    }
    const args = args_buf[1 .. 1 + n.args.len];
    if (rt.vtable) |vt| {
        // ADR-0118 cycle 2.5: publish per-arg locs so a failing primitive can
        // resolve an arg-precise caret; restore the parent's on return.
        const prev = error_mod.swapArgSources(arg_locs[0..n.args.len]);
        defer _ = error_mod.swapArgSources(prev);
        return vt.callFn(rt, env, callee, args, n.loc);
    }
    return error_catalog.raiseInternal(n.loc, "Runtime vtable not installed; cannot dispatch call");
}

// --- Backend's callFn (registered as rt.vtable.callFn) ---

/// The trace-visibility DISCIPLINE (ADR-0119 / D-332): a trace shows the
/// USER's call chain and elides cw's own implementation, by a single uniform
/// rule rather than ad-hoc per-fn choices. A frame is USER-visible iff its
/// owning namespace is a user namespace. cw reserves `clojure.*` and `cljw.*`
/// for its embedded stdlib (the `bootstrap.lookupEmbeddedFile` set); a frame in
/// those — or with no namespace at all (an unnamed internal / host-built fn) —
/// is implementation, not the user's bug, so it is elided. This makes the
/// builtin / `.clj`-stdlib / AOT / unnamed split uniform: provenance is decided
/// by namespace, not by how the callable happens to be implemented. (Diverges
/// from clj, which shows `clojure.core` frames — see AD-024.)
fn isUserNs(ns: ?[]const u8) bool {
    // Trace-visibility SSOT lives in error_mod (shared with the VM's interop
    // frame push, D-326); calleeFrame's IFn-path gate delegates to it.
    return error_mod.isUserTraceNs(ns);
}

/// Build the `Trace:` frame for a callable, or `null` to ELIDE it. Named
/// callables (fn / multimethod / protocol method) carry their name+ns on the
/// VALUE (Stage 1); the frame is kept only when `isUserNs` (above). Builtins
/// (host), data-as-IFn (keyword / collection), and `.var_ref` (its re-dispatch's
/// inner `.fn_val` pushes) are elided unconditionally.
pub fn calleeFrame(callee: Value, loc: SourceLocation) ?error_mod.StackFrame {
    return switch (callee.tag()) {
        .fn_val => blk: {
            const f = callee.decodePtr(*const Function);
            if (!isUserNs(f.defining_ns)) break :blk null;
            break :blk .{ .fn_name = f.name, .ns = f.defining_ns, .file = loc.file, .line = loc.line, .column = loc.column };
        },
        .multi_fn => blk: {
            const mf = callee.decodePtr(*const multimethod_mod.MultiFn);
            const sym = symbol_mod.asSymbol(mf.name);
            if (!isUserNs(sym.ns)) break :blk null;
            break :blk .{ .fn_name = sym.name, .ns = sym.ns, .file = loc.file, .line = loc.line, .column = loc.column };
        },
        .protocol_fn => blk: {
            const pf = protocol_mod.asProtocolFn(callee);
            const fqcn = pf.descriptor.fqcn();
            if (!isUserNs(fqcn)) break :blk null;
            break :blk .{ .fn_name = pf.methodName(), .ns = fqcn, .file = loc.file, .line = loc.line, .column = loc.column };
        },
        else => null,
    };
}

/// PERF: the `.builtin_fn` half of `treeWalkCall`, for a backend that has
/// ALREADY proven the callee is a builtin (the VM's `op_call` slow path). It
/// reproduces `treeWalkCall`'s observable prologue for a builtin EXACTLY —
/// publish the consult env for the call's whole extent (ADR-0129), advance the
/// CALLER's trace frame to this call site (D-334) — and skips only work a
/// builtin provably cannot need: the `calleeFrame` switch (a builtin never
/// frames: its ns is host, not user) and the vtable indirection. A builtin
/// never pushes a frame, so there is no pop to balance. [refs: O-064]
pub fn callBuiltinDirect(rt: *Runtime, env: *Env, callee: Value, args: []const Value, loc: SourceLocation) anyerror!Value {
    const saved_consult_env = dispatch.current_env;
    dispatch.current_env = env;
    defer dispatch.current_env = saved_consult_env;
    error_mod.updateTopFrame(loc);
    const fn_ptr = callee.asBuiltinFn(dispatch.BuiltinFn);
    return fn_ptr(rt, env, args, loc);
}

/// `dispatch.CallFn` implementation. Dispatches on the callee's tag:
/// `.fn_val` evaluates the body; `.builtin_fn` calls the C function
/// directly.
pub fn treeWalkCall(
    rt: *Runtime,
    env: *Env,
    callee: Value,
    args: []const Value,
    loc: SourceLocation,
) anyerror!Value {
    // ADR-0129: publish the ambient eval Env so Layer-0 key-hash / key-equiv
    // consults (equal.hashConsult / eqConsult at the HAMT key sites) can
    // dispatch a deftype/reify's user hasheq / equiv. Save→set→restore for
    // nesting. This is the single both-backend value-producing call choke point
    // (VM op_call routes here via vt.callFn); driver.evalForm arms the
    // pre-first-call top-level-form window.
    const saved_consult_env = dispatch.current_env;
    dispatch.current_env = env;
    defer dispatch.current_env = saved_consult_env;
    // ADR-0119 Stage 2: push a runtime call-stack frame for named callables so
    // an uncaught error renders a `Trace:`. Pop on BOTH success and unwind
    // (recur/try/reduced-safe) via `defer`. The single shared choke point covers
    // both backends (VM op_call routes here through vt.callFn).
    // D-334: advance the CALLER's frame (current top) to this call's site
    // before pushing the callee — the caller is now executing here, so its
    // trace frame shows its own file/line (matching its ns), not the site it
    // was originally pushed at.
    error_mod.updateTopFrame(loc);
    const pushed = if (calleeFrame(callee, loc)) |fr| error_mod.pushFrame(fr) else false;
    defer if (pushed) error_mod.popFrame();
    return switch (callee.tag()) {
        .fn_val => callFunction(rt, env, callee, args, loc),
        .builtin_fn => callBuiltin(rt, env, callee, args, loc),
        .multi_fn => multimethod_mod.callMultiFn(rt, env, callee, args, loc),
        .protocol_fn => callProtocolFn(rt, env, callee, args, loc),
        // Data structures + keywords as IFn (D-085): (:k m) / (m k) /
        // (#{…} x) / ([…] i) / (entry i). Routes through the same dispatch so
        // the VM, `apply`, and `(map :k coll)` all get it for free. A
        // `.map_entry` is clj's 2-vector AMapEntry, callable like a vector.
        // A LIVE transient is callable like the persistent collection it will
        // become (D-199 read-only surface). `get` / `contains?` / `count`
        // already accepted one; the call path did not, so `((transient m) :k)`
        // raised value_not_callable. Routed through the same shared invoke, so
        // the VM gets it here too (this switch is the single both-backend call
        // choke point) and the ADR-0036 parity contract stays unengaged.
        .keyword, .symbol, .array_map, .hash_map, .hash_set, .vector, .sub_vector, .sorted_map, .sorted_set, .map_entry, .transient_map, .transient_set, .transient_vector => lookup_mod.invoke(rt, env, callee, args, loc),
        // Var-as-IFn (D-231): a runtime `.var_ref` Value (from `#'f` /
        // `(var f)` / `(resolve 'f)`) in call position derefs to its current
        // value (thread binding else root) and re-dispatches — clj's Var IFn
        // delegation. This is the `((resolve 'f) args)` path nREPL/cider eval
        // rides. A var holding a non-fn falls through to value_not_callable.
        .var_ref => treeWalkCall(rt, env, callee.decodePtr(*const Var).deref(), args, loc),
        // IFn deftype/reify (D-280d6 functional): an instance implementing
        // clojure.lang.IFn `-invoke` is callable as `(inst args…)`. `-invoke`
        // receives (this, …args). Falls through to value_not_callable when the
        // instance does not implement IFn. Shared treeWalkCall = both backends.
        .typed_instance, .reified_instance => callIFnInstance(rt, env, callee, args, loc),
        else => |t| error_catalog.raise(.value_not_callable, loc, .{ .actual = @tagName(t) }),
    };
}

/// `(inst args…)` on an IFn deftype/reify. Out of line (`noinline`) so its
/// CallSite + arg copy are not part of `treeWalkCall`'s frame, which every
/// call of every backend pays (ADR-0195 native budget).
noinline fn callIFnInstance(rt: *Runtime, env: *Env, callee: Value, args: []const Value, loc: SourceLocation) anyerror!Value {
    var cs: dispatch.CallSite = .{};
    const inv_args = try rt.gpa.alloc(Value, args.len + 1);
    defer rt.gpa.free(inv_args);
    inv_args[0] = callee;
    @memcpy(inv_args[1..], args);
    if (try dispatch.dispatchOrNull(rt, env, &cs, callee, "IFn", "-invoke", inv_args, loc)) |v| return v;
    return error_catalog.raise(.value_not_callable, loc, .{ .actual = @tagName(callee.tag()) });
}

/// Dispatch `(m receiver args...)` where `m` is a `.protocol_fn`
/// Value. The receiver is `args[0]` (cw v1 mirrors JVM Clojure's
/// "first arg is the dispatch target" convention); the impl
/// fn (typically `(fn* [this ...] body)`) receives the receiver as
/// its first parameter, so the FULL `args` slice (receiver +
/// remaining) flows through to `dispatch.dispatch` → `vt.callFn`.
/// CallSite is stack-allocated per call. (Compiled method dispatch
/// uses an analyzer-arena-owned, inline-cached CallSite via
/// `op_method_call`; this protocol-fn path keeps a per-call CallSite,
/// so every invocation pays one method_table linear scan — small N,
/// Clojure protocols typically ≤ 8 methods.)
pub noinline fn callProtocolFn(rt: *Runtime, env: *Env, callee: Value, args: []const Value, loc: SourceLocation) anyerror!Value {
    if (args.len < 1)
        return error_catalog.raise(.arity_below_min, loc, .{ .fn_name = "protocol-fn", .got = args.len, .min = 1 });
    const pfn = protocol_mod.asProtocolFn(callee);
    const receiver = args[0];
    // D-314 / ADR-0144: `:extend-via-metadata true` protocols dispatch via the
    // receiver's metadata (per-VALUE) ahead of the per-type impl. It MUST run
    // before `dispatch.dispatchCached` (which owns the per-TYPE ProtocolFn cache), so a
    // meta hit never poisons the type cache. Gated on the flag → other protocols
    // pay nothing. Both backends share this entry (VM wires callFn=treeWalkCall).
    if (try meta_mod.metaDispatch(rt, env, pfn.descriptor, receiver, pfn.methodName(), args, loc)) |v| return v;
    return dispatch.dispatchCached(
        rt,
        env,
        pfn.cache(),
        receiver,
        pfn.descriptor.fqcn(),
        pfn.methodName(),
        args,
        loc,
    );
}

/// How `& rest` is bound from the trailing args. `wrap` cons-packs the
/// trailing args into a fresh one-element-or-more list — the correct,
/// default behaviour for EVERY normal call (incl. a single seq-shaped
/// arg: `((fn [a & xs] xs) 1 '(2 3))` → `xs = ((2 3))`). `bind_direct`
/// binds a single seq-shaped trailing arg straight to `& rest` (no
/// re-cons, lazy-preserving) — used ONLY by `apply`'s spread (ADR-0042
/// am1). The mode is an explicit typed parameter, not shared state: the
/// original shape-only gate (and cw v0's `apply_rest_is_seq` threadlocal)
/// conflated apply-spread with a normal single-seq-arg call (a
/// correctness bug ADR-0042's own Decision rejected on F-002 grounds).
pub const RestMode = enum { wrap, bind_direct };

/// Generic fn call — the entry every backend reaches via `vtable.callFn`.
/// Always cons-wraps `& rest` (unconditionally correct).
pub fn callFunction(rt: *Runtime, env: *Env, fn_val: Value, args: []const Value, loc: SourceLocation) !Value {
    return callMethodImpl(rt, env, fn_val, args, loc, .wrap);
}

/// ADR-0042 am1: `apply`'s lazy-preserving entry. `args = [leading…,
/// rest_seq]`; `applyVariadic` has verified the callee is a
/// variadic fn whose `& rest` should bind `rest_seq` DIRECTLY. Distinct
/// from `callFunction` so the generic path stays wrap-only — no flag, no
/// shared mutable state, the signal is the in-band `RestMode` argument.
pub fn callFunctionBindingRest(rt: *Runtime, env: *Env, fn_val: Value, args: []const Value, loc: SourceLocation) !Value {
    return callMethodImpl(rt, env, fn_val, args, loc, .bind_direct);
}

/// Shared call-frame binder — the ONE source of the activation-record
/// layout. Selecting the method is the caller's job; this computes the
/// exact frame-slot window, nil-inits it, replays the closure snapshot,
/// copies the fixed args, and binds `& rest`. Returns `fs` (the live
/// window is `locals[0..fs]`). Extracted from `callMethodImpl` so the
/// binding logic is single-source (F-011): the in-VM call-frame lever
/// (the §9.2.S perf-parity work flattening `op_call`) reuses this exact
/// binder rather than re-deriving the closure/arg/rest layout, so the two
/// activation paths cannot drift.
/// The exact slot window a call of method `m` binds and runs in: `fs`.
// PERF: init + GC-root only the slots this method actually uses, not all 256
// — cuts the ~2 KB per-call nil-init on the hottest path [refs: O-015]
// ADR-0130 frame-rooting: m.frame_slots is the analyzer's exact per-method
// high-water (≥ arg_region by construction; the @max defends a runtime/compile
// slot_base skew). Sentinel 0 (a no-arg/no-local/no-capture body, or a
// non-analyzer FnMethod) falls back to the full MAX_LOCALS. A too-low fs is a
// GC UAF / slot_out_of_range (the O-005 failure modes) — locked by the
// CLJW_GC_TORTURE `nested_deep` e2e.
pub fn frameSlots(f: *const Function, m: *const FunctionMethod, loc: SourceLocation) !usize {
    const arg_region: usize = @as(usize, f.slot_base) + m.arity + @intFromBool(m.has_rest);
    const fs: usize = if (m.frame_slots == 0) MAX_LOCALS else @max(@as(usize, m.frame_slots), arg_region);
    if (fs > MAX_LOCALS)
        return error_catalog.raise(.fn_frame_exceeds_max_locals, loc, .{ .base = f.slot_base, .arity = m.arity, .max = MAX_LOCALS });
    return fs;
}

pub fn bindCallFrame(
    rt: *Runtime,
    f: *const Function,
    m: *const FunctionMethod,
    args: []const Value,
    locals: []Value,
    rest_mode: RestMode,
    loc: SourceLocation,
) !usize {
    const fs = try frameSlots(f, m, loc);
    std.debug.assert(locals.len >= fs);
    @memset(locals[0..fs], .nil_val);
    if (f.closure_bindings) |snap| {
        @memcpy(locals[0..snap.len], snap);
    }
    for (args[0..m.arity], 0..) |v, i| {
        locals[f.slot_base + i] = v;
    }
    if (m.has_rest) {
        // apply has normalized its tail to an ISeq. Intent, not a closed
        // tag list, distinguishes spreading from an ordinary call.
        if (rest_mode == .bind_direct and args.len == m.arity + 1) {
            locals[f.slot_base + m.arity] = args[m.arity];
        } else {
            // Cons-wrap the trailing args (those past `m.arity`). JVM
            // Clojure binds `& rest` to a seq view; cw v1 builds the
            // simpler heap List (Cons chain). Empty trailing → nil per
            // `(defn f [& xs] xs) → (f)` returning nil.
            var rest_list: Value = .nil_val;
            var i: usize = args.len;
            while (i > m.arity) {
                i -= 1;
                rest_list = try list_mod.consHeap(rt, args[i], rest_list);
            }
            locals[f.slot_base + m.arity] = rest_list;
        }
    }
    return fs;
}

fn callMethodImpl(rt: *Runtime, env: *Env, fn_val: Value, args: []const Value, loc: SourceLocation, rest_mode: RestMode) !Value {
    // PERF: no per-call locals buffer on the native stack: callMethodBody
    // borrows an exact-size window from `tw_scratch`, which neither
    // 0xaa-fills in ReleaseSafe (O-080's original goal) nor costs native stack
    // per re-entry (PR #80 recursion depth) [refs: O-064, O-080]
    return callMethodBody(rt, env, fn_val, args, loc, rest_mode);
}

fn callMethodBody(rt: *Runtime, env: *Env, fn_val: Value, args: []const Value, loc: SourceLocation, rest_mode: RestMode) !Value {
    const f = fn_val.decodePtr(*Function);
    if (f.native_call) |call| return call(rt, env, fn_val, args, loc, rest_mode);
    // Row 7.8 cycle 1 (ADR-0041): linear scan over `methods`, fixed-
    // arity wins on exact match; fall through to `variadic` when
    // `args.len >= variadic.arity`. Single-arity fns produce a
    // 1-element `methods` slice = same code path.
    const selected = if (rest_mode == .bind_direct)
        (if (f.variadic) |*method| method else null)
    else
        selectMethod(f, args.len);
    const m: *const FunctionMethod = selected orelse {
        return raiseArityNotMatched(f, args.len, loc);
    };
    return runBoundMethod(rt, env, fn_val, f, m, args, loc, rest_mode);
}

/// PERF: the frame-binding + body-running half of a call, split out of
/// `callMethodBody` so a caller that has ALREADY resolved `f` + `m` (a native
/// HOF's per-element loop, e.g. `reduce`'s range / vector fast arms) can
/// re-enter it without repeating method selection, the callee tag dispatch and
/// the `treeWalkCall` prologue (consult-env save, `calleeFrame` switch). The
/// binder (`bindCallFrame`) and the body dispatch (the `evalChunk` hook, else
/// the Node walk) are unchanged, so the two activation paths cannot drift
/// (F-011 single-source activation layout). [refs: O-064]
pub fn runBoundMethod(rt: *Runtime, env: *Env, fn_val: Value, f: *const Function, m: *const FunctionMethod, args: []const Value, loc: SourceLocation, rest_mode: RestMode) !Value {
    // GC-ROOT: A6 — tree_walk fn activation roots its live slot window +
    // the EXECUTING callee for the call's whole extent (D-555; the sibling
    // of vm.eval's A1 frame). Without the window, a mid-eval auto-collect
    // (ADR-0164) sweeps any heap value reachable ONLY through a local slot —
    // the sym-meta / gc_torture tree_walk-only corruption class. The frame
    // is installed BEFORE bindCallFrame because the binder's `& rest`
    // consHeap can itself collect while the callee is otherwise held only as
    // a raw `*Function` (ADR-0184 A, DA gap 1) — the callee slot must
    // already be live then; the locals window starts empty and is widened
    // to the bound slots after the binder returns. [ref: .dev/gc_rooting.md §A]
    // The window comes from `tw_scratch`, not the native stack, sized to the
    // method's exact frame (`frameSlots`, the binder's own computation).
    const scratch_base = tw_scratch.val_top;
    defer tw_scratch.val_top = scratch_base;
    const locals = try borrowVals(try frameSlots(f, m, loc), loc);
    var gc_stack: [1]Value = .{.nil_val};
    var gc_sp: u16 = 0;
    var gc_frame: root_set.EvalFrame = .{
        .stack = &gc_stack,
        .sp = &gc_sp,
        .locals = locals[0..0],
        .callee = fn_val,
        .parent = root_set.eval_frame_head,
    };
    root_set.eval_frame_head = &gc_frame;
    defer root_set.eval_frame_head = gc_frame.parent;

    const fs = try bindCallFrame(rt, f, m, args, locals, rest_mode, loc);
    gc_frame.locals = locals[0..fs];
    // VM backend hook: when this method carries compiled bytecode and
    // the vtable has the `evalChunk` slot wired (vm.installVTable), run
    // the chunk instead of walking the Node body. The TreeWalk backend
    // leaves `evalChunk` null and always reaches the `eval(...)` line.
    if (m.bytecode) |chunk| {
        if (rt.vtable) |vt| {
            if (vt.evalChunk) |ec| return ec(rt, env, locals[0..fs], @ptrCast(chunk));
        }
    }
    // A deserialized (AOT) fn has bytecode but only a sentinel body; it must
    // run via the VM `evalChunk` path above. Reaching the tree_walk body
    // here means a deserialized fn was called on a backend without
    // `evalChunk` wired — surface it rather than silently walking the nil
    // sentinel (ADR-0034 am2 A2-D3).
    if (m.body == &deserialized_fn_body)
        return error_catalog.raise(.feature_not_supported, .{}, .{
            .name = "deserialized function on a backend without VM evalChunk",
        });
    // A tail `recur` in the fn body re-enters here with the parameter
    // slots rebound — JVM treats a fn as an implicit `loop*` over its
    // params (D-090). Mirrors `evalLoop`'s catch, targeting the param
    // slots `[slot_base, slot_base + arity (+rest)]`. A `recur` inside an
    // enclosing `loop*` unwinds to that `evalLoop` first (inner frame), so
    // only fn-tail recurs reach this catch.
    const recur_arity: u16 = m.arity + @intFromBool(m.has_rest);
    // PERF: budget threadlocal hoisted out of the back-edge loop — same
    // invariant as the evalLoop hoist above [refs: O-055, D-450].
    const budget = eval_budget_mod.current;
    while (true) {
        // ADR-0125: in-process eval budget — TreeWalk fn-tail-recur back-edge
        // (parity with the VM + loop* polls). Unmetered = one optional unwrap.
        if (budget) |b| try b.tick(rt.io);
        if (eval(rt, env, locals[0..fs], m.body)) |result| {
            return result;
        } else |err| switch (err) {
            error.RecurSignaled => {
                if (pending_recur_len != recur_arity)
                    return error_catalog.raise(.recur_arity_mismatch, loc, .{ .target = "fn*", .expected = recur_arity, .got = pending_recur_len });
                for (0..recur_arity) |i| {
                    locals[f.slot_base + i] = pending_recur_buf[i];
                }
                pending_recur_len = 0;
            },
            else => return err,
        }
    }
}

/// PERF: resolved-callee entry — `runBoundMethod` with the method already in
/// hand and the standard `.wrap` rest mode (the shape every generic call uses).
/// A caller that hoists `selectMethod` out of its element loop calls this
/// instead of `vt.callFn`, skipping the whole dispatch prologue while binding
/// the frame and running the body through the identical path. [refs: O-064]
pub fn callMethodResolved(rt: *Runtime, env: *Env, fn_val: Value, f: *const Function, m: *const FunctionMethod, args: []const Value, loc: SourceLocation) !Value {
    return runBoundMethod(rt, env, fn_val, f, m, args, loc, .wrap);
}

pub fn selectMethod(f: *const Function, n: usize) ?*const FunctionMethod {
    for (f.methods) |*m| {
        if (m.arity == n) return m;
    }
    if (f.variadic) |*v| {
        if (n >= v.arity) return v;
    }
    return null;
}

// `noinline`: its 256-byte message buffer must not land in callMethodImpl's
// frame, which every native eval re-entry pays (ADR-0195 budget).
noinline fn raiseArityNotMatched(f: *const Function, got: usize, loc: SourceLocation) anyerror {
    // For single-arity fixed fns, preserve the existing
    // arity_not_expected / arity_below_min diagnostics so existing
    // user-visible error text stays stable.
    if (f.variadic == null and f.methods.len == 1) {
        return error_catalog.raise(.arity_not_expected, loc, .{ .fn_name = "fn", .got = got, .expected = f.methods[0].arity });
    }
    if (f.variadic) |v| {
        if (f.methods.len == 0) {
            return error_catalog.raise(.arity_below_min, loc, .{ .fn_name = "fn", .got = got, .min = v.arity });
        }
    }
    // Multi-arity: build a "1, 2, or [3 & rest]" string for the message.
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var first = true;
    for (f.methods) |m| {
        if (!first) w.print(", ", .{}) catch break;
        w.print("{d}", .{m.arity}) catch break;
        first = false;
    }
    if (f.variadic) |v| {
        if (!first) w.print(", or ", .{}) catch {};
        w.print("[{d} & rest]", .{v.arity}) catch {};
    }
    return error_catalog.raise(.arity_not_expected_multi, loc, .{ .fn_name = "fn", .got = got, .arities = w.buffered() });
}

fn callBuiltin(rt: *Runtime, env: *Env, callee: Value, args: []const Value, loc: SourceLocation) !Value {
    // `.builtin_fn` carries the 48-bit fn pointer in the Value itself.
    const fn_ptr = callee.asBuiltinFn(dispatch.BuiltinFn);
    return fn_ptr(rt, env, args, loc);
}

// --- VTable installer ---

/// Populate `rt.vtable` with the TreeWalk callbacks. Call once at
/// startup, after `Runtime.init` and `Env.init`. Macro expansion is
/// **not** installed here — it lives in `eval/macro_dispatch.zig` and
/// is threaded explicitly into `analyze`. See ADR 0001.
pub fn installVTable(rt: *Runtime) void {
    rt.vtable = .{
        .callFn = &treeWalkCall,
        .valueTypeKey = &valueTypeKey,
    };
}

pub fn valueTypeKey(v: Value) []const u8 {
    return @tagName(v.tag());
}

// --- tests ---

const testing = std.testing;
const Reader = @import("../reader.zig").Reader;
const analyze = @import("../analyzer/analyzer.zig").analyze;
const macro_dispatch = @import("../macro_dispatch.zig");

const TestFixture = struct {
    threaded: std.Io.Threaded,
    rt: Runtime,
    env: Env,
    arena: std.heap.ArenaAllocator,
    macro_table: macro_dispatch.Table,

    fn init(self: *TestFixture, alloc: std.mem.Allocator) !void {
        self.threaded = std.Io.Threaded.init(alloc, .{});
        self.rt = Runtime.init(self.threaded.io(), alloc);
        self.env = try Env.init(&self.rt);
        self.arena = std.heap.ArenaAllocator.init(alloc);
        self.macro_table = macro_dispatch.Table.init(alloc);
        installVTable(&self.rt);
    }

    fn deinit(self: *TestFixture) void {
        self.macro_table.deinit();
        self.arena.deinit();
        self.env.deinit();
        self.rt.deinit();
        self.threaded.deinit();
    }

    fn evalStr(self: *TestFixture, source: []const u8) !Value {
        // ADR-0169: tests own the analysis bracket like every seam does
        // (kept open through the eval, mirroring the production seams).
        var af: root_set.AnalysisFrame = undefined;
        root_set.beginAnalysis(&af, self.rt.gc.infra);
        defer root_set.endAnalysis(&af);
        var reader = Reader.init(self.arena.allocator(), source);
        const form = (try reader.read()) orelse return error.ReadEmpty;
        const node = try analyze(self.arena.allocator(), &self.rt, &self.env, null, form, &self.macro_table);
        var locals: [MAX_LOCALS]Value = [_]Value{.nil_val} ** MAX_LOCALS;
        return eval(&self.rt, &self.env, &locals, node);
    }
};

// Built-in `+` used by the Phase-2 exit-criterion smoke tests. Phase
// 2.7 / 2.8 land the proper version under `lang/primitive/math.zig`;
// inlining a minimal one here keeps this test-only and avoids the
// upward import (zone violation) into lang/.
fn builtinPlus(rt: *Runtime, env: *Env, args: []const Value, loc: SourceLocation) anyerror!Value {
    _ = rt;
    _ = env;
    _ = loc;
    var sum: i64 = 0;
    for (args) |v| {
        sum += switch (v.tag()) {
            .integer => @as(i64, v.asInteger()),
            else => return error.PlusArgNotInteger,
        };
    }
    return Value.initInteger(sum);
}

fn allocFunctionFailingHarness(alloc_inner: std.mem.Allocator) !void {
    var th = std.Io.Threaded.init(alloc_inner, .{});
    defer th.deinit();
    var rt = Runtime.init(th.io(), alloc_inner);
    defer rt.deinit();
    // Minimal FnNode reaching allocFunction's slot_base == 0 path
    // (no closure). The body Node lives on the stack — allocFunction
    // only stores the pointer, never dereferences it during alloc.
    const body = node_mod.Node{ .constant = .{ .value = .nil_val } };
    const methods = [_]node_mod.FnMethod{.{
        .arity = 0,
        .params = &.{},
        .body = &body,
    }};
    const fn_node = node_mod.FnNode{
        .methods = &methods,
        .slot_base = 0,
    };
    _ = try allocFunction(&rt, fn_node, &.{});
}

test "allocFunction returns OOM without leaking under each allocation failure (uniform errdefer)" {
    try testing.checkAllAllocationFailures(testing.allocator, allocFunctionFailingHarness, .{});
}

test "Function is 8-byte aligned (NaN boxing safety)" {
    try testing.expectEqual(@as(usize, 8), @alignOf(Function));
}

test "eval atoms: nil / true / 42" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    try testing.expectEqual(Value.nil_val, try fix.evalStr("nil"));
    try testing.expectEqual(Value.true_val, try fix.evalStr("true"));
    try testing.expectEqual(@as(i48, 42), (try fix.evalStr("42")).asInteger());
}

test "eval (if true 1 2) and (if false 1 2)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    try testing.expectEqual(@as(i48, 1), (try fix.evalStr("(if true 1 2)")).asInteger());
    try testing.expectEqual(@as(i48, 2), (try fix.evalStr("(if false 1 2)")).asInteger());
}

test "eval (if false 1) without else returns nil" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();
    try testing.expectEqual(Value.nil_val, try fix.evalStr("(if false 1)"));
}

test "eval (do 1 2 3) returns the last form" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();
    try testing.expectEqual(@as(i48, 3), (try fix.evalStr("(do 1 2 3)")).asInteger());
}

test "eval (let* [x 1 y 2] y)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();
    try testing.expectEqual(@as(i48, 2), (try fix.evalStr("(let* [x 1 y 2] y)")).asInteger());
}

test "eval (def x 42) creates a Var; subsequent x returns 42" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    _ = try fix.evalStr("(def x 42)");
    const user = fix.env.findNs("user").?;
    const v = user.resolve("x").?;
    try testing.expectEqual(@as(i48, 42), v.root.asInteger());

    try testing.expectEqual(@as(i48, 42), (try fix.evalStr("x")).asInteger());
}

test "eval (quote nil) returns nil" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();
    try testing.expectEqual(Value.nil_val, try fix.evalStr("(quote nil)"));
}

test "eval (fn* [x] x) returns a callable .fn_val" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const r = try fix.evalStr("(fn* [x] x)");
    try testing.expect(r.tag() == .fn_val);
}

test "eval ((fn* [x] x) 41) → 41 (Phase-2 exit criterion 2/2)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const r = try fix.evalStr("((fn* [x] x) 41)");
    try testing.expectEqual(@as(i48, 41), r.asInteger());
}

test "eval (def id (fn* [x] x)) (id 7) → 7" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    _ = try fix.evalStr("(def id (fn* [x] x))");
    try testing.expectEqual(@as(i48, 7), (try fix.evalStr("(id 7)")).asInteger());
}

test "eval calls a built-in registered through Env.intern" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "+", Value.initBuiltinFn(&builtinPlus), null);

    try testing.expectEqual(@as(i48, 3), (try fix.evalStr("(+ 1 2)")).asInteger());
}

test "eval (let* [x 1] (+ x 2)) → 3 (Phase-2 exit criterion 1/2)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "+", Value.initBuiltinFn(&builtinPlus), null);

    try testing.expectEqual(@as(i48, 3), (try fix.evalStr("(let* [x 1] (+ x 2))")).asInteger());
}

test "eval ((fn* [x] (+ x 1)) 41) → 42 (Phase-2 exit criterion combined)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "+", Value.initBuiltinFn(&builtinPlus), null);

    try testing.expectEqual(@as(i48, 42), (try fix.evalStr("((fn* [x] (+ x 1)) 41)")).asInteger());
}

test "calling a non-callable Value yields NotCallable" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "x", Value.initInteger(7), null);
    try testing.expectError(error.TypeError, fix.evalStr("(x 1 2)"));
}

test "calling a fn with wrong arity yields ArityMismatch" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    _ = try fix.evalStr("(def id (fn* [x] x))");
    try testing.expectError(error.ArityError, fix.evalStr("(id 1 2)"));
}

test "non-callable callee populates last_error with eval phase" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "x", Value.initInteger(7), null);

    error_mod.clearLastError();
    try testing.expectError(error.TypeError, fix.evalStr("(x 1 2)"));
    const info = error_mod.getLastError() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(error_mod.Kind.type_error, info.kind);
    try testing.expectEqual(error_mod.Phase.eval, info.phase);
    try testing.expect(std.mem.find(u8, info.message, "Cannot call value") != null);
}

test "wrong arity populates last_error with eval phase" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    _ = try fix.evalStr("(def id (fn* [x] x))");
    error_mod.clearLastError();
    try testing.expectError(error.ArityError, fix.evalStr("(id 1 2)"));
    const info = error_mod.getLastError() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(error_mod.Kind.arity_error, info.kind);
    try testing.expectEqual(error_mod.Phase.eval, info.phase);
}

// --- §9.5/3.11 — loop* / recur ---

test "eval (loop* [x nil] (if x x (recur 42))) → 42" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const r = try fix.evalStr("(loop* [x nil] (if x x (recur 42)))");
    try testing.expectEqual(@as(i48, 42), r.asInteger());
}

test "eval (loop* [n 3 acc nil] (if acc acc (recur n n))) → 3" {
    // Two-binding loop: rebinds both slots; second iteration the
    // previously-nil acc is now `n` (3, truthy) and we return it.
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const r = try fix.evalStr("(loop* [n 3 acc nil] (if acc acc (recur n n)))");
    try testing.expectEqual(@as(i48, 3), r.asInteger());
}

test "recur outside loop / fn is rejected at analysis (already in 3.9)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    try testing.expectError(error.SyntaxError, fix.evalStr("(recur 1)"));
}

// --- §9.5/3.11 — throw / try / catch / finally ---

test "eval (throw 42) raises ThrownValue and stashes the Value" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    dispatch.last_thrown_exception = null;
    try testing.expectError(error.ThrownValue, fix.evalStr("(throw 42)"));
    const v = dispatch.last_thrown_exception orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i48, 42), v.asInteger());
    dispatch.last_thrown_exception = null;
}

test "eval try with no catch returns body value" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const r = try fix.evalStr("(try 7)");
    try testing.expectEqual(@as(i48, 7), r.asInteger());
}

test "eval try / catch ExceptionInfo binds the thrown ex-info" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    // Register `ex-info` so the catch path has a real ex_info Value to
    // match against. Phase 3.10 lives in `lang/primitive/error.zig`;
    // the Node tree imports nothing from `lang/`, but tests are
    // exempt from the zone gate so we can set up a minimal binding
    // here without dragging registerAll in.
    const error_prim = @import("../../lang/primitive/error.zig");
    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "ex-info", Value.initBuiltinFn(&error_prim.exInfo), null);

    const r = try fix.evalStr(
        "(try (throw (ex-info \"boom\" 0)) (catch ExceptionInfo e e))",
    );
    try testing.expect(r.tag() == .ex_info);
}

test "eval try / finally runs finally on success" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    // Use `def` from inside finally so we can observe the side effect.
    _ = try fix.evalStr("(try 1 (finally (def *side* 42)))");
    const user = fix.env.findNs("user").?;
    const v = user.resolve("*side*").?;
    try testing.expectEqual(@as(i48, 42), v.root.asInteger());
}

test "eval try / finally runs finally then rethrows" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    dispatch.last_thrown_exception = null;
    try testing.expectError(
        error.ThrownValue,
        fix.evalStr("(try (throw 7) (finally (def *side2* 99)))"),
    );
    const user = fix.env.findNs("user").?;
    const v = user.resolve("*side2*").?;
    try testing.expectEqual(@as(i48, 99), v.root.asInteger());
    const thrown = dispatch.last_thrown_exception orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i48, 7), thrown.asInteger());
    dispatch.last_thrown_exception = null;
}

// --- §9.5/3.11 — fn* closure capture ---

test "eval ((fn* [x] (fn* [y] x)) 3) returns a closure capturing x" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const inner = try fix.evalStr("((fn* [x] (fn* [y] x)) 3)");
    try testing.expect(inner.tag() == .fn_val);
}

test "eval (((fn* [x] (fn* [y] (+ x y))) 3) 4) → 7 (lexical closure)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "+", Value.initBuiltinFn(&builtinPlus), null);

    const r = try fix.evalStr("(((fn* [x] (fn* [y] (+ x y))) 3) 4)");
    try testing.expectEqual(@as(i48, 7), r.asInteger());
}

test "eval (let* [x 5] ((fn* [y] (+ x y)) 6)) → 11 (closure over let)" {
    var fix: TestFixture = undefined;
    try fix.init(testing.allocator);
    defer fix.deinit();

    const user = fix.env.findNs("user").?;
    _ = try fix.env.intern(user, "+", Value.initBuiltinFn(&builtinPlus), null);

    const r = try fix.evalStr("(let* [x 5] ((fn* [y] (+ x y)) 6))");
    try testing.expectEqual(@as(i48, 11), r.asInteger());
}
