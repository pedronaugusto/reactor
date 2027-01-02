# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.14.1] - 2027-01-02

### Added

- `reactor.net.Deadlines.sendFile`: a file sent to a socket by the kernel under a deadline, on a runtime on Linux and Darwin. A peer that stops reading, or reads too slowly, is ended at the deadline.

## [0.14.0] - 2027-01-01

### Breaking

- `Runtime.init` has one error more, `CpuUnavailable`, for a CPU of `Options.threads.cpus` no thread can be held to. Migration: a `switch` that names each of `Runtime.InitError`'s errors handles it; with no `cpus` given it is never returned.
- `Runtime.Stats` has one field more, `queued`. Migration: code that builds a `Stats` of its own gives it; code that reads one is as it was.

### Added

- `Runtime.Options.threads`: `name`, the first part of the name of each thread a runtime makes for its tasks; `cpus`, the CPUs its workers are held to, one each, on Linux, FreeBSD and Windows (`Runtime.Threads.holds_cpus`); `hooks`, what the host does on each as it starts and ends.
- `TaskOptions.home_thread` keeps a task `reactor.concurrent` starts on the runtime's home thread, for what a thread owns: a window, a C library with state by thread.
- `reactor.TaskLocal(T)`: a value a task carries for the code it calls, set for one call by `with` and read by `get`, on a runtime and on `Io.Threaded`. A task that is started has none.
- `reactor.net.interfaces`: the machine's network interfaces, each with its number, name, state, hardware address and addresses with their prefixes, on Linux, Darwin, the BSDs and Windows.
- `Runtime.worker(index)`: how many tasks wait in a worker's own queue and, with `Runtime.Options.measure_busy`, how long it was busy and how long it waited. `Stats.queued` is the queue all workers share.

## [0.13.2] - 2026-12-31

### Added

- `net.hasSystemSockets(io)`: whether an `Io`'s sockets are the system's own, so that a program may set on their handles what `Io` has no option for. Not so under `reactor.testing`.

### Changed

- On Darwin and the BSDs a runtime puts a socket in non-blocking mode before its first send or receive, and one it connects stays so; on Darwin it did before a send. A program that hands the descriptor on puts it back itself.
- Developed on preflight 0.28.0.

### Fixed

- On Darwin and the BSDs a socket that tasks on several threads use at once takes and gives each datagram while it has room or something to read: a send without a wait goes, and a send or a receive that waits ends. `net.abort` ends a read that begins to wait at that moment. `net.UnixDatagrams.send` says `WouldBlock` for the other socket's full queue alone.
- On Windows the first two calls on a new handle may be made by two threads at the same moment; the second was `SystemResources` or `Unexpected` at times.

## [0.13.1] - 2026-12-31

### Added

- `net.bindDatagrams`: a datagram socket asked before its bind for the ECN mark of each datagram (`marks`), several datagrams joined into one read (`coalesced`: GRO on Linux, URO on Windows), nothing fragmented (`unfragmented`), the address and interface each datagram came to (`local_address`) and when it came (`time`). `Datagrams.took` says which of them the system took, a refused one failing nothing, and how many datagrams one send may be cut into (`segments`: GSO, USO).
- `net.control`: the level and type of the control messages all of that comes and goes in, null where the system has none. reactor carries their bytes and reads none.
- On Windows a runtime carries control data with datagrams both ways, on a socket of `net.bindDatagrams`, in operations and in batches. On any other socket there a send with control data is `MessageOversize`, where it went out without it, unsaid.
- `net.unixPeer(io, handle)`: the process at the other end of a connected Unix socket, its number, user and group (`net.UnixPeer`), as the kernel noted them. Windows says the number alone.
- `net.bindUnixDatagrams`: a Unix datagram socket, at a path or at none, whose `send` takes the path a datagram goes to and whose `receive` gives the sender's, both with control data. A send never waits: `WouldBlock` while the other's queue is full. Not on Windows, which has none (`SocketModeUnsupported`).
- `net.relay(io, first, second, buffers)` copies both ways between two streams until both have ended, handing each end on as a half close while the other way goes on, and says how many bytes went each way.

### Changed

- On Linux a receive given several messages and 65,535 bytes of buffer for each takes all the datagrams that wait in one call, at most 64 (`Socket.receiveManyTimeout`, a `net_receive`).
- A datagram whose control data the system refuses, a segment size it cannot do for one, is `MessageOversize` on io_uring, epoll and kqueue, where a Debug build stopped and others said `Unexpected`.
- The doc of `allow_broadcast` in the options of `net.bind` says what a broadcast without it gets: `AccessDenied`, except that Windows sends one without control data.
- Pins preflight 0.27.3.

### Fixed

- On a runtime a datagram a firewall refuses (`EPERM`) is `error.AccessDenied`, and one for an address nothing can go to from the socket's own (`EADDRNOTAVAIL`) is `error.NetworkUnreachable`, on every backend, alone or among many, with control data and without. They were `error.Unexpected`. On Windows such a send has the same names, and one to an address of a family the socket does not speak is `error.AddressFamilyUnsupported` there as on Linux.
- `net.connect` through `Io.Threaded` names the system's refusals as on a runtime, on Linux and Windows too: std takes a firewall's (`EPERM`) for a bug of the program, a panic in Debug, and on Windows names little but `error.ConnectionRefused`. The connect runs on a socket reactor makes, as it does on macOS and the BSDs, and on Linux its timeout needs no task.
- On a runtime a connect a firewall refuses (`EPERM`) is `error.AccessDenied`, where it was `error.Unexpected`. A Unix socket's stays `error.PermissionDenied`. On Windows a connect to an address of a family the system does not speak is `error.AddressFamilyUnsupported`.

## [0.13.0] - 2026-12-29

### Breaking

- reactor's options, durations and sizes are the types of aegis 0.7, where they were aegis 0.6's: `Runtime.Options.stack_size` and `net.SocketOptions.ttl` are two of them. Migration: a program that names aegis in its own manifest pins 0.7.0 beside this version; what it writes for reactor stays as it is.

### Changed

- Pins aegis 0.7.0 and shuttle 0.8.0.
- The docs of `Runtime.Options.offload` and `Runtime.Options.stack_size` say what a file call by path takes of a task's stack on Windows with `offload = .none`, and that a stack there keeps what a task committed of it.
- The doc of `kernel.overlapped` says what a handle opened for synchronous calls gets on a runtime: the status `INVALID_HANDLE`, the call not made.

### Fixed

- A send of an empty list of datagrams (`Socket.sendMany`, `Socket.sendManyTimeout`, a `net_send` in a batch) answers that none were sent, on io_uring and on Windows too, as std's own `Io` does.
- An operation in a batch that moves nothing (a file or socket write of no bytes) ends at once, as it does outside a batch.
- On a target without libc a lookup finds the addresses behind an alias whose name is no host name, one with an underscore for instance, and a hosts file's line whose first name is none answers for its other names. Such a name is not given as the canonical name: the name asked for stands there.
- On a target without libc a search domain in resolv.conf written with the root's trailing dot (`search example.com.`) is searched as one without it.
- On a target without libc a line of `/etc/hosts` or `/etc/resolv.conf` longer than 4,096 bytes is passed over, and the lines around it count.
- On Windows a lookup whose wait the loop has no room for is `error.SystemResources`, and one canceled there is `error.Canceled`.
- On Windows a wake of a loop, and an entry one loop passes on to another, is offered to the completion port again while the kernel has no memory for it. After ten seconds or more of that the program ends with a message.
- A signal that arrives while the last `Signals` listening for it stops reaches that listener or the handler that was there before, on POSIX.
- On Windows an accept whose connection is gone by the time it is taken is `error.ConnectionAborted`, as on POSIX, not `error.SocketNotListening`: the listener listens on.
- On Linux a kernel before io_uring's floor gives `Loop.init` and `Runtime.init` epoll under `.auto`, and `error.BackendUnavailable` under `.io_uring`, with `Loop.Options.sqpoll` or `Runtime.Options.sqpoll` set too. The ring is asked for its operations, and one that cannot be asked counts as before the floor.
- On epoll and kqueue a descriptor that was only waited on may be closed as its holder likes, and the next file of its number is read, written, accepted on and connected as any other.
- A socket write, a send or a receive longer than one system call takes (2 GiB on macOS, 4 GiB in one piece on io_uring) moves what the call does and says how much, as any short one.
- A descriptor that comes with `net.message.receive` or with a `net_receive` on a runtime is close-on-exec, on every system but Darwin, which has no such receive.
- Under `sqpoll` a file closes at once whatever else its loop has queued behind an operation the kernel's thread has yet to take.
- Under `sqpoll` an operation submitted just as the kernel's thread goes to sleep wakes it.
- A cancel that reaches a call just as its lane, able to make no thread, refuses it ends the call: `error.Canceled`, at once.
- A call with no error for a refusal, queued on a lane that then can make no thread, waits for one like any other.
- On io_uring a read, a write or a sync of a file whose cancel or deadline interrupts it in a kernel worker, as on a network file system, reports that, not `error.Unexpected`.
- `Loop.wake` ends the next `Loop.run` on io_uring also when a submission that found the ring short of room took the wake in, and `Loop.nextTimeout` is zero until then.
- On io_uring a close or an abort of a descriptor ends the operations on it that the kernel is moving between its queues as they come, a connect to a Unix socket with a full backlog among them.
- A connect under a deadline on io_uring keeps it when the kernel, short of memory, takes the connect without the timeout linked to it.
- On a target without libc a lookup of an address written as a host name (`HostName.init("127.0.0.1")`, a `std.http.Client` given such a URL) is that address, and `UnknownHostName` where the family asked for is another. No file is read and no name server asked.
- On a target without libc `localhost`, and every name under it, is `::1` and `127.0.0.1` where the hosts file does not have it. No name server is asked (RFC 6761).
- On Windows `net.connectPipe` connects at the anonymous impersonation level: the server cannot act as its client.
- On Windows `net.abort` and `net.pipe.disconnect` end what waits on the socket or the pipe whether or not the calling task's cancel is asked for, and the cancel stays asked for. Under a hooked `Io` (`reactor.testing`) `net.abort` does so on every system.
- On a libc target a lookup of an address with the other family asked for, `127.0.0.1` with `.ip6`, is `UnknownHostName` where libc answers `EAI_ADDRFAMILY`, as it is elsewhere.
- `net.resolve` gives at most `net.max_addresses` addresses on every `Io`, however many it is given room for.
- On a target without libc a name in a DNS reply is followed through at most 127 compression pointers, one for each label a name can have. A reply with more is no usable answer.
- On Windows `net.connectUnix` with a path a socket address does not hold, 108 bytes or more, is `error.NameTooLong`, and `net.unixPathFits` says that it does not fit, as on POSIX.
- On Windows a connect to a Unix socket on a runtime is a cancelation point, as every other connect is.

## [0.12.0] - 2026-12-28

### Breaking

- `net.OptionsError`, the errors of `net.setOptions`, gains `AddressUnavailable`: an interface named in `SocketOptions.multicast` that the system does not have. A switch over every name of it needs that one.

### Added

- `net.listen` takes `share_port`, `ip6_only` and `interface`. `share_port` says apart what `reuse_address` says at once: false refuses a second listener at the same address, and still binds again at once after a restart; true lets every listener that asks for it in. With either, the port is as asked on every system, Windows among them, where std's own listener shares its port always. Only Linux spreads connections among those: macOS gives them all to the one bound last. `ip6_only` leaves IPv4's connections to another listener on the same port. `interface` takes connections by one interface alone, on Linux and macOS.
- `net.bind(io, address, options)` makes a datagram socket with what must be asked of it before its bind: `share_port`, `ip6_only`, `interface` and the socket options.
- `net.joinGroup` and `net.leaveGroup` join and leave a multicast group, IPv4 or IPv6, for every sender or for one (`Group.source`), on one interface or the system's choice. A socket that joined hears its own groups and no others, on Linux too.
- `SocketOptions.ttl` is how many routers what a socket sends may pass, and `SocketOptions.multicast` what its own multicast goes out with: the interface, the time to live and the loopback.
- `Interval` is a repeating timer on any `Io`: ticks on the period's grid, and a rule for those nobody waited for (`skip`, `burst`, `delay`), each tick saying how many it stands for. It is a value, with no task and no allocation; `timeout` and `take` use it beside another wait.

### Changed

- On Windows a task's stack is 2 MiB by default; it was 1 MiB. Zig prints a stack trace on the stack of the task that asks for it and needs up to 1.5 MiB there, so a Debug build ended with a stack overflow at an unexpected error on a task, and a panic deep in a task lost its trace. Now the trace is printed, and the task goes on. A runtime with the default 16,384 tasks reserves 32 GiB of address space, not 16; memory is still committed only as a task touches its stack. `Options.stack_size` sets another size.

### Fixed

- On Windows a runtime's bind of a datagram socket keeps `ip6_only`. It was dropped, unsaid, and the system's setting stood.

## [0.11.4] - 2026-12-28

### Fixed

- On macOS `net.abort` ends a waiting write where the other end has shut its sending side already.
- On Windows a Debug build no longer stops at a `net.abort` or a `net.reset` of a connection that has ended both ways: this end has shut its sending side, and the other has shut its own or closed. The system's status for that, `INVALID_DEVICE_STATE`, was taken for a refusal. A Debug build that does stop at one names the status.
- On Windows a runtime's shutdown of a connection that has ended says so: `error.ConnectionResetByPeer` where the other end reset it, `error.ConnectionAborted` or `error.SocketUnconnected` otherwise. It was `error.Unexpected`.

## [0.11.3] - 2026-12-27

### Added

- `net.readUnix(io, stream, buffer, timeout)` and `net.unixReader(stream, io, buffer)` read a connected Unix socket and hear the other end's end. On Windows and macOS a read of std's that begins to wait just as the other end shuts its sending side can miss that and wait for ever, on Windows just as it closes too, while the reader's own sending side is open. No read of these waits: with nothing there they wait for readiness, on macOS looking again every 100 ms. On a runtime, and on every other system, they are the `Io`'s own read. A `readUnix` whose time ends is `error.Timeout`: it took nothing, and the next read goes on from there; where the `Io` cannot bound a read it is `error.ConcurrencyUnavailable`. `unixReader` waits as long as it takes.
- `net.isUnix(io, handle)` says whether a listening or a connected socket is a Unix one, null where the system does not say, which the IP address in std's `Stream` and `Server` does not: for a server that is given a listener and is to read by `readUnix`.

### Changed

- Every name a module exports has a doc comment.

### Fixed

- On macOS `net.setOptions` of an option of TCP's on a Unix socket is `error.OptionUnsupported`, as elsewhere. It was `error.Unexpected`.
- On Windows a runtime's read of a Unix socket hears the other end's end. One that began to wait just as the other end shut or closed could miss that and wait for ever, as the system's own waiting receive does. A Unix socket is now read by a receive that never waits, and one poll in the driver waits for what comes; the socket is non-blocking from its first read on. TCP reads are made as before.
- On Windows a runtime's read of a stream socket with no room for a byte waits for what comes and takes nothing. It failed with `error.Unexpected`. A write of nothing is handed to the system the same way, as one empty buffer.
- On Windows a `wait` or `waitAny` for sockets alone, off every runtime's task, waits in the driver: what comes ends it. It slept between looks, each sleep to the system's next tick, whatever came meanwhile. A set with a process, a `Wake` or a Windows object in it still looks in slices.

## [0.11.2] - 2026-12-25

### Fixed

- On io_uring a cancel ends its operation though the kernel was moving it between two of its queues when asked: the kernel then finds nothing to cancel, and reactor asks again until the operation ends. The task that canceled, or the deadline, waited for the operation itself, for ever where nothing else ended it. A connect to a Unix socket whose listener has a full backlog, on a slow machine, is where it was seen.

## [0.11.1] - 2026-12-25

### Fixed

- On macOS and FreeBSD `net.connect` through `Io.Threaded` connects when a signal interrupts it. std calls `connect` again on a socket the system goes on connecting, and takes the answer for a bug of the program: a panic in Debug, `error.Unexpected` otherwise. `Io.Threaded` cancels a task with a signal, so a program that cancels others could meet it. The connect now runs on a socket reactor makes, and its timeout needs no task there.
- On FreeBSD a socket `net.connect` makes itself never raises `SIGPIPE`, whichever call writes to it, as on macOS and as `net.setOptions` leaves one.

## [0.11.0] - 2026-12-25

### Breaking

- `Runtime.start`, `Runtime.stop` and `Runtime.StartError` are gone: `Runtime.init` starts the runtime, so its `io()` works when `init` returns, `Runtime.deinit` stops and joins its threads, and `Runtime.InitError` names every failure. A failed `init` undoes itself and leaves nothing to `deinit`. Delete the `start` after `init`, and the `stop` before `deinit`.
- `concurrentWith` is `concurrent(io, function, args, options)`, its options last: write `reactor.concurrentWith(io, options, f, args)` as `reactor.concurrent(io, f, args, options)`.
- `net.pipe.readPipeWithin` is `net.pipe.readPipe`, and takes an `Io.Timeout`, as every other wait does; its errors are `net.pipe.ReadPipeError`. Write `readPipeWithin(io, pipe, buffer, span)` as `readPipe(io, pipe, buffer, .{ .duration = .{ .raw = span, .clock = .awake } })`, or give a deadline.
- `Loop.SqPoll.idle_ms` is `Loop.SqPoll.idle`, an aegis `units.Duration` of milliseconds, where it was a bare `u32`: write `.idle_ms = 500` as `.idle = .literal("500ms")`, in `Loop.Options.sqpoll` and `Runtime.Options.sqpoll`.
- `Runtime.Options.pin_workers` is gone: it pinned no worker. Leave it out.
- `net.Receiver.Pool.lengths` and a receive group's `ring` are gone: nothing read them.

### Added

- `net.reset(io, socket)` ends a TCP connection with a reset and closes it: the peer's read fails, and never reports a clean end. macOS may lose the reset while the peer has yet to acknowledge what was written; the peer is then told at its next write.
- `Loop.Options.usual_ops`: the operations an io_uring loop's queues are sized for, where that is fewer than `max_ops`.
- `net.unixPathFits(path)`: whether a Unix socket's path fits the system's socket address, 104 bytes on macOS and the BSDs where std takes up to 108 and copies past it. Ask before std's `UnixAddress.listen`; `net.connectUnix` asks itself.

### Changed

- Pins aegis 0.6.0 and shuttle 0.7.0.
- A timer on a loop's own wheel, any but one on the `real` or `boot` clock, no longer counts against `Loop.Options.max_ops`: `Loop.submit` always takes it.
- On io_uring a file write sends every piece it is given in one operation, positioned or streamed: what a `File.Writer` had buffered with the slice after it, and a repeated byte 4 KiB at a time positioned and 512 bytes streamed. The buffered bytes went alone, and `splatByteAll` past the buffer wrote one byte an operation. A socket write of a repeated byte sends 512 bytes a call there, where it sent 64.
- On io_uring a positional file read fills every buffer it is given, so small reads through a `File.Reader` fill its buffer; each was a call of its own.
- On io_uring a file becomes one of a ring's fixed files at its eighth operation there, not its first, so a file opened, written and closed costs no registration: three system calls fewer each.
- On epoll a wait under a deadline sets its timer only when the timer would fire too late, so a server whose idle deadlines stay or move later makes one system call a wait, not two.
- On epoll and kqueue a read under a deadline (`Io.operateTimeout`, a batch) waits at once on a socket the last read emptied, as a read without one does; it made a call first that found nothing.
- On epoll and kqueue `net.Receiver.next` reads before it waits when the last one filled its buffer, so bytes already queued cost one call a buffer and no wait.
- The monitor sleeps up to 10 ms while a task computes on a processor with nothing to hand on, and asks for no spare thread for it. It looked every 20 µs, and took the spares' lock each time.
- A processor that takes no other's work (`per_core`, or a runtime without workers) asks its kernel once an idle pass, by the wait itself, not once before it as well.
- Under `stealing` a processor takes its share of the global queue, up to 128 tasks, under one hold of the queue's lock, not one task a hold.
- A loop with more than 32 timers in one slot of its wheel no longer reads 33 of them at each wait.

### Fixed

- `Runtime.deinit` returns once every thread that woke one of the runtime's tasks is done with it: another runtime's processor, or a thread that uses the runtime's `Io`, could still look for a sleeping worker, or wake one, in a runtime that had ended.
- A wait takes an `Io.Timeout` of any span: one longer than the clock counts waits as `.none` does, and a negative one has passed, at every wait of reactor's and of a runtime's `Io`.
- On epoll, kqueue and Windows an operation of an `Io.Batch` that ends while the batch's task runs its own code is added to the batch at the task's next await, never under a `Batch.next` or `Batch.add` in progress on another thread, which could lose an operation or return one twice.
- On io_uring `Loop.backendHandle` and `Runtime.backendHandle` stop being readable once `run` has taken what the ring had, as on epoll and kqueue: they stayed readable from the first completion on, and a host that waited on one never slept again. A host that read the eventfd itself may stop.
- Every one of a runtime's `max_tasks` may wait on one processor. Each loop took its share of twice that number and refused the rest with `SystemResources`, so under `per_core` a task that accepts thousands of idle connections failed their reads far below `max_tasks`.
- A sleep never ends early and a deadline is never reported before it has passed on a loop with no room for its timer; `Io.sleep` returned at once there, and an operation, a futex wait or a batch as timed out or woken.
- On io_uring a timed or canceled `Batch.awaitConcurrent` always returns: where a datagram another reader took had made one of its receives ready just before the cancel, the receive waited again and the await with it, until the next datagram.
- On epoll a wait on a descriptor waited on before and closed with a plain `close` is ready, as on every other backend, where its number is nobody's or a regular file's by then: it stopped the program in a safe build.
- On epoll a connect to a Unix socket whose listener has a full backlog waits for room, cancelably, as on io_uring and `Io.Threaded`; it failed with `Unexpected`. A `Loop`'s own `connect` operation there ends in `WouldBlock`.
- On epoll and kqueue tasks on several processors may read one pipe or terminal opened in blocking mode: the one that finds another took the bytes waits again. It read all the same, and held its processor's thread in the kernel, out of its cancel's reach, until more came.
- On Windows `Io.operateTimeout` on a runtime's `Io` keeps its timeout for a thread outside the runtime, which was refused with `ConcurrencyUnavailable`.
- An operation under `net.Deadlines` from a thread outside the runtime ends at its deadline: on Windows it ran with none, and elsewhere a write could wait past it for a peer that had stopped reading.
- A cancel of a task in `Future.await` cancels the future it awaits, as on `Io.Threaded`; it waited for the future to end by itself, without end where that one waited for a silent peer. One the future did not take is reported by the awaiting task's next cancelation point.
- Where a runtime resolves names itself, without libc, a name server that answers with SERVFAIL, REFUSED or a malformed reply, or that truncates its answer and gives none over TCP, is passed over for the next one of `/etc/resolv.conf`; the lookup failed at the first.
- On Windows a child process no longer inherits a Unix socket that `net.connectUnix` or a runtime's `UnixAddress.connect` made; one that outlived the connection's close kept it open, and the peer never read its end.
- On Linux a `Runtime.init` refused for memory frees its processors when the table of its open files is what could not be allocated.
- On epoll and kqueue a host that waits by `Loop.backendHandle` and `Loop.nextTimeout` does not sleep past a `Loop.wake` that came as it submitted an operation: `Loop.nextTimeout` is zero until the next `run`. Submitting may take the poller's events, the wake among them, and the handle then no longer said so.
- On io_uring a `Loop.wake` before the loop's first `run` is not missed by a host that waits by `Loop.backendHandle` and `Loop.nextTimeout`: only a `run` has the ring listen for a wake, so `Loop.nextTimeout` is zero until then.
- On epoll and kqueue a sleep or a deadline on the `real` or `boot` clock costs the same however many others wait on that clock: each one that passed looked at all of them, so 16,000 sleeps took some 130 million looks to end.
- On io_uring taking back an operation of an `Io.Batch`, as every await that times out and every `Batch.cancel` with some pending does, costs the same however many operations the ring holds; it searched the table of them all.
- On io_uring `net.Receiver.next` names a failed connection as it does on every other backend: one the kernel gave up on is `ConnectionTimedOut` and a network that went down `NetworkDown`, where each was `Unexpected`.
- On io_uring a thread outside the runtime may call `net.Receiver.next` on a pool made with the runtime's `Io`, as on every other backend; it got `Unexpected`.
- `Signals.start` that fails with `SystemResources`, for want of a descriptor, takes none of the 32 places a process has for listeners: each failure kept one for good, and after 32 every start was `TooManyListeners`.
- On macOS and the BSDs `waitAny` on several processes reports one only once `waitpid` can reap it, also where two end together: it held back the first it was told of and reported the second a moment early.
- On Windows `kernel.overlapped` under a hooked `Io` (`reactor.testing`) is `Unsupported` and makes no call, as every wait but a `Wake`'s is; it made the system's call and, where that went on, stopped the program.
- A runtime's `Io.lockStderr` or `Io.tryLockStderr` that ends with `Canceled` holds nothing. A task canceled before the runtime's first use of standard error got the error with the lock taken, and every other task waited for it for good.
- A file or socket closed by a task whose loop has no room for another operation is let go of by the loop as any other: on epoll and kqueue a read of the next descriptor of its number waited without end, and on io_uring that number could name the closed file still. `Loop.submit` takes a `close` or an `abort` past `Loop.Options.max_ops`.
- A thread that waits through a runtime's `Io` on a mutex, or on anything else over a futex, and is canceled as a wake reaches it, is woken, and the cancel comes at its next cancelation point, as for a task. It left with the wake, and the next waiter slept on with the mutex free.
- On io_uring, a file or directory opened, created or looked at by a name longer than the file system takes is `NameTooLong`, as on `Io.Threaded`; it was `Unexpected`.
- A lookup over DNS of a name asked for as given only after the search domains reports `NameServerFailure` where a server had no usable answer for one of those: it said `UnknownHostName`, as if a retry could find nothing.
- On Windows, a lookup whose canonical name is longer than `canonical_name_buffer` gives its addresses with no canonical name; the name was written past the buffer's end.
- On macOS, `reactor.net.message.send` takes control data with no data beside it, and `receive` a call with no room for data, as documented; both were `MessageTooBig`. A stream write of control data alone on kqueue, and a stream read with room for nothing else, were `Unexpected` in the same way.
- A `reactor.net.connect` from a fixed `local_address` already connected to the same peer is `AddressUnavailable` on macOS and the BSDs, as on Linux; it was `Unexpected`. A connect the system has no memory for is `SystemResources`.
- On Windows, off a runtime, a `reactor.net.connect` with a `local_address`, a receive buffer or an interface names its failure as on a runtime and on POSIX: a host that does not answer is `Timeout`, one with no route `HostUnreachable` or `NetworkUnreachable`; all were `Unexpected`.
- On io_uring, macOS and the BSDs a host that waits by `backendHandle` and `nextTimeout`, a `Loop`'s or a `Runtime`'s, does not sleep past an operation submitted since the loop last asked the kernel, as by a timer's callback: `nextTimeout` is zero until the next `run`, which hands the operation over.
- `Loop.run(.nowait)` returns, and other completions are delivered, where a timer's callback submits it again for a time already passed: that timer fires at the loop's next turn. The run fired it again and again, for good.

## [0.10.4] - 2026-12-22

### Fixed

- A burst of ready tasks reaches every sleeping worker it has work for, whether a task or a thread outside the runtime started it. A wake goes to a worker no other wake is on its way to, and a worker that finds more than it runs next wakes another; the pushes of a burst all woke the same worker, and tasks that only compute then ran one after another while the rest slept. A worker going to sleep as tasks are queued on another either sees them or is woken for them: on x86 it could do neither, and slept until that worker was free or another wake came.
- A task whose idle stack was held for trimming wakes a sleeping worker when it is made ready behind a task that computes, as any other does.
- A task that waits through another runtime's `Io` (a sleep, a futex wait and so an `Io.Mutex`, `Io.Event` or `Io.Queue`, a socket or file operation, a batch, a lookup, an await of its future or group) resumes on its own runtime's processors, and its stack goes back to its own runtime's pool. An await of another runtime's future returns when the future ends as the await registers. In Debug builds a wake checks that the task is the scheduler's it wakes on.
- A task that asks another runtime's `Io` for random bytes no longer uses a generator of that runtime's processors, which it took by its own processor's number: one in use on another thread, or past the last.
- `Io.Group.await` and `cancel` return only once every member has ended, also when a member is started while the last one before it is ending. A member that counts the group empty counts again under the group's lock before it wakes the awaiter.
- `Runtime.stop` and `deinit` return also when a spare thread, or a worker whose processor was handed on, goes to wait for a processor just as the runtime stops: it sees the stop, or is woken by it.
- A runtime's `HostName.lookup` whose lane can make no thread for the call (the system or `Offload` has none left) returns `error.SystemResources`.
- A call a runtime's `Io` answers without waiting is a cancelation point and is paid for by the task's budget, as one that waits: a positional read of cached data on io_uring takes a cancel, and it, a file call made on the worker, the calls std's code answers at once and a batch await whose operations complete at once yield to other tasks once the budget is spent. A batch await takes a cancel at entry when it has an operation to make or to wait for, as on `Io.Threaded`; what it had submitted stays submitted.
- `net.message.receive` and `net.message.send` are cancelation points whether or not the socket is ready, as `net.Receiver.next`, `waitAny` and std's operations are, and on a runtime each call pays from the task's budget.
- Off a runtime `kernel.overlapped` is a cancelation point whether or not the call ends at once, as it is on one: a task looping on calls that do was not canceled.
- `Loop.cancel` of a timer from the callback of another timer due at the same tick completes it once, with `Canceled`, inside the call, and the other timers of that tick still fire. A tick's timers are all listed as due before the first of them fires, so a cancel from a callback takes the timer out of the list it is in.
- On Linux a message received with `ReceiveFlags.trunc` holds no more than the buffer it was received into, on io_uring and on epoll, in a batch or alone: `message.data` is the part of a cut datagram that is there, and `message.flags.trunc` says it was cut.
- On epoll a stream write of more pieces than one call takes (more than eight buffers, or a byte repeated past 512 times) leaves the socket as writable as it is: the next write is made at once. It was taken for a write that had filled the socket, so the next one waited for room the kernel had no reason to announce, until the peer sent something or closed.
- On epoll a stream read that takes less than its buffers hold leaves what is still queued to the next read: one that stopped at a Unix socket's message with control data (a descriptor passed), at TCP's urgent data, or at the eight buffers one call fills. It was taken to have emptied the socket, so the next read waited until the peer sent again. A short read says a socket is empty only for plain TCP bytes.
- On epoll and kqueue closing a descriptor ends what waits on that descriptor and nothing else, in a process with any number of them open. Descriptors whose numbers were a multiple of 4096 apart shared one record of their closes, so a close of one could end another's waiting read or write as `SocketUnconnected`, or a listener's accepts as `SocketNotListening`. Each number has its own record now; a process past 65,536 descriptors takes 256 KiB from the system for each further 65,536.
- On kqueue, under a load that fills its changelist (some 250 registrations in one pass), an operation that waits on a descriptor is woken by it, and every event the kernel gave is acted on. Handing over a full changelist takes events, and one of them could let go of the record the operation was about to wait on, which was then used all the same, so the operation never completed; and a `real` or `boot` timer that fired as the changelist was full took the next events over those not read yet.
- On io_uring an accept made after one failed (`ProcessFdQuotaExceeded`, say) is tried at once, and a listener serves every task waiting on it. A failure kept the listener from arming another accept until all it had armed before had completed, so the connection the failure left in the backlog waited for the next client to come, and of two tasks waiting the second could wait on with nothing armed for it.
- On io_uring an accept made while the loop has no room for another operation fails with `SystemResources`, as any other operation does, where it could wait with nothing armed for it.
- On io_uring a listener keeps to eight accepts, armed or accepted ahead, also where its ring's queues are full as it arms one: a completion handed back at that moment could have it arm one more, and a ninth connection accepted ahead stopped the program.
- On io_uring closing a listener ends every accept waiting on it with `SocketNotListening`: one whose request had just taken a connection as the close came was left waiting.
- On io_uring `Loop.nextTimeout` is zero while an accept the loop has answered or canceled waits for the next `run` to deliver it, as for any other completion, so a host that sleeps by it does not sleep past one.
- On io_uring a `net.Receiver` holds no buffer of its pool but the one it lent, as on every other backend: each `next` is one receive, the kernel picks its buffer once the bytes are there, and the request is over when `next` returns, by a timeout or a cancel too. Bytes nobody has asked for wait in the socket, so `SystemResources` says that the buffers of the ring's share are lent, or that the loop has no room for another operation. It runs on Linux 5.19, reactor's floor for io_uring, where it asked for a multishot receive, which came with 6.0.
- On io_uring a `net.Receiver` may be moved between calls, as on every other backend: nothing of the kernel's or the pool's points at it once `next` returns.
- On io_uring a reset connection is `ConnectionResetByPeer` to a `net.Receiver`'s next receive on whichever worker its task runs, never the end of the stream.
- `net.listenPipe` reads an SDDL security descriptor (`net.pipe.Security.sddl`) of any length the system does; one it cannot read is `InvalidSecurityDescriptor` at any length, and one there is no memory for `SystemResources`.
- `net.PipeListener.accept` passes over a client that connected and closed before it and waits for the next, on the same instance, so the pipe's name is never free for another server meanwhile. A failure of the waiting instance is one accept's: the next one starts on a new instance.
- On Windows a program whose `Signals` listener is told of a console's `close`, a `logoff` or a `shutdown` has the time the system gives a process to act on it (5 s for a close): the console's handler stays until the process exits or that time is up, where it returned at once and the system ended the process with it. `Signals.stop` returns meanwhile as at any time.

## [0.10.3] - 2026-12-20

### Changed

- A runtime's lookup on a libc target ranks the addresses the hosts file gives an absolute name (`localhost.`) by RFC 6724 (`order.sort`), as `net.resolve` on std's `Io` and reactor's other lookups rank theirs, where 0.10.1 kept the file's order. 0.10.1 kept it because a ranking inside the runtime's own lookup seemed never to return; that test ran on the scheduler's idle test backend, which completes no connect, and on a runtime over the kernel's queue the ranking returns.
- The idle test backend (`testing/Threads.zig`'s) refuses by name, at once, an operation it would never complete (a connect, a read, a readiness wait), where a test that waited on one stopped only at the runner's watchdog two minutes later with nothing to say what it waited on. A test that parks one on purpose, for its deadline or a cancel to end it, says so with `Threads.initParking`. Tests only; no public API changes.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Pins aegis 0.5.1 and shuttle 0.6.1.

## [0.10.2] - 2026-12-20

### Fixed

- A cancel that reaches a task as it starts a futex wait (a runtime `Io`'s `futexWait`, and so a wait in `Io.Mutex`, `Io.Condition`, `Io.Event` and the like) ends the wait with `error.Canceled`. The wait made its cancel reachable before it took its place among the address's waiters, and a cancel in between found no waiter to take out, did nothing, and left the request raised: the task then parked with nothing left to wake it, for good, or until its timeout as if no cancel had come. The cancel is now recorded on the waiter, which the wait finds before it parks.
- A cancel that reaches a task as it hands a call to a lane (a call std's `Io` makes on a lane, `ext.blocking`, `ext.syncLane`) drops the call, which never runs, and the call returns `error.Canceled`. The task made its cancel reachable before the lane had the call: such a cancel found nothing to stop, so the call ran to its end, ignoring it, and on a lane that had made no thread yet the cancel waited for an idle one forever. The lane now keeps the cancel and drops the call when it comes.

## [0.10.1] - 2026-12-20

### Fixed

- On a libc target `net.resolve`, and a runtime's own lookup (`HostName.lookup` on its `Io`), find an absolute name the hosts file has as its relative name, before libc's `getaddrinfo` is asked the name as written. 0.10.0's fix reached only the stub, the lookup of targets without libc: libc's hosts source matches a name only as written (FreeBSD's `_gethtent` compares each with `strcasecmp`), so on FreeBSD `localhost.` went to a name server, and failed on a machine with none that answers it. A relative name, and an absolute one the file lacks or a file that cannot be read, are libc's as before.

## [0.10.0] - 2026-12-18

### Breaking

- `Loop.Kept` is `void` where the system has no io_uring (every system but Linux), as `backend.Uring` is, so `Loop.Options.kept` is `?*const void` there: a set of descriptor numbers, it never compiled for Windows' handles, and no loop but io_uring's reads it.
- `Loop.completionKey` returns `error{Unsupported}!usize`, where it returned `usize`, and `kernel.Overlapped.InitError` gains `Unsupported`: off Windows `completionKey` and `kernel.Overlapped.init` return `error.Unsupported`, and `kernel.Overlapped.start` ends the call at once with `NOT_SUPPORTED`, none of them reaching the system, where each was refused at compile time. `kernel.Overlapped` and `kernel.Completion` are data on every system, so a program that holds one compiles anywhere and a root that compiles every public declaration analyzes them off Windows. On Windows each call is as it was; write `try Loop.completionKey()` where `Loop.completionKey()` was.
- `net.connect` with a timeout never connects unbounded: off a runtime's task it races the connect against a timer, each a task of its own, the timer started first, and with no task for either it fails with `ConcurrencyUnavailable` (in `net.ConnectError`) before the connect starts, where it connected unbounded and said so; a socket reactor makes on Windows (an option, a local address or an interface asked) is refused so too. `net.Connected.timeout_enforced` is gone: every connection `net.connect` returns kept its timeout. With no timeout asked a connect needs no task, and runs as before.
- `net.Deadlines` is one call, `net.Deadlines.operate(io, &watch, operation, deadline)`, on a `net.Deadlines.Watch` made as before: `net.Deadlines.init`, `net.Deadlines.tighten`, `net.Deadlines.add`, `net.Deadlines.remove` and `net.Deadlines.deinit` are gone, and with them the watching task's state (`net.Deadlines.watching`, `net.Deadlines.watcher`, `net.Deadlines.armed`, `net.Deadlines.parked`, `net.Deadlines.tick`, which a `net.Deadlines` required, and `net.Deadlines.nudge`; `net.Deadlines.Watch.node` and `net.Deadlines.Watch.deadline`). Off a runtime `operate` runs the operation in a task of its own, raced against its deadline. With no task to be had, the `Io` bounds the operation where it can (`operateTimeout`; a write sent at most 1 KiB at a time, which a socket reported writable takes without blocking, so it may be short), and where it cannot (`Io.Threaded` refuses a timed socket operation on Windows) a stream socket's read or write is bounded on the calling thread: a read waits for the socket to be readable until the deadline and then reads; a write sends what the socket takes without waiting (on Windows an overlapped send the deadline cancels), and may be short. Anything neither can bound (a datagram send or a named pipe's operation on an `Io` with no bound of its own) fails with `ConcurrencyUnavailable` (in `net.Deadlines.OperateError`) before it starts, and is never run unbounded. A named pipe's operation off a runtime is ended at its deadline too, where `add` refused its watch and it ran unbounded. Drop the `Deadlines` value and its `add`/`remove`, and call `net.Deadlines.operate(io, &watch, ...)` where `deadlines.operate(io, &watch, ...)` was.
- `net.resolve` (its `net.ResolveError`) names a failure as std names a lookup's (`HostName.LookupError`), where every failure but a cancel was `NameNotResolved`: `UnknownHostName` (no such name, NXDOMAIN or NODATA), `NameServerFailure` (no server gave a usable answer: each timed out or failed, SERVFAIL, `EAI_AGAIN`, `WSATRY_AGAIN`), `NoAddressReturned` (no address of the family), `DetectingNetworkConfigurationFailed` (`/etc/hosts` or `/etc/resolv.conf` there but unreadable), `ResolvConfParseFailed`, `SystemResources`.
- `Loop.deinit` takes no allocator: the loop keeps the one `Loop.init` took, in the private field `Loop.gpa`, which a `Loop` now requires beside `Loop.backend`, `Loop.clock`, `Loop.max_ops`, `Loop.owner` and `Loop.wheel` (`Loop.init` makes one).
- `net.PipeListener.accept` (also `net.pipe.PipeListener.accept`) and `net.pipe.connectPipe` return the pipe's owner, an `aegis.own.OwnedIo` over the `Io.File` released once by `deinit(io)`, where each returned the `Io.File` for the caller to close.
- `net.Deadlines.Watch.Target.pipe` is the pipe's `Io.File.Handle`, where it was the `Io.File` (a watch is made by `net.Deadlines.Watch.initPipe` as before); `net.Deadlines.nudge` and `net.Deadlines.parked` are `aegis.Atomic` cells, where each was a `std.atomic.Value(u32)`.
- `Loop.ready` and `Loop.reaped` are of the public type `Loop.List`, and `Signals.listener` points at the public `Signals.Listener`: each type was private, and is otherwise unchanged.
- `net.setOptions` takes the `Io` first, `setOptions(io, socket, options)`: a socket's options are set behind reactor's seam, where an `Io` whose sockets are not the system's (a simulation's, through `reactor.testing`) is told the options and no raw `setsockopt` runs. The options step inside `net.connect` goes through it too. Write `setOptions(io, ...)` where `setOptions(...)` was.
- A handle reactor's own calls hand back comes with its one owner, aegis's (`aegis.own.File`, `aegis.own.Stream`, `aegis.own.Server`), where it was a bare `Io.File`, `Io.net.Stream` or `Io.net.Server` the caller was told to close: `net.connectPipe` and `PipeListener.accept` give a `net.owned.File`, `net.connectUnix` and `net.Connected.stream` a `net.owned.Stream`, `net.listen` a `net.owned.Server`, each the aegis type of that name, so a handle passes to any package as one type. `deinit(io)` closes it; `borrow()` lends the handle; `take` moves it out to be kept. `net.PipeListener.next` (also `net.pipe.PipeListener.next`) holds an `aegis.own.File`, where it held reactor's private owner of an `Io.File`.
- `net.listenPipe` takes the `Io` first, `listenPipe(io, path, options)` (also `net.pipe.listenPipe`): the pipe's first instance is made behind reactor's seam, and under a hooked `Io` (`reactor.testing`) it answers `NamedPipeUnsupported`, as `net.connectPipe` and `PipeListener.accept` do; `net.pipe.disconnect` does nothing there. `net.pipe.AcceptError` gains `NamedPipeUnsupported`, and `net.PipeListener` holds the field `net.pipe.PipeListener.sys`, the system it was made on, which makes its instances and which a `net.pipe.PipeListener` now requires beside `net.pipe.PipeListener.buffer_size`, `net.pipe.PipeListener.descriptor`, `net.pipe.PipeListener.name`, `net.pipe.PipeListener.name_len` and `net.pipe.PipeListener.next` (`net.listenPipe` makes one). Write `listenPipe(io, ...)` where `listenPipe(...)` was.
- `Wake.handle` returns `?Io.File.Handle`, null for a wake made under a hooked `Io` (`reactor.testing`), which has no kernel object; `Wake`'s private field is `Wake.signaled`, where it was `Wake.notify`. `Process.OpenError` holds `Unsupported`, which `Process.open` returns under a hooked `Io`, as `Signals.start` and `Job.attach` now do there. Under a hooked `Io`, `wait` and `waitAny` take wakes, and any other member is `Unsupported`. Migration: a program with a wait loop of its own unwraps `handle()` for a wake it made on the system.

### Added

- `net.peek(io, handle)` and `net.Peek`: a look at a socket that neither waits nor takes anything (`recv` with `MSG_PEEK` and `MSG_DONTWAIT`), behind the seam: null on Windows and WASI and under a hooked `Io`, where the caller reads through its `Io`. It was uplink's own raw call.
- `reactor.testing`, made by the build's `testing(reactor, shakedown)`: a `Seam` whose `io()` is an `Io` over a base (a `Sim`'s) where reactor's raw socket calls ask the test instead, as airlock's seam does: the options asked are recorded (`asked()`), never set, and a peek answers nothing. Production reactor carries one compare of a vtable slot.
- A `net.connect` that makes its own socket (a `local_address`, an `interface`, `reuse_address`, or an option set before the connect) goes behind the seam too: under a hooked `Io` no system socket is made, and `reactor.testing`'s `Seam` makes the connection on the base's simulation (shakedown's `Sim.socketsOf`): bound where asked, its port shared only as `reuse_address` asks, ended at its `timeout`, its options told (`asked()`). Over a base that is not a simulation's it panics and says why: there is no system socket to make under a hooked `Io`. A connect restricted to an `interface` ends the simulation's run as unmodeled.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- Development on preflight 0a1f5b9 and shakedown 0.8.0, and the workflow generated for its ci, release and nightly tiers: a fuzzed property's body runs on `std.testing.io`, the input's own, as shakedown's `Case.io` is gone.
- A runtime's task that waits or blocks through an `Io` that is not the runtime (std's `Io.Threaded`, or a layer over the runtime, as shakedown's `Layer`) holds up none of its processor's other tasks: `wait`, `waitAny` and `Wake.wait` wait on the task's own loop, `blocking` and `syncLane` run the call on the runtime's lane, and Windows' `Job.next` waits on the `wait` lane, as each does through the runtime itself. They waited on the calling thread, which held the processor for the whole wait: on io_uring, whose rings are each one thread's and whose processors nothing hands on, the processor's other tasks did not run and its completions were not reaped until the wait ended, and a task answering what the wait waited for made it time out (uplink's DNS stub, under a layer with no task to spare, timed out waiting for its own test server). A socket's operation `net.Deadlines` bounds with no task to race it in waits the same way. `fallbacks` counts a call made on a thread running no runtime's task, where it counted one made through an `Io` that was not a runtime.
- A processor's switch count (`Scheduler`'s, which the monitor samples) is one `aegis.units.Count` type, `Monitor.Passes`, the processors' and the monitor's alike: the monitor compares two samples with the count's own `eql`, where it compared their bare values.
- reactor's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass.
- Development: names that were plan labels say what they hold (review 3): `src/later_test.zig` is `src/native_test.zig`, its tests `native: ...`, the native backends' lifetime regressions; `bench/v11/` is `bench/suite/`, the harness that runs a package's own suite on reactor's task stacks for the per-package measurements, its module `reactor_suite`, its step `reactor-suite` and its program `suite-prepare`. Still compiled by `check`, so the harness stays in the build's graph until those measurements run.
- Development: the benches write standard output and standard error through a streaming writer, where a positional one wrote them at an offset: output appended to a file was written over from its start (glint P014).
- `net.Deadlines` keeps its watching task in a group, the new field `net.Deadlines.watcher`, which `deinit` cancels; the task ends by that cancel, where it was a future whose cancel dropped the task's end.
- On io_uring, a regular file the ring cannot register keeps its slot as a file that is no regular one does, going by its own descriptor without a registration tried on each submission, where the slot stayed free and the next submission on the file tried again.
- Pins aegis 0.5.0 and shuttle 0.6.0.
- On aegis 0.3.0: the condition waits in the IOCP notifications and the network receiver are the guard's (`held.wait(&condition, io, deadline)`), as aegis 0.3.0 has them. No public API changes.
- A signal set once that another side waits for (a lane's gate, a receiver's ready, a lane call's finish, a new one each round) is aegis's `Signal`, set once and waited on; reactor's own `sync.Done`, which stood in for it, is gone. Nothing outside reactor named it.
- `net.connectUnix` returns `net.ConnectUnixError`, std's `UnixAddress.ConnectError` with `NameTooLong`.
- The idle test backend's wake word is an aegis `Atomic` that waits and wakes on itself, where it was a `std.atomic.Value` whose `.raw` word went to std's futex. Tests only; no public API changes.

### Fixed

- A lookup of an absolute name, with the root's trailing dot (`localhost.`), finds it in the hosts file as the name without the dot is found, as resolvers do: it matched no line and went to a name server, so on a machine with none it failed for a name the machine answers itself.
- On the IOCP runtime a pipe whose server disconnected it (`PIPE_DISCONNECTED`) is the end of its stream to a read (`EndOfStream`) and a broken pipe to a write (`BrokenPipe`), as a pipe whose other end closed is, where both were `Unexpected`.
- On epoll a wait (`wait`, `waitAny`, `Wake.wait` and every native wait on a descriptor) registers the descriptor again before it parks, in place of the `poll(2)` it asked: `EPOLL_CTL_MOD`, and `EPOLL_CTL_ADD` where the kernel no longer has it. A descriptor closed with a plain close, which no loop hears of, and its number taken by another, was waited on through the registration the kernel dropped at the close, and the wait was never reported. It costs the one call the `poll(2)` did. An operation's descriptor is unlike a wait's: it stays the runtime's until it is closed through the `Io` (or announced with `Loop.closing`), and closed any other way, with its number taken by another, an operation on the new descriptor waits forever, which `Runtime.io`, `Loop.submit`, `Loop.closing`, `net.Receiver.init` and the README now say.
- Under a hooked `Io` (`reactor.testing`) `wait`, `waitAny` and `Wake` reach no system call, where they polled the simulation's handles as this process's descriptors and a `Wake` was an eventfd or pipe no simulated task could wait on: a `Wake` is a word that `Io`'s futex waits on, signaled through the `Io` it was made under; any other member, a handle no `Io` operation reports ready, is `Unsupported`; and `Process.open`, `Signals.start` and `Job.attach` answer `Unsupported`. Every raw call of reactor's waits, as of its networking, reads one switch a test throws (`sys/raw.zig`); a test runs every wait on a simulation with raw calls fatal by name.
- Under a hooked `Io` (`reactor.testing`) no call of `reactor.net` reaches the system, where seven did: `net.listen` with socket options made a system socket; `net.resolve` with no task to spare asked the C library's resolver; `net.Deadlines.operate` with no task and no bound of the `Io`'s own polled and sent on the handle itself; `net.message.send` and `net.message.receive` sent and received with raw calls; `net.Receiver.next` off a runtime polled and read the handle; and on Windows `net.connectUnix` connected through Winsock and `net.abort` sent an AFD control the simulation has no model of. Under a hooked `Io` now `listen` listens on the `Io` and tells the hook the options, `resolve` and `Deadlines.operate` answer `ConcurrencyUnavailable` without starting, messages and a receive group read and write through the `Io` (control data as std carries it), `connectUnix` is the `Io`'s connect and `abort` its shutdown. Every raw call in reactor's networking goes through one door, which asks for the seam's hook first, and the source rules keep the rest of `ext/net` from reaching the system around it; a test runs every entry point under a hooked `Io`, raw calls fatal by name.
- A runtime ended within a second of a stack trim on a worker no longer cancels that trim's timer from the thread ending it: each thread that holds a processor at stop cancels its processor's timer itself, on the loop it owns, and the home processor's is canceled by the thread ending the runtime. In Debug, `Runtime.deinit` panicked with `l.owner == std.Thread.getCurrentId()` (relic's tests under QEMU riscv64, whose slow run kept a worker's timer armed to the end); the timer outlives its last candidate by up to a second, and `Core.deinit` canceled every armed one across threads. `Trims.deinit` now finds none armed.
- On Windows a deadline ends a datagram socket's receive or send as `Timeout`, where off a runtime the caller got a receive with nothing in it: `Io.Threaded` there reports the cancel the deadline makes inside the result, `.{ error.Canceled, 0 }`, where POSIX's returns `error.Canceled`. `net.Deadlines.operate` reads it as the cancel it is; a send canceled after some messages went keeps their count.
- A deadline ends a pending operation on any socket, a datagram socket's receive with no sender included, where off a runtime it ended one by shutting the socket down, which an unconnected datagram socket refuses as not connected, and the receive waited forever (Darwin and the BSDs; uplink's DNS stub hung on a server that never answered). `net.Deadlines` ends the operation by the `Io`'s own cancel (a signal that breaks the blocked call on POSIX, the pending AFD request canceled on Windows), and shuts a connection down after only to poison it for the peer. The watching task and its tick are gone. `net.abort` says it ends waits on a connection only: a socket with none, which answers that it is not connected, is not read as ended.
- A lookup on a `Runtime` reports why it failed, where every failure was `UnknownHostName`: the stub resolver queried 127.0.0.1:53 when `/etc/resolv.conf` could not be opened for any reason (only its absence means the local server now), read a failed `/etc/hosts` or resolv.conf as no such name, and getaddrinfo's and Winsock's codes were all one.
- The message test puts the descriptor it passes where `CMSG_DATA` reads it on each system: FreeBSD's control header is 12 bytes and its data starts at the next long, so the test's descriptor sat 4 bytes early and the kernel saw a message with no rights in it. Tests only.
- The test of a stack the system refuses to make usable maps a read-only file over the stack, which `mprotect` refuses on every POSIX system, where it unmapped the stack: FreeBSD's `mprotect` skips a hole in its range, so an unmapped stack was no refusal there and the spawn wrote into it. Tests only.
- On Darwin, where a send ignores `MSG_DONTWAIT`, a readiness loop's send to a socket it cannot record or put in non-blocking mode fails its submission (`SystemResources` or `Unexpected`), where the send went ahead in blocking mode and could hold the loop's thread until the peer read, forever where the reader was another task of that loop.
- On kqueue, a wake whose trigger the kqueue refused leaves no wake pending, so the next wake triggers again (as IOCP's already did), where every later wake was dropped until some other event woke the loop.
- On the readiness backends, a connect that put a blocking socket in non-blocking mode and cannot put it back fails with `Unexpected`, where it succeeded with the socket left in non-blocking mode; a connect that failed, or was canceled, still reports its own error.
- On the readiness backends, an idle descriptor is let go from inside the poller's events only where its changelist has room, the next event trying again, where letting it go handed a full changelist to the kernel from inside the events it had given, which takes the next events into the buffer still being read.
- A `resolv.conf` option whose value is past 255 (`ndots:300`) is clamped as any value past the option's range is, as resolv.conf(5) says, where the option was skipped.
- On Windows a Unix socket connects on the runtime: its `netConnectUnix` connects through Winsock, as `net.connectUnix` does for every other `Io`, where it drove AFD itself and the system refused the endpoint at its bind (`STATUS_INVALID_PARAMETER`), so every Unix socket connect on IOCP failed. The handle is bound to the port on first use like any other. The raw AFD path (`openUnix`'s Windows half, the unnamed bind, IOCP's Unix connect) is gone. Every backend test now runs on IOCP too, where none had.
- `net.abort` reads what the socket answered: an abortive disconnect (Windows) or a shutdown the socket refuses for any reason but having ended already (not connected, reset, disconnected) stops a Debug build there, naming it, where the answer was dropped. Such a refusal leaves a read or write waiting on the socket with nothing to end it, a deadline's included, so it was a silent hang. It is a check, not an error returned: no caller has a way on from one (a deadline's watching task, a server closing its connections).
- A lookup canceled while it opened or read `/etc/resolv.conf` or `/etc/hosts` is `error.Canceled`, where the open's cancel read as no file (the default server, no hosts entry) and the read's as `NameNotResolved`.
- A DNS stub lookup canceled while it binds a query's socket or writes a truncated answer's query over TCP is `error.Canceled`, where the bind's cancel moved on to the next server or attempt and the write's read as `NameNotResolved`.
- A canceled task's wait is `Canceled` whether or not its set is ready: `waitAny`, `wait`, `Wake.wait`, `Job.next`, `Signals.next` and `net.Receiver.next` check for a cancel as they start, as std's own operations do. They returned a ready member, a waiting message, signal or bytes first, so a task looping on a set that stayed ready was never canceled.
- A Unix socket path that does not fit the system's socket address, 104 bytes with its ending zero on macOS and the BSDs and 108 on Linux, is `NameTooLong` from `net.connectUnix` before any socket is made, where std 0.17's `Io.Threaded` copied it past the room (std's `UnixAddress.max_len` is 108 everywhere). A runtime's own Unix connect answers it `FileNotFound`, as on Windows, where it cut the path to fit and could reach another socket.
- `net.resolve` on an `Io` that is not reactor's returns `Canceled` when its lookup task ended canceled, where the queue's closing empty made it `NameNotResolved` and the cancel was lost. Found by uplink's fault sweep on shakedown's simulated network.
- `Runtime.stats().handoffs` counts a processor handed to a spare before the spare has it (in `Scheduler.handOff`), where the monitor counted it once the spare could already run its tasks: a task the spare ran could be seen done while the count still lacked its handoff, which failed the handoff tests' count under a slow build (hardened-fuzz, release run 43867718536).
- The handoff tests' reader cancels the writer it started when its own open of the pipe fails, where it returned with the writer's task never awaited or canceled and the runtime's stop found a task stack still in use (FreeBSD's release tier, whose 9p scratch refused to open a pipe).

## [0.9.0] - 2026-10-28

### Breaking

- On the aegis 0.2 line: reactor pins aegis 0.2.3, shuttle 0.5.0 and airlock 0.6.0, whose types its own carry, so a consumer moves with it.
- `net.Deadlines.Watch.fired` is a `sync.Raised`, read with `fired.raised(.acquire)`, where it was a `std.atomic.Value(bool)` read with `load`.
- `Loop.Op.callback` is `Op.completion`, a `?*Loop.Completion`: an intrusive node, `Completion { run(*Completion, *Loop, *Op) }`, kept in the record that waits and found from it by `@fieldParentPtr`, where the callback found its record from an address in `user_data`. `user_data` stays the reaping caller's tag.
- `net.Deadlines.Watch` watches a socket or a named pipe: its `socket` field is `target`, a `Watch.Target`; `Watch.init(socket)` is as it was, and `Watch.initPipe(file)` makes a pipe's.

### Added

- `syncLaneFor(Blocking)`: a library's `Blocking` whose jobs run through `syncLane`, as airlock's typed runner takes it.
- Windows named pipes (`net.pipe`): `net.connectPipe` opens a client's end, a busy pipe tried again until the timeout; `net.listenPipe` makes a server's, its security descriptor the caller's (SDDL, or the token's default named as such), clients of other machines refused, a fresh instance made as each client is accepted (`PipeListener.accept`); `pipe.disconnect` ends a server instance's client from any task, as `abort` ends a socket. Each handle is an `Io.File` opened for overlapped calls, so a runtime finishes its reads, writes and listens on its port. `pipe.readPipeWithin` waits a bounded time for bytes on a runtime. A pipe's deadlines are kept on a runtime; off one, `Deadlines.add` refuses a pipe's watch and its operations run unbounded. Off Windows each call is `NamedPipeUnsupported`.

### Changed

- The kernel is named by no address. An io_uring completion's `user_data` is a slot and its generation in the ring's table (`backend.Slab`), so a stale or forged completion is refused and counted rather than followed. An IOCP completion's context is its status header, from which its operation or batch is found by `@fieldParentPtr`. Every pointer conversion and foreign declaration left is one the kernel's or std's contract forces, named at its site.
- The runtime's synchronization is aegis cells (`Atomic`, `Condition`, `BlockingGuarded`): its flags one `sync.Raised` naming each ordering, its counters Counts, its stack depths Bytes, and a run queue's slots, an inbox's head, a processor's owner and a future's awaiter pointer cells, at the orderings they had. An operation's phase is an aegis `state.Machine`, every move checked in every build.
- Pins shuttle 0.5.0.

### Fixed

- Eight expressions Zig 0.18 refuses as ambiguous operator precedence are parenthesized as Zig 0.17 reads them: a readiness key's generation and index, a slot's owner word, a hash's bucket, a deadline's test, and an error caught before an optional is unwrapped (glint's Z034).

## [0.8.7] - 2026-10-27

### Fixed

- Windows: a task's switch no longer ends the process at a page edge. shuttle's switch set the next stack's bounds in the thread information block, then made calls on the stack it was leaving; a call that first touched that stack's guard page raised a guard page violation no handler took, and the process ended with no message. A runtime switches from task stacks to a scheduler stack below them, so a task that parked at such a depth crashed the program, in Debug builds where those calls are made (uplink's HTTP/2 server tests on IOCP). shuttle 0.3.4 exchanges the bounds as the stack pointer moves; it pins aegis 0.1.17, which reactor takes with it.

## [0.8.6] - 2026-10-27

### Fixed

- io_uring wrote one file's data into another file. A ring held each regular file it was handed as a fixed file, by its descriptor number, until a close through the runtime let it go; a file closed any other way kept its slot, and the next file opened outside the runtime with that number was read, written and synced as the closed one. airlock closes its temps that way (a raw `close`, for close's `EIO`), so on a `Runtime` with the io_uring backend (Linux's default where the kernel has it) a durable write after another could land in the earlier file and leave its own empty: every user of airlock there is affected (chronicle, relic, uplink's disk cache), and anything that opens or closes a file outside the `Io` and reads or writes it through it. A ring now holds as fixed files only the files the runtime opened itself, and lets each go when the runtime closes it; every other descriptor is used by its number, which the kernel resolves to the file that has it now. A file the runtime opens is closed through it, as std's `Io` asks. A bare `Loop` holds as fixed files only the descriptors its caller records in `Options.kept`.
- Windows: a listener that did not ask for `reuse_address` keeps its port. AFD's bind begins with how the port is shared, which std 0.17 calls a mode: its "passive" listener bind is a sharing one, so a later bind asking to reuse the port took it. reactor binds as Winsock does: sharing only when asked, a connect's own end as a wildcard (`afd.Share`). A reusing bind over a port held otherwise is `AccessDenied`, an ordinary one `AddressInUse`.
- Windows socket options read back: AFD answers a get in the call's output buffer, a boolean in one byte, where reactor passed none and every read failed (`BUFFER_TOO_SMALL`). `send_buffer` is AFD's own send window, which is what Winsock's `SO_SNDBUF` is; asked of the transport it was refused, and so was every connect or listen that asked for one. AFD keeps it only on a connected socket (one set earlier, or on a listener, is taken and dropped), so on Windows a connect sets it once connected, as Winsock does, and a listen asking for it is `OptionUnsupported`: `setOptions` gives an accepted socket its own (`net.send_buffer_when_connected`). Proved on the windows-latest and windows-11-arm runners, where these tests had failed since 0.8.3 and 0.8.4.

## [0.8.5] - 2026-10-25

### Changed

- A `net.connect` asking only for `nodelay` and keepalive connects through the `Io`'s own connect and sets them just after, so a wrapping `Io` (a test's layer, a fault injector) keeps its connect; they count from the first write. The buffers and the traffic class, which the first segment fixes, still go on a socket reactor makes before it connects.

## [0.8.4] - 2026-10-25

### Added

- Socket options: `net.SocketOptions` (`nodelay`, `keepalive` as `.off` or on with its idle time, interval and probe count, `send_buffer`, `receive_buffer`, `traffic_class`), on `net.ConnectOptions.socket` and on the new `net.listen`, both setting them on the socket they make before it connects or listens, which is when the buffers count; `net.setOptions` sets them on a socket already made, and on Apple's systems makes it raise no `SIGPIPE` on a write to a closed peer, as every socket reactor makes (an accepted one does not inherit it from its listener). A refused option is returned by name (`OptionUnsupported`, `AccessDenied`), the socket closed; Windows has no traffic class to set and says so. `net.ConnectOptions.reuse_address` shares a fixed local port (`SO_REUSEADDR`, and `SO_REUSEPORT` on POSIX), set before the bind.

### Changed

- A connect given a local address, an interface or an option makes and binds its socket itself, so what has to come first does; on POSIX one with no local address asked for is not bound before it connects, where it was bound to port 0 first, which takes a port unique across every destination.

## [0.8.3] - 2026-10-25

### Fixed

- A lane's call could wait forever for a thread to start on: the lane counted only the threads a reserve job found new, but std's executor gives a reserve job to whichever of its threads is free first, so a thread made for one could find it taken and wait idle, uncounted. A call then waited, holding the lane's queue lock, for a thread it could not see, and the thread finishing a call waited for that lock. Seen on the sync lane under airlock's `Batch` through `syncLane` (a chronicle backup); every lane could. The lane now reads its threads from the executor's own count. The test gives the executor a thread no reserve ran on and makes four calls: they hung every run before.
- On io_uring, a file closed after its task had moved between processors stayed in the registered-file table of the ring it closed from, so a later file given the same descriptor number was read through it: the old file, at the old position (a streamed read of a fresh 5,218-byte index was `EndOfStream` at once; relic-c's finding). A close ends every other processor's hold on the descriptor first, and the parks it makes for them could resume the task on one of those processors, which then closed there and passed over the one the close began on. A close now keeps its task on the processor it began on, through every park, so its own close ends that ring's hold; the same covers a listener's accept records. The test reads a file on two rings, closes it on the second while the first ends its hold, keeps the second busy so that only the first can resume the task, and reads a file opened at the same number: it read nothing, every run, before.
- A runtime's listen and bind on Windows are reactor's own over AFD, where it borrowed std 0.17's, whose bind reports every refusal but a sharing violation as `Unexpected`: a listen with `reuse_address` on a port another socket holds exclusively, or on a port in a range Windows reserves (Hyper-V's excluded ranges), is `AccessDenied`; an address that is not this machine's `AddressUnavailable`. A connect's own bind names them too, its ports used up as `AddressUnavailable`, as POSIX names it. The test holds a port with `SO_EXCLUSIVEADDRUSE` and listens over it, and binds and listens on TEST-NET-1.

## [0.8.2] - 2026-10-24

### Fixed

- `net.connectUnix` on Windows over an `Io` other than a runtime connects through Winsock (`socket` and `connect`, the path as given), as Git for Windows does, where 0.8.1 drove AFD as std 0.17 does and the system refused it: the unnamed bind before the connect failed with `INVALID_PARAMETER` once a listener was at the path, so a connect to a live daemon was `Unexpected`. Nothing listening is `ConnectionRefused` (Winsock's answer for a missing file too), a directory missing on the way `FileNotFound`. The test listens through Winsock on Windows, as Git for Windows' daemons do, writes through std's stream and reads it at the listener.

## [0.8.1] - 2026-10-22

### Added

- `net.connectUnix`: a Unix stream socket connected on any `Io`, its errors std's names everywhere. On Windows over an `Io` other than a runtime it connects by AFD through `operate`, where std 0.17's `Io.Threaded` answers `Unexpected` for a refused connect (no listener at the path) and a missing path: here they are `ConnectionRefused` and `FileNotFound`, as a runtime's IOCP backend has them.

## [0.8.0] - 2026-10-21

### Breaking

- `net.message.receive` takes `Receive` options in place of its timeout: `.timeout`, and `.rekey`, a `Wake` the owner of a kernel record layer signals once new keys are installed. Where Linux's kTLS stops its receive path after a TLS 1.3 KeyUpdate (`KeyExpired`, Linux 6.14 and later), a receive given one waits for it beside the socket and reads on under the next keys; a stopped socket polls as not readable though records wait behind it, so one that polls readable has ended or failed, and the receive answers `KeyExpired` for its owner. Without one, `KeyExpired` is answered at once, as before. Tests seal TLS 1.3 records as a peer would and let the kernel open them (`ktls`, Linux 7.0).

### Added

- A runtime's `netWriteFile` (std's `Writer.sendFile` on a stream): the kernel's `sendfile` on Linux and Darwin, where std 0.17's `Io.Threaded` answers `Unimplemented` and the writer copied through memory. Each send waits for the socket to be writable through the task's loop and asks for at most a quarter of its send buffer, so a call is seldom cut short; a socket in blocking mode (a runtime's, on Linux) is sent to in a blocking bracket or on a lane. What the writer and the reader hold goes first as a write. Darwin sends from a positional reader only; a reader or a file the kernel cannot send from answers `Unimplemented`, and the writer copies. Under Linux's kernel record layer (kTLS) the kernel seals what it sends (cloak's C9): a test sends a file through a socket whose write direction is the kernel's and opens the records it sent (`ktls`, Linux 7.0).

### Changed

- Development: the lint gates glint's A005 as well (the aegis pack's five rules at gate).
- Development: the differential properties in `later_test` run their oracle on `Case.io()`, an `Io` of each fuzzer input's own (shakedown 0.4.13 for development).

## [0.7.1] - 2026-10-20

### Added

- `net.message.send` and `net.message.receive`: a stream socket's data with its control data, on any `Io` (POSIX), each a call that never waits in the kernel and a wait for the socket's readiness through `wait` between them. The kernel's answers keep their names (`BadMessage` for `EBADMSG`, `KeyExpired` for `EKEYEXPIRED`, `InputOutput` for `EIO`, `MessageTooBig`), where std's stream read and write fold them into `Unexpected`: Linux's kernel record layer (kTLS) says with them that a record failed to open, that its receive path waits for new keys, and that the next record is not data and the read gave no control room to name its type. For cloak's kernel record layer (its C9).

### Changed

- Development: the tests read the calling thread through one helper that is never inlined (`src/testing/thread.zig`). std keeps the id in a thread-local on Linux, and an optimized test that read it before and after an `Io` call that moved its task could get the thread it left on aarch64: a check that the root came back home would pass whatever happened.

## [0.7.0] - 2026-10-18

### Breaking

- `Loop.Op` holds its `kind`, `result`, `state` and linked deadline in `backend`, the operation's backend half (`backend/op.zig`'s `Op`), which is all a backend sees of it; `callback` and `user_data` stay beside it. An operation is `.{ .backend = .{ .kind = ... }, .callback = ... }` and its result `o.backend.result`. The backends take that half by its type where they took any operation (`anytype`), so what they read of an operation is checked against one declaration; what each backend keeps in an operation is a type of its own below that declaration (io_uring's and IOCP's request memory, the readiness backends' `Waiter`), and the casts that recovered an operation's type from a sink are gone.

## [0.6.1] - 2026-10-17

### Changed

- On Darwin a pipe or a socket in blocking mode is written up to the room kqueue counts for it (`EVFILT_WRITE`'s `data`), in one call, where each readiness moved at most 512 bytes (`PIPE_BUF`); a write that knows no room yet asks kqueue at once, and one that finds the room taken waits for the reader. parley's stdio `tools/list` of 100 tools went from 1.96 to 0.61 ms (M3). A terminal is still written 512 bytes at a time: its count is no room a write keeps within.
- A wake that a poll outside `run` took (making room in kqueue's changelist, or asking a write's room) makes the next poll return at once, where the wait could go on.

## [0.6.0] - 2026-10-17

### Breaking

- `kernel.overlapped`'s `start` takes a `kernel.Completion` (the `Event` and the APC context to pass the NT call) where it took the APC context alone, so the call can signal an event off a runtime.

### Added

- `kernel.overlapped` works on any `Io`: off a runtime the call signals an event of its own, waited on the calling thread, and a call that the timeout or a cancel ends but that completed first is handed back completed, with what it read.
- `kernel.Overlapped`: one NT overlapped call held across waits, on any `Io`: with an event of its own, a `wait` member (`.overlapped`) beside descriptors, objects and a `Wake`; or `signaling` a `Wake`'s event, so that any number of calls are one member, the `Wake`, and `ended` says which ended. Nothing is canceled at a wait's timeout; `cancel` asks the call to end, and `take` hands back what it ended with, the bytes of one that completed first included.
- `wait_max`, the most members one `waitAny` takes.
- `Wake.wait`: a wait on one `Wake`, which ends at its signal, the timeout or a cancel and has nothing to be unsupported.

### Changed

- A wait reports a `Process` once `waitpid` can reap it: on Darwin and the BSDs a kqueue posts `NOTE_EXIT` a moment before that, and the wait goes on for the `SIGCHLD` that follows (`ended` says the same).
- `Process.open` on a child with no descriptor to spare (`EMFILE`, `ENFILE`, `ENOMEM`) makes a watch that asks `waitid` between slices, as on a system with no descriptor for it; `SystemResources` is now only for a process that is not a child.
- A wait whose loop has no room for it waits on the `wait` lane, and a `poll` with no memory for one slice counts as a slice with nothing ready, where both answered `Unexpected`.

## [0.5.0] - 2026-10-17

### Breaking

- `Runtime` status's lane `threads` counts the threads the lane's executor has made; it repeated `running`, as a `u16`, and is a `u32`.

### Changed

- Startup is lazy: `start` no longer warms the lane workers (`2 × cap + 3` threads a lane, about 120 on a Mac at the defaults), and the task stacks are no longer each guarded at `init` (shuttle 0.3's pool). A lane grows before a call starts on it to two threads for each call it runs and three more, up to its cap, and keeps them, those not yet needed held apart from its executor's ready pool so sequential calls still reuse one warm thread; a stack is made usable when a task first takes it, and kept. A program on the default options: `init` 0.7 ms where it was 7, `start` 0.04 ms where it was 1.8, `stop` and `deinit` 0.1 ms where they were 5, 11 MiB resident where it was 16 (Apple M3 Max); `init` 0.8 ms where it was 18, `start` 0.5 where it was 11, `stop` and `deinit` 0.4 where they were 12, 6.4 MiB where it was 36 (aarch64 Linux VM). parley's stdio server starts in 3.6 ms where it took 17, and rests at 10.5 MiB where it took 16 (Mac). A cancel and a control call still never wait on a thread being made.
- A stack the system refuses to make usable mid-run (strict overcommit, the map count, the Windows commit limit) refuses the spawn with `ConcurrencyUnavailable` and is tried again by a later one; `async` runs the function inline, as std's does. A lane that cannot make a thread queues the call behind the calls it runs, or, running none, refuses it: a raw call returns `ConcurrencyUnavailable`, and a fixed signature waits and tries again, as it waits for admission.
- Pins shuttle 0.3.0, and preflight 0.8.2 and shakedown 0.4.11 for development.

## [0.4.7] - 2026-10-17

### Changed

- The futex wait hands its bucket guard's release to the scheduler through aegis's `Guard.handOff()`, a transfer declared where it happens, and A003 (an owner's cleanup) gates in reactor's lint: glint 0.2.13 follows the lanes' launch guard and the spare threads' wait through their loops, where 0.2.12 left them undecided.
- Pins aegis 0.1.12.

## [0.4.6] - 2026-10-17

### Fixed

- A batch await that ends in an error (`Canceled`, `ConcurrencyUnavailable`) takes every operation the kernel still holds back to `submitted` before it returns, as a timeout already did. std's `operateTimeout` drops its batch with its frame on any error, so a canceled timed read stayed in the kernel and its completion later wrote into storage that was gone (`access of union field 'pending' while field 'unused' is active` in `ops/batch.zig`, on every canceled HTTP/2 request of uplink's client on macOS).

## [0.4.5] - 2026-10-15

### Changed

- `kernel.overlapped` keeps no copy of `context`: the NT call's start reads the parameter itself, through its address, for as long as the call runs.
- The aegis rules A001 (access without a live capability) and A002 (a duplicated owner) gate in reactor's lint, on preflight 0.6.2's glint, which decides the receivers inside reactor's generics. A003 stays reported: the futex wait hands its bucket guard to the park, which releases it once the task is parked, a transfer through an erased context that glint does not follow.

## [0.4.4] - 2026-10-14

### Fixed

- A task that moved to another thread at a switch kept the seat of the thread it left in optimized builds on aarch64: LLVM put the thread-local's address, computed in the caller, where `seatNow`'s result was used and merged it across the switch, so lane calls crashed in the switch and a task queued behind the root was never offered to an idle processor. The address passes through an assembly statement the compiler cannot see through. x86_64 reads it through %fs, a load the switch's memory clobber orders, and was not affected.

### Changed

- A task's code must not keep a thread-local's address across an `Io` call, which may move it to another thread (README): std's `Thread.getCurrentId` read before and after such a call is one such address, and the offer test now reads it through a call of its own.

## [0.4.3] - 2026-10-14

### Fixed

- On Windows a task's file call (an open, a stat, a rename, anything but reading or writing an open file) runs on the `general` lane's thread, where it ran std's code on the task's stack: std makes each path an NT path in buffers of 32 Ki UTF-16 units, and its frames outgrow a task's 1 MiB stack (an open by path takes 1.3 MiB in a Debug build, a rename 512 KiB in ReleaseSafe). uplink's file server overflowed its handler's stack on Windows.

## [0.4.2] - 2026-10-14

### Changed

- Pins aegis 0.1.6, shuttle 0.2.1.

## [0.4.1] - 2026-10-14

### Changed

- A group counts its members with one atomic add each way instead of linking each into a list under the group's lock, so a spawning task and members finishing on other processors no longer contend: a 10,000-member group with workers costs 18% less per task on macOS (536 → 440 ns, interleaved medians on a loaded M3 Max; 0.2.3 451) and 14% less on Linux io_uring (620 → 534 ns; epoll 646 → 501), level with no workers. A member is listed for the group's cancel only once it enters a cancelable wait; one that has not takes the cancel at its next cancelation point.

## [0.4.0] - 2026-10-13

### Breaking

- `blockingHook` and `BlockingHook` are gone; `syncLane(io, context, function, argument)` takes their place with the contract of airlock's `Blocking.run`, so `.blocking = .{ .run = reactor.syncLane }` runs airlock's device flushes on the `sync` lane. Its signature is fixed, so it waits for a lane slot as a `std.Io` slot does and never refuses; it returns `Canceled` only when the call never started, and a call that started finishes and succeeds.

### Changed

- A stall's log line and `Runtime.dump`'s stack depths are written in aegis's text forms (`held processor 0 for 13ms164us`, `parked_stack=48KiB`), which `parse` reads back. Pins aegis 0.1.5.
- airlock is a development dependency: a test runs its file and directory syncs through `syncLane` from a task and from the root, each on the `sync` lane.

### Fixed

- A task of one runtime that called another runtime's lanes (a std file call through the other's `Io`, `blocking`, `wait` in slices) was woken on the other runtime's scheduler: it went on there, a processor of a runtime it does not belong to. It is woken by its own.

## [0.3.1] - 2026-10-13

### Added

- A task that runs its own code past `handoff_after` (a computing loop) loses its processor to a spare thread, as a blocking call does, when tasks wait there or its loop has operations in flight, so they go on; the task rejoins a processor at its next call into the runtime, and the root takes the home processor back. Under `stealing` and `per_core` alike, on epoll, kqueue and IOCP with workers. No signals: the task itself is never interrupted. `Stats.handoffs` counts both kinds.

### Changed

- Every `std.Io` slot and extension call takes the calling thread's processor back from lending on the way in and lends it on the way out, where the monitor hands processors on: about 4 ns a call on an M3 under kqueue (a wake between two tasks 32 → 40 ns, a `concurrent` and `await` of an empty task 72 → 85 ns), 3 to 6 ns on Linux under epoll. In a process where no runtime lends (io_uring, no workers, no monitor) a call pays one load of a process-wide count and its bracket: on Linux under io_uring a wake 35 → 36 ns, a `concurrent` and `await` 64 → 70 ns.
- Handoff applies under `per_core` too: a task whose processor went to a spare comes back to that processor. A processor is handed on only when it has work only its owner can do.
- Runs on shuttle 0.2, whose context is what a switch saves and no more: a task's record keeps its stack's number and no copy of the stack, 192 bytes where it was 256 on aarch64 (shuttle's context 40 bytes, from 112). Pins shuttle 0.2.0 and, for development, shakedown 0.4.1.
- `spares` defaults to one per processor, so every processor can go to a spare while the thread that lent it still runs its task (was workers / 2).
- The release tier runs the hardened profile: the suite with safety on, a bounded fuzz campaign over the scheduler's properties, and the suite under ThreadSanitizer, through a new `unit` step that runs the suite alone.

### Fixed

- A lane call that ended looked at the queued call it had just started on the lane's executor, to see whether the executor refused it; started, that call could have ended and its frame been reused, and a stale "refused" passed its slot on twice, so the lane's count of running calls wrapped (an integer overflow under the hardened profile's ThreadSanitizer run). The lane now hands back only a call the executor refused, which nothing else touches.
- A group's last member touched the group after leaving its `token` null, which std's `Group.await` and `cancel` read without the runtime as a group that holds nothing: an owner that saw it null and reused the group at once (a `var group: Io.Group = .init` in a loop) or freed it raced the member's unlock. ThreadSanitizer found it; 0.2.3 had it too. The last member now marks the token ended, its last touch of the group, and only the runtime's await or cancel leaves it null; the group's lock lives in the token beside the first member.
- A group whose token reads null has every member's stack back. Through std's shortcut for an empty group, an await could return while a member was still giving its stack back, so a program that took the stacks again at once could be refused with `ConcurrencyUnavailable`; the token now goes null only after the runtime's await has waited for the stacks.

## [0.3.0] - 2026-10-13

### Breaking

- reactor depends on [shuttle](https://github.com/pedronaugusto/shuttle) at run time: a task is a shuttle context on a stack from shuttle's pool, and switches to its scheduler through shuttle's handoff. A project that depends on reactor fetches shuttle with it.

### Changed

- A task's switch is inline, where it was a call: a call and its return, to and from different contexts, cost the return predictor a miss each way. On an M3, a wake between two tasks takes 34 ns where it took 69, and a `concurrent` and `await` of an empty task 72 ns where it took 102 (Linux on the same machine: 36 and 66 ns, from 71 and 93). A group of 10,000 members costs more each, 211 ns where it took 177 (293 from 230 on Linux): more of each task's record and stack is touched where 10,000 are live.
- The stacks are shuttle's pool, each with its own guard below it; the context switch, the first frame, the Windows stack bounds and the ThreadSanitizer annotations are shuttle's. The default class stays kept for the tasks that ask no size (`Pool.takeExactly`), and a stack's number for the records and trims is `Pool.number`.
- Pins preflight 0.4.3 and aegis 0.1.3.

### Fixed

- The test that a scheduler property's failure shrinks and replays runs its property on seeded cases alone (`.fuzz = false`): built for the fuzzer, it ran the fuzzer's inputs instead and failed.

## [0.2.3] - 2026-10-12

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.2.2] - 2026-10-12

### Changed

- Pins aegis 0.1.1, preflight 0.3.4 and shakedown 0.2.6.

## [0.2.1] - 2026-10-12

### Fixed

- A context switch on x86_64 keeps what the code that switched holds in vector registers. The switch declared them clobbered only by their AVX-512 names, `zmm`, which the compiler does not take on a CPU without AVX-512, so it left `xmm6` to `xmm15`, which Windows has a callee keep, to whichever context ran next: values a task held in them across a switch came back overwritten, a slice's pointer among them, in optimized builds on Windows. The switch declares them as `xmm` and `ymm` too.

## [0.2.0] - 2026-10-12

### Breaking

- reactor is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, example and benchmarks are the development build's (`bay test`, `bay bench`). What a project that depends on reactor builds is unchanged: the `reactor` module and its library.
- Byte counts in the options are aegis `units.Bytes`: `Runtime.Options.stack_size`, `zero_copy_min` (here and in `Loop.Options`), each `stack_classes` entry's `size`, `TaskOptions.stack_size`, an owned lane's `scratch_bytes` and `net.Receiver.Pool.Options.buffer_len`. Write `.stack_size = .fromRaw(256 << 10)`.
- reactor depends on aegis, which depends on std alone. A project that builds the `reactor` module fetches it too.
- `Runtime.start` creates the scheduler workers and prepares the owned offload lanes; fixed-signature `std.Io` operations require a successful start, checked in safe builds. A failed start must be deinitialized.
- An injected offload executor declares exclusive capacity with its `Io`: `.{ .injected = .{ .io = host_io, .capacity = n } }`. Admission reserves execution and cancellation together and keeps the reservation until both have retired.
- `blocking` adds `Canceled` and `ConcurrencyUnavailable` to every function result, void included, and `blockingHook.call` returns that error union. A refused call never runs inline.

### Added

- `Waitable.priority`: a descriptor's `POLLPRI` condition, such as urgent data on a stream socket or a change to a `cgroup.events` file. A task waits for it on the loop under io_uring and epoll, and on the `wait` lane under kqueue; Darwin's `poll` cannot report it and Windows has no such event, so a wait there is `Unsupported`.
- `Process.ended`: whether the process has ended, asked without waiting or reaping.
- `net.Deadlines.tighten`: deadlines shorter than the shortest `init` was told of shorten the watching task's tick at once, even while it waits out a longer one. `net.literal` and `net.max_addresses`: a host that is an address, and the most addresses `net.resolve` keeps.
- `concurrentWith(io, .{ .stack_size, .priority }, f, args)` over init-reserved stack classes (`Options.stack_classes`) and a `latency` priority; latency work gets up to eight turns before queued normal work, on the scheduler and on the lanes.
- Sparse registered buffer pools for fixed file reads and writes, io_uring SEND_ZC above `zero_copy_min`, and an explicit `sqpoll`; all off by default.
- Native Linux OPENAT, STATX and WAITID, a kernel-linked deadline for `connect`, ring-message wakes between a runtime's processors, and BSD process-watch waits.
- `stats().parked_high_water`, the deepest park of any task live or ended, and `measure_stacks` with `stats().stack_high_water`.
- Shrinkable test-driver choices, submission fault injection, native lifetime regressions and portable guard-page death tests.
- `Runtime`: a complete `std.Io` on io_uring, with stackful tasks, work stealing or `per_core`, a home thread the root never leaves, a zero-thread profile driven by `run`, and four lanes (`sync`, `lookup`, `wait`, `general`) of owned `Io.Threaded` for calls that can block.
- `Loop`: one thread's completion engine with a timing wheel, completions by callback or `reap`, and `run(.nowait/.once/.within/.until)`.
- epoll and kqueue backends: calls made at once and on readiness, descriptors registered once, `real` and `boot` timers on kernel timers; `.auto` falls back to epoll where io_uring is unavailable. `Loop.start` takes an operation's result at once when it needs no wait; `Loop.closing` announces a close made elsewhere.
- The monitor (`Options.monitor`, `spares`, `handoff_after`, `report_after`): a worker stuck in a blocking file call hands its processor to a spare thread; stalls are counted in `stats`.
- IOCP backend (Windows): socket calls as AFD's own requests through a completion port, the port skipped for calls that complete at once; pipes and device control overlapped; child waits and `real` timers through wait completion packets; sleeps on a high-resolution waitable timer; `Loop.Options.port` and `Loop.complete` to share a host's port.
- Tasks on Windows: a switch that keeps the thread information block's stack bounds, and stacks that grow by guard page.
- `wait`, `waitAny`, `Wake`, `Process`, `Job`, `blocking`, `Signals` and `net` (`connect`, `resolve`, `abort`, `Deadlines`, `Receiver`) over any `Io`, native on a runtime, and `fallbacks()`.
- Bounded detached libc lookups, an evented DNS stub with EDNS0, truncation retries, CNAME resolution and destination ordering, and overlapped Windows lookups.
- Local address and interface selection in `net.connect`.
- Bounded io_uring accept-ahead queues, sparse registered regular files, and pooled multishot receives where supported.
- Native request escapes through `kernel.submit` and `kernel.overlapped`, and `blockingHook` for raw library flush calls.
- Atomic task summaries in `dump`, a worker crash summary, and ThreadSanitizer fiber annotations.
- Bounded Windows Job notification storage on runtime completion ports; detach removes the association.
- On Linux a runtime's `childWait` waits on the child's pidfd in the task's own loop.
- `Wake.handle` and `Wake.clear`: the kernel object a signal sets, and the way to clear it, for a program with a wait loop of its own. lookout hands the same descriptor to its own callers.
- `Signals.wake`: the wake a listener's deliveries set, to wait on beside other members of a `waitAny` set. When it reports, `next` with a zero timeout takes what was delivered. A program that waits on its input and on its resize signal together no longer needs a handler and a pipe of its own.

### Changed

- On Darwin a runtime started without `workers` starts a quarter of the logical CPUs (at least one) instead of all but one. Loopback traffic between tasks cost the kernel more per message the more threads were in it: 64-byte round trips on 32 connections reached 225k a second on 4 workers of 16 CPUs and 155k on 15, which is what `Io.Threaded` does on its own threads (149k); uplink's 16 tasks through one client 198k on 4 workers, 133k on 15 and 186k on `Io.Threaded`. A task set that is all arithmetic still scales to every CPU (4096 tasks of 50 us: 72k a second on 4 workers, 165k on 15): such a host sets `workers`. Elsewhere the default is as before.
- On io_uring a socket write of one piece tried at once is a `send` rather than a `sendmsg`: 32-connection round trips +6%, one connection +2% (lima VM).
- On Darwin a look at descriptors that waits for nothing (the first and last look of a `wait` off a runtime, a blocking pipe's readiness on kqueue) asks `select` instead of `poll`, which waits off the CPU for ~6 us when nothing is ready even with no timeout (`select` answers in ~0.2 us). A `poll` remains for priority interests, descriptors past 1023 and one that is not open. lookout's wake on a runtime (kqueue) went from 37 us to ~20; the kernel's own floor for that wake is ~11 us.
- On kqueue a `wait` registers its descriptor anew instead of asking `poll(2)` whether it is ready first: re-registering has the kernel report a ready descriptor at the next wait, at no call of its own, where Darwin's `poll` waits off the CPU for ~8 us even with no timeout. Two tasks handing a turn through pipes or `Wake`s went from 17 us a round to 1.7 on macOS; pooled receives (`net.Receiver`) from 57k to 119k round trips a second.
- `wait` and `waitAny` on an `Io` that is not a runtime (`Io.Threaded`) wait through that `Io`'s concurrent batch, one `poll` it can interrupt for a cancel, instead of in 5 ms slices: a wait blocked for 2 s woke ~340 times and now wakes once. Slices remain for members that are not descriptors (priority events, a process with no watch descriptor, Windows objects) and for an `Io` without concurrent batches.
- A processor whose queue holds one task no longer keeps it from an idle processor when tasks that cannot leave (the root, a task holding a deadline) also wait there. A root writing to a task that read ran with it on one thread, turn about: 1 GiB over loopback in 64 KiB writes went from 7.6 to 9.0 GiB/s on io_uring (lima VM, three workers; `Io.Threaded` 10.9) and from 6.6 to 7.5 on kqueue.
- On io_uring a socket write is tried as a call first, as the readiness backends do, and goes to the ring only when the send buffer is full (not under SQPOLL, nor where a zero-copy send applies). 64 MiB between two tasks over loopback: 6.0 ms, now 5.0 ms (`Io.Threaded` 4.8 ms).
- A processor between tasks with one task to run next no longer wakes an idle one for it: the processor woken could only take that task away. On io_uring one connection's 64-byte round trips went from 184k to 262k a second, reads under deadlines from 193k to 250k, pooled receives from 172k to 247k (lima VM, seven workers).
- Time, identity and lock state use aegis types: the loop's timeline is `clock.Awake`, `Tick` and `Span`; a stack's number and its place in a size class are distinct; every lock sits beside the data it guards (`BlockingGuarded`, and `Guarded` for futex buckets); lane admission holds its executor capacity as a `Budget` reservation. A timer armed on the awake clock reads the clock once less.
- A task in the LIFO slot no longer wakes an idle processor: it cannot be stolen. Only a task displaced into the queue does.
- Only `connect` links a kernel timeout on io_uring; other deadlines arm the wheel and cancel, which costs nothing when the operation finishes first.
- Everything several threads write (queues' heads, tails and slots, a processor's inboxes and flags, the scheduler's counters) sits on cache lines of its own.
- Lane executor rejection no longer runs blocking work on the submitting scheduler worker; disabled lanes refuse rather than queue forever.
- A task that parked deep and is parked shallower keeps its pages until it has been parked for a full second, then its loop gives them back; one init-reserved timer per loop serves the candidates.
- SQ/CQ pressure releases kernel ownership while keeping user callbacks and batch list mutations queued for `run`; SQPOLL file close waits for published file references before unregistering.
- Native engines keep stable owned storage allocated at loop initialization.
- Linux interface binding uses the interface index directly.
- Buffer-pool registration follows the ring owner as soon as runtime startup begins, avoiding a race with worker adoption.
- Native receiver completions count as loop progress, so a waiting processor runs the task they woke before sleeping again.
- `Loop.reap` releases an operation for reuse; wheel timers and kernel requests share their internal storage, reducing operation size and timer cancellation cost.
- Processors publish idleness before checking remote work, so lane completions cannot miss their wake; global completions also wake an embedded host and make `Runtime.nextTimeout` return zero.
- Accept-ahead requests keep at most eight accepted or pending sockets per listener; burst connections stay in the kernel backlog. `Loop.UringFeatures.accept_ahead` controls this optimization.
- DNS and Receiver keep their deadlines over `Io` implementations without concurrent network batches; canceled fallback operations drain before returning their borrowed buffers.
- Pins aegis 0.1.0.

### Fixed

- On io_uring a stream read fills every buffer it is given, as on the other backends and `Io.Threaded`: a socket read with more than one buffer is a `recvmsg` and a file read a `readv`. It used to read the first buffer alone, so a stream reader asked for a slice smaller than its own buffer read a slice at a time (64 MiB through 4 KiB slices: 16.4 ms, now 5.2 ms; `Io.Threaded` 4.6 ms, in the lima VM).
- On Darwin a stream write larger than the room in the send buffer no longer holds the loop's thread until the peer has read. Darwin's `send` ignores `MSG_DONTWAIT` on a socket in blocking mode (its receives honor it), so a task writing 64 MiB blocked its thread, and with the reader on that thread's own queue (`workers = 0`, or a reader left in the LIFO slot) the program never finished. A readiness backend there puts a socket in non-blocking mode before its first write, and a socket reactor connects stays in it, as an accepted one already was.
- A wait on a descriptor that is not open is ready, as `poll` says for a closed one, on every backend and under `Io.Threaded`; a number below zero used to panic the kqueue backend, fail the epoll backend with `Unexpected`, complete io_uring's with `Unexpected` and never end a thread's wait. The operation that follows reports the error. The kqueue and epoll pollers answer `Unpollable` to a number no descriptor has.
- On Darwin a `Process` opened for a child that is ending, which `kqueue` refuses for up to a few milliseconds while `waitid` still says it runs, watches `SIGCHLD` on a kqueue and asks again at each, instead of asking every 5 ms.
- A cancel sent from another thread to a task parked on a different processor no longer names a task that has ended: the request now lives in the wait's own record, and the task does not leave the wait until the processor has served it. Before, a task whose operation completed as its cancel was queued could be released first, and the processor read the released record (a crash in safe builds, a lost or misdirected cancel otherwise).
- A deadline past the end of the awake timeline (584 years) armed on the loop no longer panics in safe builds or wraps in fast ones; it saturates, and the wait never ends. A `Loop.nextTimeout` or kernel wait to it is long, not negative.
- A task count within 63 of 2^32 no longer wraps the slab count, a stack size past the address space or a stride that does not fit is refused with `SystemResources` instead of overflowing, and a worker count of 65,535 no longer wraps the processor count; `Runtime.init` returns `SystemResources`.
- Raw offloads and blocking hooks called from outside reactor tasks honor lane refusal and run accepted work on the lane; foreign-runtime callers resume on their own scheduler.
- Failed IP and Unix connects invalidate cached readiness before closing an unpublished socket.
- Readiness backends retain terminal read events through final bytes and EOF instead of parking after a short final read.
- Child wait and kill close their POSIX pipes through the runtime, invalidating cached readiness registrations before descriptor reuse.
- A group's `await` returns only after every member has given its stack back, without members holding the group's lock for the release.
- Foreign spawning and wakes retain the destination scheduler; ring messages never cross runtimes.
- A ring-message wake is submitted at once, so a task that spawns in a loop or computes cannot leave a sleeping worker asleep with work queued for it.
- On IOCP a worker's operation on a socket the root used first no longer waits for the root to come back to the runtime. A handle's completions arrive on one port for its life, and the home loop's port is served only while the root waits in the runtime: a thread reading a socket the root had accepted, while the root joined that thread, waited forever. With workers, the home loop binds its handles, and attaches jobs, to the first worker's port, which passes the root's own entries on.
- On Windows a UDP connect through a runtime succeeds. It set ephemeral port reuse on every socket, as std does, and AFD refuses that option on a datagram endpoint, so every UDP connect failed with `Unexpected`; it is set on stream sockets only.

[Unreleased]: https://github.com/pedronaugusto/reactor/commits/main
