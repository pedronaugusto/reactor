# reactor

reactor is an evented `std.Io` for Zig: sockets, timers, files and processes
waited on through the kernel's own event queue, with stackful tasks on a
work-stealing scheduler, and the loop under it usable alone. Every slot of the
interface is there: a program swaps `Io.Threaded` for `reactor.Runtime` and
changes nothing else. A host that owns its loop (a frame loop, a job system)
drives it without giving up a thread.

## Install

Requires Zig 0.17.1.

```sh
bay add https://github.com/pedronaugusto/reactor
```

Without [bay](https://github.com/pedronaugusto/bay):
`zig fetch --save "git+https://github.com/pedronaugusto/reactor#v0.14.1"`. Then
obtain the `reactor` module through `b.dependency` and add it to your
executable's imports. reactor depends on std,
[aegis](https://github.com/pedronaugusto/aegis) and
[shuttle](https://github.com/pedronaugusto/shuttle), which are fetched with it.

## Stability

reactor is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.9 to 0.10), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const reactor = @import("reactor");

var runtime: reactor.Runtime = undefined;
runtime.init(gpa, .{}) catch |err| switch (err) {
    // No evented backend on this system yet.
    error.BackendUnavailable => return,
    else => |e| return e,
};
defer runtime.deinit();
const io = runtime.io();

// Plain std.Io code: a thousand tasks, each a stack of its own, none a
// thread, each with a result of its own to write.
var squares: [1000]u64 = undefined;
var group: std.Io.Group = .init;
for (&squares, 0..) |*square, i| group.async(io, work, .{ io, i, square });
try group.await(io);
var total: u64 = 0;
for (squares) |square| total += square;
std.debug.assert(total == 332_833_500);
```
<!-- END GENERATED -->

A repeating timer, on any `Io`:

<!-- BEGIN GENERATED zig build docs -- interval -->
```zig
const reactor = @import("reactor");

var every: reactor.Interval = .init(io, .fromMilliseconds(20), .{});
while (true) {
    // Due every 20 ms, however long the send took; `tick.missed` says
    // how many ticks went by unanswered.
    const tick = try every.tick(io);
    if (tick.missed > 0) std.log.info("{d} late", .{tick.missed});
    try socket.borrow().send(io, &group, "here");
}
```
<!-- END GENERATED -->

A datagram socket that hears a multicast group:

<!-- BEGIN GENERATED zig build docs -- multicast -->
```zig
const reactor = @import("reactor");

// `share_port`: every program of this machine that looks for services
// binds the same port.
var socket = try reactor.net.bind(io, &.{ .ip4 = .unspecified(group.getPort()) }, .{ .share_port = true });
defer socket.deinit(io);
try reactor.net.joinGroup(io, socket.borrow().*, .{ .address = group, .interface = loopback });
```
<!-- END GENERATED -->

Datagrams that say their ECN mark and the address they came to, several a call:

<!-- BEGIN GENERATED zig build docs -- datagrams -->
```zig
const reactor = @import("reactor");

// Asked before the bind, so the first datagram has it. What this system
// lacks is no error: `took` says what it has.
var bound = try reactor.net.bindDatagrams(io, &.{ .ip4 = .loopback(0) }, .{ .marks = true, .local_address = true, .unfragmented = true });
defer bound.socket.deinit(io);
const socket = bound.socket.borrow();
if (!bound.took.marks) std.log.info("no ECN on this system", .{});
std.log.info("one send makes {d} datagrams at most", .{bound.took.segments});

for ([_][]const u8{ "one", "two" }) |text| try socket.send(io, &socket.address, text);

// Room for four datagrams of any length, and for the control data of each.
const buffer = try gpa.alloc(u8, 4 * 65_535);
defer gpa.free(buffer);
var control: [4][128]u8 align(@alignOf(usize)) = undefined;
var messages: [4]std.Io.net.IncomingMessage = @splat(.init);
var heard: usize = 0;
while (heard < 2) {
    for (&messages, &control) |*message, *room| message.control = room;
    const failed, const count = socket.receiveManyTimeout(io, &messages, buffer, .{}, .none);
    if (failed) |err| return err;
    // Each message's `control` holds what came with it, by the numbers in
    // `reactor.net.control`: the mark, the address it was sent to.
    for (messages[0..count]) |message| std.log.info("{s}, {d} bytes of control data", .{ message.data, message.control.len });
    heard += count;
}
```
<!-- END GENERATED -->

## Design

`Runtime.init` builds the runtime in place and starts its scheduler workers:
its `std.Io` works when `init` returns. A failure is returned with everything
undone, so only a runtime that was made is given to `deinit`, which stops and
joins its threads. An owned offload lane starts a thread when a call first
needs one. With `workers = 0` and `offload = .none` the runtime has no thread
of its own.

`Loop` owns one completion engine and its timers. `Runtime` owns the scheduler,
stacks and offload lanes. Extensions take a plain `std.Io`, leaving protocol
and application policy with the caller. The checked production layers and
state owners are documented in [the design](docs/design.md).

A task may move to another thread at any `Io` call: with workers, the idle one
takes what waits behind a busy one. A thread-local's address is the thread's,
so a task does not keep one across such a call, and an optimizing compiler
may keep one for it (on aarch64 the address is a register read, which LLVM
merges across the call): read a thread-local through a call that is not
inlined, as std's `Thread.getCurrentId` is read in reactor's own tests.

### Task and kernel options

Reserve stack classes in `Runtime.Options.stack_classes`, whose counts come
out of `max_tasks`. `concurrent(io, f, args, options)` chooses a reserved
`stack_size` and a `priority` (`normal` or `latency`). Latency work receives
up to eight turns before queued normal work, on CPU and blocking lanes.
`home_thread` keeps the task on the thread that made the runtime, for what a
thread owns (a window, a C library with state by thread): it runs when the root
waits in the `Io` or the host calls `run`.

`reactor.TaskLocal(T)` is a value a task carries for the code it calls, such as a
request's id for a log line: `with` sets it for one call, `get` reads it anywhere
below, on a runtime and on `Io.Threaded`. A task that is started has none.
Byte counts in the options are aegis `units.Bytes`, written
`.stack_size = .literal("256KiB")`; a size or count too large to map or
allocate is refused with an error. A task's stack is 1 MiB by default, and
2 MiB on Windows, where Zig's stack traces need it: one takes up to 1,455 KiB
in a Debug build and 882 KiB in ReleaseSafe, on the stack of the task that
prints it. A task given less there ends the program with a stack overflow at
a panic, and in Debug at any `error.Unexpected`, before the trace is out.
With `offload = .none` a task's file calls run on its own stack, and on Windows
an open by path takes 1.3 MiB of it in a Debug build.

`net.Receiver.Pool.Options.registered` registers the pool on each native
ring for fixed file reads and writes. Keep the pool alive until its operations
finish; `deinit` unregisters it on the ring owners before freeing memory.
`zero_copy_min` explicitly enables SEND_ZC above a contiguous-send size.
The default disables it: over loopback no size tried was faster with it.
`sqpoll` explicitly requests a kernel polling thread; an unsupported request
returns an error. Both options are Linux-specific.

`workers` defaults to the logical CPUs less one, which work that computes
needs, and on macOS to a quarter of them, at least one. Tasks that do little
but wake one another, such as a client and a server in one runtime trading
small messages, run faster on fewer threads: with many, each exchange crosses
threads that sleep, and macOS's loopback costs the kernel more per message
the more threads are in it ([the design](docs/design.md#workers) has what was
measured). A host whose tasks are mostly arithmetic on macOS sets `workers`
to the CPUs it has.

`threads` names the threads the runtime makes, holds each worker to a CPU of
its own (`cpus`, on Linux, FreeBSD and Windows; elsewhere `init` returns
`CpuUnavailable`), and calls the host's `hooks` on each as it starts and ends.
A spare, which stands in while a worker's task computes, runs on any CPU, as do
the lanes' threads.

`measure_busy` counts, for `Runtime.worker(index)`, the time a worker waited for
something to do and the time it did not; it reads the clock twice at each wait.

`measure_stacks` enables diagnostic painting for overall touched depth.
`stats().parked_high_water` is retained across task release;
`stack_high_water` is available with painting enabled. Profiling commits and
scans stack memory, so leave it off when timing production workloads.

Architecture and ownership: [design](docs/design.md).
Benchmarks are code in `bench/`; measurements are maintained separately.

## API

### Runtime and loop

- **Every `std.Io` slot.** Sockets, files, timers, process waits, batches and
  cancellation run on io_uring, epoll, kqueue or IOCP over AFD, and a futex
  wait parks its task. Calls that can block for milliseconds run off the
  workers on owned `Io.Threaded` lanes, so std's own code and std's own
  cancellation serve them: `flock`, spawning a process, on io_uring the file
  calls the ring does not have (a directory read, a rename), and on Windows
  every file call but a read or a write of an open file. Calls that never
  block run std's code on the worker.
- **A file sent to a socket** (`Writer.sendFile`, the `netWriteFile`
  slot) goes by the kernel's `sendfile` on Linux and Darwin, where
  `Io.Threaded` has none and a writer copies through memory: each send
  waits for the socket to be writable through the task's loop and asks
  for what its room takes. Under a kernel record layer (kTLS) the kernel
  seals what it sends. Darwin sends from a positional reader only; other
  systems copy. `net.Deadlines.sendFile` sends the same way under a
  deadline, which ends a peer that stopped reading.
- **epoll and kqueue** make a socket's call at once and wait for readiness
  only when it would block, with each descriptor registered once for its
  life: a descriptor the runtime does I/O on is the runtime's until it is
  closed through the `Io` (or announced with `Loop.closing`), and closed any
  other way, a plain `close`, with its number taken by another, an operation
  on the new descriptor waits forever. A `wait` registers its descriptor
  afresh each time, so one the caller holds may be closed as it likes. File
  calls run on the worker. A worker lends its processor while
  its task runs its own code or sits in a blocking call; should either last
  past `handoff_after` with tasks queued there or operations in its loop, a
  monitor thread hands the processor to a spare thread, so they go on, under
  `stealing` and `per_core` alike, and the task rejoins a processor at its
  next call into the runtime. No signals: a task is never preempted. A
  listening socket reactor accepts on is put in non-blocking mode, and on
  macOS and the BSDs each socket it calls.
- **std's cancellation exactly.** A cancel lands at the next cancelation point;
  an operation the kernel finished first keeps its result. `operateTimeout` and
  `Batch.awaitConcurrent` never return while the kernel still holds a buffer.
- **Work stealing**, or `per_core` shared nothing; the root never leaves the
  thread that built the runtime. The task started last runs next on the
  processor that started it, and no other takes it: a task that calls
  `concurrent` and then computes keeps the new one from beginning until it
  next calls into the runtime or, on epoll, kqueue and IOCP with workers,
  until its processor is handed on after `handoff_after`. io_uring hands
  none on, so there call in, with a sleep of zero say, before a long
  computation.
- **No allocation after `init`.** The allocator is asked for nothing more: the
  address space of every stack is reserved at `init`, in
  [shuttle](https://github.com/pedronaugusto/shuttle)'s pool, each with its own
  guard, and lane closures come from a pool reserved there. On epoll and kqueue
  a descriptor numbered past 65,535 takes a table from the system, once for
  its range.
- **`Loop`**: one thread's completion engine with no threads of its own, driven
  by `run(.nowait)`, `run(.once)`, `run(.until)` or `run(.within)`, completions
  by callback or `reap`; on Windows it can share the host’s completion port.
- **Offload lanes.** An owned lane is an `Io.Threaded` with fixed closure
  storage. An injected one is `.{ .injected = .{ .io = host_io, .capacity = n } }`:
  `n` is capacity reserved exclusively for reactor, including retiring execution
  and cancellation jobs, two units per admitted call and two kept for child
  termination. Raw offloads refuse at admission; fixed-signature operations
  wait for admission capacity and never run inline.
- **Embedding.** A host that owns its loop waits on `Runtime.backendHandle`
  for at most `nextTimeout` and calls `run(.nowait)`; work handed to the home
  thread from elsewhere (a lane call ending, a wake from a worker) makes the
  handle readable.

### Extensions

These take any `Io`. Through a runtime they are native. On a runtime's task
through any other `Io` (`Io.Threaded`, a wrapping layer) a wait or a blocking
call is still the task's runtime's, so it holds up none of its processor's
other tasks; elsewhere they take the best path the `Io`'s slots allow, a call
off every runtime's task counted by `reactor.fallbacks()`.

- **`wait`, `waitAny`**: readiness of descriptors (readable, writable, or a
  `priority` condition such as urgent data or a `cgroup.events` change), a
  `Process` ending, a `Wake`, a Windows object, a held `kernel.Overlapped`
  call ending. On a runtime's task, through whatever `Io`, each member is an
  operation of the task's own loop, so the wait is a cancelation point and
  holds no thread; elsewhere the calling thread waits through that `Io`'s
  concurrent batch (on `Io.Threaded`, one `poll` a cancel interrupts), or in
  5 ms slices between cancel checks for members that are not descriptors and on
  an `Io` without concurrent batches. On Windows it waits for sockets alone in
  the driver, and in slices for a set with anything else in it. A descriptor that is not
  open is ready: the call that follows reports it. `priority` is `Unsupported` on Darwin and Windows; a process,
  a `Wake` and a Windows object are waited on everywhere, and a loop with no
  room waits on the `wait` lane instead. Under a hooked `Io`
  (`reactor.testing`) a `Wake` is waited on through that `Io`'s futex and every
  other member is `Unsupported`: none asks the system.
- **`Wake`**: a wake-up any thread (or a signal handler) can send;
  `Wake.wait` waits for it alone, ending only at the signal, the timeout or a
  cancel. Made under a hooked `Io` it is a word of memory, with no kernel
  object for `handle` to give.
- **`Process`**: a child that a wait reports once `waitpid` can reap it,
  without reaping it; `ended` asks without waiting. With no descriptor to
  spare it asks `waitid` between slices. A runtime's own `childWait` waits
  through its loop too and holds no thread; where the loop cannot watch the
  child, it waits on the `wait` lane.
- **`Job`** (Windows): a job object's messages.
- **`kernel.overlapped`** (Windows): one NT overlapped call, waited for; on a
  runtime its port hears of the end, elsewhere an event does. A call the
  timeout or a cancel ends that completed first is handed back completed.
  **`kernel.Overlapped`** holds one call across waits, as a `wait` member
  beside others or signaling a `Wake` that many calls share, so nothing is
  canceled at a timeout.
- **`blocking(io, lane, f, args)`**: a raw call that can take milliseconds,
  run on one of the runtime's lanes (`sync`, `lookup`, `wait`, `general`).
  Use `try`: even a void function returns `Canceled` or
  `ConcurrencyUnavailable` when it could not run. Refused work never runs
  inline.
- **`syncLane`**: the executor a library with its own syscalls takes for its
  raw blocking calls: the call on the `sync` lane, waiting for a slot as a
  `std.Io` slot does; `Canceled` only when it never started. `syncLaneFor`
  makes a library's `Blocking` of it, such as airlock's for its device
  flushes: `var lane = reactor.syncLaneFor(airlock.Blocking);`, then
  `.blocking = &lane` in airlock's options.
- **`Signals`**: signals and console control events, to several listeners.
- **`Interval`**: a repeating timer. Ticks are due on the period's grid,
  whatever the work between them took, and a rule says what becomes of those
  nobody waited for: `skip` (the default), `burst` or `delay`. It is a value,
  with no task and no allocation; its `timeout` ends a wait for something
  else, and `take` then has the tick.
- **`net`**: socket options (`SocketOptions`: `nodelay`, keepalive and its
  idle, interval and count, the send and receive buffers, the traffic
  class, the time to live, what multicast goes out with), set by `connect`
  and `listen` before they connect and listen, when the buffers fix the
  window scale, or by `setOptions` on a socket
  already made; a refused option is returned by name, never passed over.
  Windows keeps a send buffer only on a connected socket, so there
  `connect` sets it once connected and `listen` refuses one.
  `listen` and `bind` (a datagram socket) take what only holds before a
  bind: the port shared with others or not (`share_port`), IPv6 alone
  (`ip6_only`), one interface. `joinGroup` and `leaveGroup` are a datagram
  socket's multicast groups, of every sender or of one. `interfaces` lists the
  machine's network interfaces: number, name, state, hardware address, and
  each address with its prefix.
  `bindDatagrams` is a `bind` that also asks for what QUIC and its like need
  of each datagram: its ECN mark, the local address it came to, when it came,
  datagrams joined into one read (GRO, URO), and none fragmented. What the
  system lacks is said in `took`, with how many datagrams one send may be cut
  into (GSO, USO). It all travels as std's control data, by the numbers in
  `net.control`; on Windows that is a runtime's, no other `Io`'s there. Given
  several messages and 65,535 bytes for each, a receive on Linux takes all
  that wait in one call.
  `connect` binds a local address (`reuse_address` for a fixed port) or an
  interface, and makes a socket with no local end asked for unbound until
  it connects, so its port is picked per destination. Then `connect` with a timeout, a bounded `resolve`, `abort`,
  `reset` (a close the peer reads as an error, never as the end),
  `readUnix` and `unixReader`, whose reads of a Unix socket hear the other
  end's end on Windows and macOS too, where the system's own can miss it,
  `unixPeer`, the process, user and group at a Unix socket's other end,
  `bindUnixDatagrams`, datagrams between processes by path (POSIX),
  `relay`, two connections joined both ways with each half close handed on,
  per-operation `Deadlines`, a `Receiver` whose idle connections hold no
  buffer, and `message`: a stream socket's sends and receives with their
  control data (POSIX), the kernel's own answers kept as their own errors
  (`BadMessage`, `KeyExpired`, `InputOutput`), which std's error sets fold
  into `Unexpected`. A kernel record layer (Linux kTLS) takes a record's
  type as a control message and answers in those; the control data is the
  caller's to build and read. A receive given a `Wake` (`Receive.rekey`)
  waits through the layer's stop for new keys until their owner signals it.

## Scope

Linux (io_uring from 5.19 on; epoll where the kernel is older, or io_uring is
missing or refused; asked for by name there, io_uring is `BackendUnavailable`),
macOS, FreeBSD and NetBSD (kqueue), and Windows 8+ (IOCP). The kqueue code
names OpenBSD and DragonFly BSD too, but no build of it for them is checked.
On other systems `init` returns `BackendUnavailable`. No 32-bit targets: a
task's switch is shuttle's, and shuttle has none for 32-bit x86. A descriptor
the runtime does I/O on must be closed through the `Io` (or announced with
`Loop.closing`); one only waited on may be closed as its holder likes. The
extensions also work over any `Io`. HTTP, TLS, durability policy, process
spawning policy and file-watch semantics belong to their libraries.

## Platforms

The tests run on Linux (x86_64, aarch64, and riscv64 under QEMU), macOS,
Windows (x86_64 and aarch64) and x86_64 FreeBSD, on its own kernel in a
virtual machine. NetBSD is compiled and never run. Every task
stack has its own guard. On Apple silicon, touched stack storage is rounded
to 16 KiB pages; reserved address space is separate from resident memory.

## Built with

Production code depends on Zig std, aegis and
[shuttle](https://github.com/pedronaugusto/shuttle): a task is a shuttle context
on a stack from shuttle's pool, and a task's switch to its scheduler is
shuttle's handoff. reactor is developed with
[bay](https://github.com/pedronaugusto/bay): repository checks use preflight, and
properties, faults, virtual time and conformance use shakedown, both as dev
dependencies that a project depending on reactor never sees.

## Testing

Use `bay test -Dtest-filter=<name>` for a focused test, `bay lint`
for source and architecture checks, and `bay check` to compile tests,
examples and the own benchmarks. `bay bench` runs manual timings; CI
compiles them without timing. Native lifetime regressions live in
[src/native_test.zig](src/native_test.zig) and
[src/r1_regression_test.zig](src/r1_regression_test.zig).

Suite measurements belong to each package's move onto reactor. The
[isolated harness](bench/suite/prepare.zig) preserves the measurements and consumer
seams already investigated here. Stacks stay at 1 MiB, and at 2 MiB on
Windows, until those suite and guard measurements justify a different default.

## Licence

[MIT](LICENSE).
