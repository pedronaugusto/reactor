# reactor design

reactor implements Zig's blocking-shaped `std.Io` on completion engines with
stackful tasks. A host may use the single-threaded `Loop`, the `Runtime` that
implements `std.Io`, or the any-Io extensions. Production code depends on std,
[aegis](https://github.com/pedronaugusto/aegis), for its safety types, and
[shuttle](https://github.com/pedronaugusto/shuttle), whose contexts, stacks and
handoff a task runs on.

## Layers and state owners

The production graph is enforced by [ci/layers.zig](../ci/layers.zig), lowest
first: the seam a test's `Io` answers raw calls through; system calls; time
and lanes; backends; loop; scheduler; operations; runtime; extensions; root
facade. Test sources belong to no production layer. Each backend imports the
common interface, never another backend. The fake backend and virtual clock
are test support.

| State | Owner | Lifetime and thread rule |
| --- | --- | --- |
| Backend, descriptor registrations, wheel and heaps | Loop | One submitting processor; teardown drains kernel ownership. |
| Run queues, LIFO slot and current task | Processor | Exactly one thread owns it; lending and handoff order owner and monitor (below). |
| Inboxes and wake flags | Processor, written by any thread | On cache lines of their own, away from what the owner switches tasks with. |
| Task stack, saved context and cancel hook | Task | Stack remains until its result and asynchronous owners are gone. |
| Free stacks and size classes | Scheduler stack pools | Reserved at init; tagged atomic free lists prevent ABA. |
| Global inbox, idle and searching counts, steals | Scheduler | Written by many threads on cache lines of their own; the read-mostly fields stay off them. |
| Lane queues, launch workers, admission counts and executor capacity | Lanes | One guard each; queued jobs live in waiting task frames; executor relinquishes groups before return. |
| An `Io.Batch`'s lists | The task that awaits it | Changed by that task alone, in std's `Batch` or in a call on its processor; a processor writes only an ended operation's own entry (below). |
| Futex waiters | Operations | One spin guard per bucket; hooks cannot outlive their frames. |
| Receive memory and registered buffers | Receiver pool | Unregister on every owning ring before releasing memory. |
| A receiver's lent buffer | Receiver | At most one, from `next` to `release`. The kernel request is `next`'s frame's, over before it returns; a buffer ring's publication has a guard. |
| Resolver requests | Lookup | Bounded capacity includes detached requests until completion. |

The root task stays on the home thread. io_uring's submitter remains its loop
owner. Handoff is available only on readiness/IOCP processors whose kernel
queues can be driven by another thread. Foreign runtime tasks cannot enter a
local queue; ring messages are confined to the processors of one runtime. A
task may call another runtime's `Io`: its operations and timers are its own
processor's, and a wait keeps the scheduler of the processor it parks on, which
wakes it, never the called runtime's.

## Lending and handoff

There a worker lends its processor whenever its task leaves the runtime: for
the task's own code, from each return out of a call to the next call in, and
for a blocking call. A thread says where it is in its seat's stage, written
by it alone; the monitor says what it did with the processor in the
processor's lease. On the way in a thread stores its stage and then reads
the lease; the monitor claims the lease and then reads the stage; all four
sequentially consistent, so of the two at least one sees the other: the
monitor backs off, or the thread waits until the monitor's look is over.
The way in and out costs two stores and a load, no read-modify-write. Every
runtime's slots take the calling thread's processor back on the way in,
whichever runtime lent it (a task of one runtime may call another's); in a
process where no runtime lends, that is one load of a process-wide count.

The monitor reads a processor's lease word before its owner, and the owner
is stored before the word when a thread takes the processor over, so a
claim made on the word read fails once the processor changed hands. A
lending that lasts `handoff_after`, seen in two samples, hands the
processor to a spare thread when it has work only its owner can do: tasks
queued there, operations and timers in its loop, the home thread asking for
it. A thread giving the home processor back waits out a look of the
monitor's, as one coming back in does. A spare holding the home processor
keeps a ready root aside until the home thread asks, so the processor is
never left with no thread while the home thread runs a task of its own.
A look that finds nothing to hand on raises the processor's `unhanded` flag
before it looks, and the monitor then backs off to 10 ms: whoever queues
something there, or asks for the home processor, reads the flag after its
own write and wakes the monitor. So does the owner, on its way back to its
task's own code with work left in the processor: one load of the flag there,
and one wake for each time the monitor backed off.
The monitor stops before any processor's thread may end: it reads their
seats. A thread that lost its
processor keeps running its task's own code, the processor's record of it
another thread's by then, so a task finds its way back through its thread's
seat: at its next call it leaves the thread, which waits as a spare, and
goes where a woken task goes (its own processor under `per_core` or when
pinned, else the global queue); the root waits for the home processor to be
given back. Cancellation of a long loop stays cooperative: a task that never
calls in is never stopped.

The loop of a processor handed on delivers completions while the task that
started their operations runs on, elsewhere. So a completion changes nothing
the task's own code reads, only what a call into the runtime reads, once the
task is on its processor again. An `Io.Batch` is where the two meet: std's
`next` and `add` change its lists without calling in. The lists are the task's
alone, on every backend. A processor leaves an operation's outcome in the
operation's own entry, which stays pending, and links it from the one word a
batch keeps for its implementation; the task's next await or cancel moves it
to the completed list, in the order the kernel gave the operations back.

## Scheduling

A task is found in this order: the LIFO slot (at most three times in a row),
the pinned and local queues, the global queue, the inbox, then half of another
processor's queue. Latency tasks (`reactor.concurrent`) run up to eight at a time
before queued normal work; a processor that has seen none takes the plain
path and never looks at priorities.

A task of the home thread (`TaskOptions.home_thread`) runs as the root does:
in the home processor's pinned queue, which nobody steals from, and never on a
spare that holds that processor while the home thread computes. The spare sets
it aside, and gives it back with the processor when the home thread asks.

A task in the LIFO slot cannot be stolen, so spawning or waking one does not
wake an idle processor; only a task displaced into the queue does. A wake
sent to a sleeping processor reaches it at once: on io_uring as a ring
message submitted immediately (a source that never returns to its loop would
otherwise leave the target asleep with work waiting), elsewhere as the
backend's own wake.

A hand-over from a thread that holds none of the scheduler's processors is
counted from before its push to its last look at the scheduler (`Visit`). What
it pushes may be the last thing the runtime's end waits for: the task runs and
ends on another thread while the pusher still has a processor to wake. The
runtime joins its own threads before it frees anything, but it cannot join a
stranger, or another runtime's processor, so its end waits until no visit is
under way. The scheduler's own processors are not counted, and pay nothing.

A burst of ready tasks wakes one processor, not one each. A wake for work
claims the sleeper it goes to and counts it as looking until it is out of its
kernel, and while any processor is looking a push wakes no other. The one that
looks passes the wake on: when it finds work and more is left than the task it
runs next, it wakes another idle processor, which does the same. A processor
about to wait looks at the other queues once more after it has said it is idle,
for a task pushed while it still counted as looking.

A push and the look for an idle processor after it are ordered. A push stores
its queue's tail with release alone; on x86 that store may still sit in the
core's store buffer while the pusher reads the idle count, and a processor
that counts itself idle at that moment takes its last look, sees nothing, and
waits beside a queued task until the pusher is free or another wake comes. So
the tail is stored once more, sequentially consistent, after the last push
and before the counts are read (`RunQueue.publish`): the pusher sees the
other counted, or the other sees the task. It is a locked instruction on x86,
on a line the pusher owns, paid once for a batch: the completions of one
kernel poll, and what the inboxes held, look for an idle processor once,
after the last. A spawn whose task takes a free LIFO slot, a processor whose
one queued task is the next it runs, and a runtime of one processor pay
nothing. aarch64 already keeps a push's release store before the read of the
count (`stlr`, then `ldar`), and pays one more load and store a batch. Tokio
orders the two with a read-modify-write of the state its workers share
(`notify_should_wakeup` in its `idle.rs`).

`scheduler/wake_model_test.zig` visits every state the two sides reach under
x86's memory model, for one or two batches of one or two tasks: with the
ordered store last none is missed; without it, or with it before the last
task, one can be. The model is written after the scheduler and does not run
it. It has one processor pushing and one going idle, which takes one task at
a time, and leaves out the wake passed on, a steal of several tasks, a third
processor, the global queue and the inboxes.

Everything several threads write sits on lines of its own: the queues' heads,
tails and slots, a processor's inboxes and flags, the scheduler's counters.
On a two-thread runtime, a thief reading a queue that shared a line with a
field its owner wrote at every switch cost a spawn-and-await about 8%.

## Completion, cancellation and acquisition

Completion wins a cancellation race: completed bytes, sockets and process
results are preserved; a pending cancel is acknowledged at the next eligible
point. A cancel from another thread reaches the processor holding the wait as a
message in the wait's own record, in the waiting task's frame; the task does
not leave the wait until the processor has served the message, so a message
never names a record that has been released. A cancel of a task that awaits a
future or a group goes on to the future or the members, and the await still
lasts until they end; an await of a future cannot report it, so a cancel the
future did not acknowledge stays due for the awaiting task.

A cancel runs a wait's hook once, and the hook is published before what it acts
on is in place: a futex waiter is linked, and a blocking call handed to its
lane, only after it. So a cancel may come first and find nothing to end. It
then leaves its mark on the wait's record, under the lock that linking or
handing over takes, and the wait reads the mark under that lock before it goes
on: whichever comes first, one of the two sees the other. A wait that did not
look again would park for good, with its one cancel spent.
`src/lost_cancel_test.zig` lands the cancel between the two in every run.

Timeouts cancel and drain every operation before returning storage to
the caller. SEND_ZC retains both primary and notification ownership, including
notification-first delivery and the ordinary-send retry. Registered files and
buffers are detached only after the kernel has relinquished their references.
A ring holds as fixed files only the files the runtime opened and has not
closed (`Kept`): a slot is the file it was made with, and only the runtime
sees both ends of its own files' lives. A descriptor opened or closed outside
the `Io` is used by its number, so a slot never outlives its descriptor and
serves a later file of that number (reactor 0.8.6; airlock's raw close of its
temps made a later write land in an earlier file). A bare `Loop` holds those
its caller records in `Options.kept`. A file gets its slot at its eighth
operation on a ring: a slot is three system calls, which a file written once
and closed never earns back.
A `Receiver`'s receive on io_uring is one request at a time, its buffer
picked by the kernel once the bytes are there, and not multishot: that fills
buffers whether or not a reader is there to take them, and the pool is every
receiver's. Between two calls a receiver has nothing in the kernel, so it may
be moved, and bytes nobody has asked for wait in the socket, whose window
holds the peer back.
A deadline is the wheel's timer and a cancel of the operation, except for
`connect` on io_uring, which links a kernel timeout: for every other operation
a linked timeout is two more entries and a kernel timer to save a cancel that
most operations never need.

Sockets are called with `MSG_DONTWAIT`, and every socket keeps the mode it was
opened in, except on Darwin and the BSDs. A send or a receive made there under
that flag while another thread is in a call on the same socket, a shutdown too,
answers `EAGAIN` with room, bytes or the end there, which no event follows; and
Darwin's send waits for room under it. So the backend puts a socket in non-blocking mode before it first calls it, and
passes no flag (`socket.called_by_mode`).

A pipe or a terminal opened in blocking mode has no such flag, and one readiness
event wakes the loop of every processor with a read on it. On Linux the read
itself is told not to wait (`RWF_NOWAIT`); where the system or the file has no
such read, the process's loops take turns at the descriptor to look and read.
What stays open there is a reader the loops cannot see, another process on the
same pipe: it may take the bytes between the look and the read, which then
holds its loop until more come. A program that shares a pipe so opens it in
non-blocking mode.

Readiness records retain terminal read edges through the final bytes and EOF.
A short call says a socket is not ready only where nothing else cuts a call
short: a write that sent less than its call handed over, and, where the poller
counts no bytes, a TCP read with no control data asked, on a socket that has
had no urgent data. Any other descriptor is called until `EAGAIN`.
A close epoch invalidates that hint along with cached readiness and stream
kind before a descriptor number is reused. Each number has an epoch of its
own, as a loop that finds one moved ends what waited on the number: a shared
one would end a healthy connection's waits for another's close. The epochs of
the numbers under 65,536 are in the program's memory; a process that goes past
them takes the next 65,536 from the system as a loop first registers one, and
a registration it refuses fails with `SystemResources`.

A descriptor only waited on is its holder's, who may close it with no word to
the loop. A wait registers its descriptor each time, and a record keeps apart
the ways waits alone had it registered: the first operation of another kind
trusts neither those nor what was learned of the number, and registers the
descriptor for itself. From there on it is one the loop closes.

Any processor's loop may come to hold every task's operation, under `per_core`
or with no processor idle to take some, so each takes what the whole runtime can
have in flight: an operation and its deadline for each of `max_tasks`. Its
tables are written, and backed by memory, only as far as they are used; a ring's
queues, which the kernel sets memory aside for, are sized for a processor's
share, and completions past them wait in the kernel. A loop's wheel has room for
every timer. A `real` or `boot` timer is the kernel's, and one it has no room
for is kept on the wheel instead: a deadline is never early, nor lost, and a
sleep reads its own clock again before it ends.

A group's `await` returns only once every member has given its stack back.
Members count themselves in before they leave the group and out after the
release, so the awaiter waits for the stacks outside the group's lock. std
reads the group's `token` without the runtime, and `Group.await` and `cancel`
return at once when it is null, after which the owner may reuse or free the
group. So the token holds a `held` bit from the first member on, beside the
member count, the lock bit and the cancel bit, and only the runtime's own
await or cancel clears it, after that wait. A member is counted in and out
with one atomic add each, without the lock and without touching another
member's record: a spawner and the members finishing on other processors
share no critical section (a 10k-member group with workers took 25% longer
when every member linked itself into a list under the lock). The lock guards
the group's `state` alone: the list of members a cancel must reach, those
that have entered a cancelable wait, each listed at its first; a member not
listed takes the group's cancel at its next cancelation point, and one
started after it is born canceled. While the group is awaited, `state` holds
the awaiter, which holds the list for it.

Initialization unwinds each acquisition with `errdefer`. Tables, stacks and
lane closure/scratch slots are reserved there. The caller must finish or
cancel its tasks before runtime teardown. Test-only allocation failures use
shakedown NoResize; tests poison released storage and force refused and delayed
completions. Native guards, cancellation and races need native evidence in
addition to cross compilation.

## Defaults and explicit costs

Task stacks reserve 1 MiB by default, 2 MiB on Windows, and have individual guards. Reservation
is address space; touching pages incurs resident cost. Every class is reserved
at init, in one no-access mapping (shuttle's pool), and an explicit request
takes the smallest fitting available class. A stack is made usable, committed
as touched and guarded, the first time a task takes it, and kept so for reuse;
should the system refuse that mid-run (strict overcommit, the map count, the
Windows commit limit), the spawn returns `ConcurrencyUnavailable`, std's name
for resource exhaustion, and `async` runs the function inline as std's does. `stats().parked_high_water` is the deepest park of any task, live or
ended; diagnostic painting (`measure_stacks`) adds the overall touched depth
and disables trimming. The default size changes only with suite measurements of both.

On Windows the default is what a stack trace of std's needs. std prints one on
the stack of whoever asks for it, through a debug `Io` that only the program's
root can replace, and there it opens the debug information and each source file
by path in buffers of 32 Ki UTF-16 units, several to a call. Measured on
Windows x86_64 with Zig 0.17.1, from the base of a fresh stack to the lowest
word written after a trace, on a thread of 64 MiB and on tasks of 1 to 16 MiB:
1,367 to 1,455 KiB in a Debug build, 881 to 882 KiB in ReleaseSafe, the first
trace and the second alike. A task of 1 MiB overflowed in Debug, at the first
`error.Unexpected`; in ReleaseSafe it held a trace begun less than 142 KiB
deep. The size is one for every build mode, and the home thread's scheduler,
which names the completions it reads, has the same. A stack given a smaller
size, by `stack_size` or by a class, keeps the old price.

The larger default costs address space and nothing else. On Windows a runtime
of 16,384 tasks commits the same with stacks of 64 KiB, 1 MiB and 2 MiB: 13.3
MiB without workers and lanes, 50 MiB with the defaults, in both build modes,
and `init` takes no longer.

A task that parked deep and is parked shallower now keeps those pages until it
has been parked for a full second; then the loop that owns it gives them back.
Each loop has one init-reserved timer and a list of candidates; a candidate
pins its task there until resume, and resuming unlinks it before its stack can
run. Quick reuse never arms or cancels a timer. Cost: arming a candidate is
about 3% of a deep-park-and-resume.

Registered receive buffers, SQPOLL and zero-copy send are explicit options.
Zero-copy send is off by default: hosted loopback measurements found no
payload size where it paid. SQPOLL owns an extra kernel thread, and an unsupported explicit request
fails.

## Extensions on another Io

An extension keeps its promise on every `Io`: natively on a runtime, and on
any other through the slots that `Io` has. Where std's own slot breaks the
promise on a platform, the extension makes the call itself through
`Io.operate`, so no caller catches std's gap.

| Extension | std's gap | What the extension does |
| --- | --- | --- |
| `net.connect` | `Io.Threaded`'s POSIX connect (Zig 0.17) calls `connect` again after a signal. On Darwin and the BSDs the first call goes on by itself, so the second finds the socket connected, which std takes for a bug of the program: a panic in Debug, `Unexpected` otherwise. `Io.Threaded`'s own cancel is such a signal. A firewall's refusal (`EPERM`) it takes for one on every POSIX system. Its Windows connect names `ConnectionRefused` and `SystemResources` alone. | Over `Io.Threaded` it connects a socket it makes: on POSIX a non-blocking one, which it waits for, on Windows by AFD's connect, the refusals named (`stdConnects`). An `Io` that wraps `Io.Threaded` keeps its connect. |
| `net.connectUnix` | `Io.Threaded`'s Windows unix connect (Zig 0.17) drives AFD itself, and the system refuses it: the AF_UNIX endpoint will not open in a process that has not used AF_UNIX through Winsock, its unnamed bind fails once a listener is at the path (`INVALID_PARAMETER`), and every status but resources is `Unexpected`. | On Windows over any `Io` but a runtime, it connects through Winsock (`sys/winsock/unix.zig`: `WSASocketW` and `connect` with the path as given, the handle one no child process inherits), as Git for Windows and every Winsock program do; Winsock is started once for the process and left running. `WSAECONNREFUSED` (nothing listening, or no socket at the path) is `ConnectionRefused`, `WSAENETDOWN` (a directory missing on the way) `FileNotFound`. The handle is a socket std's streams read, write and close. A runtime, and every other system, connects by `UnixAddress.connect`. |
| `net.readUnix`, `net.unixReader` | On Windows (OpenJDK's JDK-8279916) and macOS a read of a Unix socket that begins to wait just as the other end shuts its sending side can miss that and never return, though the socket is readable when asked anew; on Windows just as it closes too, which macOS was never seen to miss. The system's own fault: std's read, Winsock's `recv` and libc's `read` all show it. A reader that has shut its own sending side hears the end. | No read of these waits. macOS: `net.peek`, then the read, which returns at once. Windows: the socket set non-blocking and a receive that is not overlapped, which the driver refuses (`DEVICE_NOT_READY`) where it would wait. With nothing there they wait for readiness; macOS looks again every 100 ms, as its wait can miss the end too, and Windows' AFD poll was never seen to. A time limit bounds that wait alone, and a last look follows it, so what comes as it ends is this read's or the next one's. On a runtime, whose own reads hear the end, and on every other system, they are the `Io`'s own read. |
| `net.unixPeer` | `Io` has no word for who is at a Unix socket's other end. | It asks the kernel (`sys/peer.zig`): `SO_PEERCRED` on Linux and OpenBSD, `LOCAL_PEERCRED` with `LOCAL_PEERPID` on macOS, `LOCAL_PEERCRED` on FreeBSD, `LOCAL_PEEREID` on NetBSD, `SIO_AF_UNIX_GETPEERPID` on Windows, which has the process alone. A part the system does not say is null, never a 0 that reads as root. |
| `net.bindUnixDatagrams` | std's datagrams have an IP address at each end, so a Unix one's sender and receiver cannot be named. | A socket of its own type, whose `send` and `receive` carry the path. Each looks once (`sendmsg` and `recvmsg` that do not wait) and a receive waits for readiness between looks, on any `Io`. A send does not wait: Linux reports a socket writable whose addressee is full, so such a wait would spin, and Darwin and the BSDs announce the room nowhere. |
| `net.relay` | A copy both ways is a loop every proxy writes, and gets one of three things wrong: a half close kept from the other end, a Unix socket's end missed, or one way left waiting when the other has failed. | A task for each way with a buffer of the caller's, reads by `readUnix` where a socket may be a Unix one, the end handed on by the system's shutdown of the sending side, and the first failure or a cancel ending both. |

### Waits on another Io

`ext.wait` keeps its promise on any `Io` too: a wait is a cancelation point. On a runtime's task, through
whatever `Io` (the runtime, a layer over it, `Io.Threaded`), each descriptor member is a readiness operation
of the task's own loop and holds no thread: a wait on the thread would hold the task's processor for its whole
length, which on io_uring nothing hands on, so the processor's other tasks would not run nor its completions
be reaped, and a wait for what one of them answers would time out. Off every runtime's task it waits on the
calling thread: through that `Io`'s own concurrent batch where every member is a descriptor (a
zero-length read or write per member, which `Io.Threaded` waits for in one `poll` it can interrupt for a
cancel: 3 context switches over 2 s blocked, against 341 in slices; lookout on reactor, 2026-10-10), and
otherwise in 5 ms slices, asking for a cancel between them: a member that is not a descriptor (a priority
event, a process with no watch descriptor, a Windows object) and an `Io` without concurrent batches. On Windows
sockets alone are waited for in one AFD poll through the `Io`'s device control, which a cancel ends. A slice there is a sleep to the system's
next tick (15.6 ms), whatever comes meanwhile, so only a set with a process, a wake or an object in it has them.
What a library over these waits still looks at between sleeps is what no kernel object announces (a process
group's emptiness).

### A Unix socket's reads on IOCP

A receive left pending on a Unix socket just as the other end shuts or closes can miss that for ever; the socket is
readable all the while. It is the driver's fault (OpenJDK's JDK-8279916) and std's read has it too. An AFD poll
was never seen to miss it. So on IOCP a Unix socket's receive is one the driver refuses where it would wait
(`DEVICE_NOT_READY`: not overlapped, on a socket set non-blocking), and one poll waits, with no timer and no wake.
Bytes that wait are taken by one call, as on any socket. After the poll the receive is made again; where another
reader took the bytes first, the poll is asked anew. TCP keeps its pending receive: how a socket is read stands in
the entry its binding to the port has already (`sys/windows.zig`), asked of the driver once, at its first read. A
socket whose family the driver does not say is read as a Unix one. A caller that closes a socket under its own read
breaks the contract; the read then ends as a closed socket's, unless the number was another Unix socket's again by then.

## Socket options, by when they count

What can be asked of a socket is sorted by the moment it still can be, so that a call takes only what it can keep:

| When | What | Where it is asked |
| --- | --- | --- |
| Before the bind, never after | the port shared, IPv6 only, the one interface | fields of `ListenOptions` and `BindOptions` (`connect` has its own two, `reuse_address` and `interface`) |
| Before the first segment | the buffers, the traffic class, the TTL | `SocketOptions`, set by `listen`, `bind` and `connect` on the socket they make; `setOptions` later |
| At any time | `nodelay`, keepalive, what a socket's own multicast goes out with | `SocketOptions` |
| At any time, and undone | a multicast group | `joinGroup`, `leaveGroup` |

`listen` and `bind` with none of it are the `Io`'s own. With any of it reactor makes the socket, sets what was asked
and binds it, on every `Io`: `std.Io` has no words for these. A refused option fails the call by its name.

**The machine's interfaces** (`net.interfaces`, `sys/interfaces.zig`) are one list on every system. An address is on its
interface's entry with its prefix, where `getifaddrs` gives an entry for each address and leaves the caller to group
them. On Linux the two lists come from the kernel itself, with no C library, and are asked for again when the kernel
says they changed while it gave them, so an address is never listed under an interface that has gone. A link-local IPv6
address names its interface, as a connect to it needs. Under a hooked `Io` there is no list: the system's is not the
simulation's.

**A port shared is not an address reused.** std's `reuse_address` sets both `SO_REUSEADDR` and `SO_REUSEPORT`. The
first lets a server bind again while its last connections wait out `TIME_WAIT`. The second lets a second listener hold
the port at the same time, and a server started twice by mistake then takes the first one's connections, unsaid. So
`ListenOptions.share_port` says the second apart: null is std's meaning, false refuses the second listener,
true asks for it with no word on `TIME_WAIT`. On Windows one option means sharing and nothing else,
and a port in `TIME_WAIT` binds without it, so there `reuse_address` with `share_port` false sets nothing. A datagram
socket has no `TIME_WAIT`: `BindOptions` has `share_port` alone, and it sets both options, since another program that
holds the port (a multicast one) may have set only either.

What a second listener meets, and who gets the connections where both are let in:

| | `share_port` false, the same address again | Every address of the machine beside one of them | `share_port` true: a new connection goes to |
| --- | --- | --- | --- |
| Linux | `AddressInUse` | `AddressInUse` | one of them, spread by the kernel; both must be of one user |
| macOS | `AddressInUse` | let in with `reuse_address`, `AddressInUse` without | the one bound last: 40 of 40 on macOS 27.2.1. The manual promises nothing |
| FreeBSD | `AddressInUse` | as macOS | not said: spreading is another option's there (`SO_REUSEPORT_LB`) |
| Windows | `AddressInUse`; `AccessDenied` where the second asks to share | let in for the same user | not said ("indeterminate") |

Windows' plain bind is enough for a server started twice: it has refused a second socket at the same address, one that
asks for `SO_REUSEADDR` too, since Server 2003. `SO_EXCLUSIVEADDRUSE` would refuse the third column as well, and also a
restart until the last connections are gone, which is what `reuse_address` is asked for; so it is not used. std's own
listener on Windows is bound shared whatever it is asked, so with any word on `share_port` reactor makes the listener
there itself. With none it is the `Io`'s: shared on `std.Io.Threaded`, held alone on a runtime.

**One interface** is the system's own restriction, and the systems differ in what they restrict:

| | A listener | A datagram socket |
| --- | --- | --- |
| Linux (`SO_BINDTOIFINDEX`) | connections by it alone | sends by it, hears it alone |
| macOS (`IP_BOUND_IF`) | connections by it alone: another's never completes | sends by it, hears every one |
| Windows | `OptionUnsupported`: the system has none. Bind the interface's address | sends by it (`IP_UNICAST_IF`), hears it alone (`IP_IFLIST`) |
| FreeBSD, NetBSD | `OptionUnsupported` | `OptionUnsupported` |

macOS' datagram row is why it is not a guard: what must not be heard from another interface is kept out by the
address bound.

**Multicast is a list of groups on a datagram socket**, and what the socket sends to groups goes out by its own
options. A `Group` is an address, the one source heard in it (none: all of them) and the interface it is joined on. One
type serves joining and leaving, IPv4 and IPv6, any source and one, through the protocol-independent calls of RFC 3678;
NetBSD has the older ones alone, and there one source is `OptionUnsupported`. On Linux a socket hears by default the
groups any socket of the machine has joined; a join turns that off, so a socket that joined hears its own groups and no
others, as on every other system. Linux also lets one source be asked of a group joined whole, and from then on the
others are not heard; asked to leave such a source, it hears none and answers that there was none to leave. So a call
for one source asks Linux first whether the group is joined whole, and is refused there as elsewhere.

Multicast's loopback is the sender's option on POSIX and the receiver's on Windows: a program that sets it on both sides
means the same on each. The interface groups are sent by can be given back to the system, but for an IPv6 socket of
Apple's systems, which refuse it: `OptionUnsupported`.

## Datagrams and what comes with them

A protocol over datagrams (QUIC, a game's own) wants more of its socket than bytes and an address: the mark a router
left on a datagram, the address of this machine it was sent to, when it came, and one call for many datagrams.
`std.Io` has room for all of it, since a message carries control data both ways. What it lacks is a way to ask for it,
the control messages' numbers, and on Windows the carrying. reactor has these three, and no codec: what the bytes of a
control message mean is the protocol's to read and write, laid out as the system lays them out.

**`net.bindDatagrams` asks before the bind and answers what it got.** A socket that is bound already hears datagrams
before its options are set, and those come without what was asked. So this is a bind, with `BindOptions` in it, and
the first datagram has all of it. The options are wishes: each system has some, and a program goes on without the rest. So
a refusal is no error. `Datagrams.took` says of each wish whether the system took it, and how many datagrams one send
may be cut into (`segments`, 1 where the system cuts none). What fails a bind still fails it, by name, a refused
`SocketOptions` among them: that one is asked by `BindOptions`, whose rule it keeps.

| | Linux | macOS | FreeBSD | NetBSD | Windows, on a runtime |
| --- | --- | --- | --- | --- | --- |
| `marks`: the ECN bits, in the traffic class | yes | yes | yes | IPv6 | yes |
| `coalesced`: several datagrams of one sender read as one | `UDP_GRO` | no | no | no | `UDP_RECV_MAX_COALESCED_SIZE`, not on ARM64 |
| `unfragmented`: sent whole or refused | yes | yes | yes | IPv6 | yes |
| `local_address`: the address and interface it came to | yes | yes | yes | yes | yes |
| `time`: when the system had it | ns, wall clock | µs, wall clock | µs, wall clock | µs, wall clock | counter ticks, where the system has them |
| `segments` | 64 | 1 | 1 | 1 | 512 |

The kernel has the last word on each: an older Linux has no `UDP_GRO`, and says so there. Linux has taken 128 segments
since 6.9, but no call tells which limit holds, so the answer is the one every kernel with the option keeps. Windows
documents no limit at all: 512 is what to count on there, and a send of more may go too. On ARM64
Windows joins datagrams and leaves out the size they had, which nobody can take apart again: it is not asked there.

An IPv6 socket that hears IPv4 too is asked for both families where the system has two sets of options (Linux; Windows
with `ip6_only` false), and an answer of yes means both. macOS and the BSDs have only IPv6's for such a socket, and
IPv4's datagrams there may come without a mark: bind one socket per family where that matters.

`unfragmented` is `IP_PMTUDISC_PROBE` on Linux, not `IP_PMTUDISC_DO`: a protocol that looks for the path's size itself
must be able to send more than the kernel believes in.

**`net.control` is the numbers**: the level and type of each control message, null where the system has none, with the
layout of its payload in its doc. They differ more than they look. Linux gives a received mark the type of the option
that sets one, Apple and FreeBSD the type of the option that asks for it; IPv4's mark is received as one byte and
IPv6's as a C int; a time is a `timespec`, a `timeval` or a counter. Windows lets a program send the marks of a sender
that knows ECN (1 and 2) and refuses a 3, which is a router's to set.

**Sending one buffer as many datagrams is a send with a control message** (`net.control.segment`), so it needs no call
of its own, and a batch, a deadline and `sendMany` work with it. A send whose control data the system refuses with
these bytes is `MessageOversize`: a segment longer than the path takes, more segments than the system has, a card that
cannot do the sums, a message it does not know. One name for them, because the answer to each is the same, to send
the datagrams one by one, and because the kernels do not tell them apart (`EINVAL` or `EIO`, by version). Without
control data the same errno is a bug of the caller's and stays one.

**Many datagrams a call** is std's own receive, given several messages. One buffer holds them all, and a datagram cut
to a share of it is lost, which is why std's `Io` takes one at a time. So reactor shares the buffer out only in pieces
no datagram outgrows, 65,535 bytes each: with room for two and two messages, Linux fills as many as wait
(`recvmmsg`, at most 64). With less room, and on the other systems, one datagram comes a call, as before. On
io_uring, whose ring has no such request, the first datagram comes through the ring and the rest by one call that
does not wait. An error after some came is returned with their count. The share is for datagrams of the internet
protocols: a longer one of a Unix socket's is cut there, and says so (`trunc`).

**Windows carries control data on sockets made through Winsock.** AFD's own requests for a message with control data
are in no documentation, and `WSASendMsg` and `WSARecvMsg` are. They refuse a handle Winsock did not make, so
`bindDatagrams` on a runtime makes its socket there, as `connectUnix` does. The two calls take an `OVERLAPPED`, which
is a status block and an event: the operation's own status block is the head of one, and the port's entry, the
cancel and the forwarding between loops are those of every other request. A message without control data still goes by
AFD's request, on every socket: who does not use it pays nothing. A receive with room for control data on any other
socket finds none, since nothing was asked to come. Control data given to a send there is refused, `MessageOversize`,
and not dropped. `std.Io.Threaded` on Windows drops it both ways (Zig 0.17.1), so off a runtime `took` answers
`unfragmented` alone, the one wish that needs none.

Control data longer than its room is `ctrunc` in the message's flags, on every system. Windows fails such a receive as
it fails one whose bytes were cut; reactor tells the two apart by the message's flags, and the first is a datagram
received.

## A repeating timer

`Interval` is a value: the next tick's time, the period and a rule for the ticks nobody waited for. It has no task, no
allocation and no place in the runtime, so a program without one pays nothing and one with a thousand pays a thousand
values. A tick is a sleep to a deadline, on any `Io`.

- **Ticks are due on the period's grid**, not a period after the last wait: work between two ticks does not make the
  timer drift.
- **A missed tick is one whose successor is due too** when the wait looks. `skip` gives one tick and goes on along the
  grid; `burst` gives each of them, at once, until the timer has caught up; `delay` gives one and starts the grid anew
  from there. `skip` is the default, since it never fires many times in a row: after a stall or a machine's sleep
  `burst` runs an hour's ticks at once, which is right only for work that counts them, and `delay` lets the grid
  drift. Every tick says how many were passed over, so none is lost unsaid.
- **A canceled wait takes nothing**: the tick is still due, and the next wait gives it.
- **Beside something else**: `timeout` is the next tick as a deadline, for any call that takes one (`waitAny`, a read,
  a `Receiver`), and `take` gives a tick that is due without waiting. That is all a select over timers needs, and no
  timer of another kind is asked for.

## Named pipes

A named pipe is Windows' door to a local daemon, as a Unix socket is
elsewhere, and the same handle model carries it: `net.connectPipe` and
`net.listenPipe` open every handle for overlapped calls and hand it over
as an `Io.File` with `nonblocking` set, so a runtime finishes its reads,
writes and the listen (`FSCTL_PIPE_LISTEN`, a device control the port
already takes) on its port, and std waits on them itself. Nothing is
added to a backend. A connect to a busy pipe tries again after a short
cancelable sleep until its timeout, as Go's winio does: the free instance
it waits for is made by the server's next accept, which no event names.
A listener keeps one instance waiting and makes the next as each client
is accepted, so a client between accepts finds one; it takes its
security descriptor from the caller and has no default, since a pipe is
a door into the server, and refuses clients of other machines. A client
connects at the anonymous impersonation level, as winio's does: the
server cannot act as its client.

A pipe's deadlines are kept where each operation carries its own, on a
runtime. Elsewhere `Deadlines.operate` races the operation against its
deadline and ends it by the `Io`'s own cancel, which std's wait on an
overlapped call expects; nothing cancels it from outside. `pipe.readPipe` is the
bounded wait for bytes a connection's idle check needs, on a runtime;
elsewhere it says `unbounded`.

## A file under a deadline

A file the kernel sends has no slot with a deadline, so `Deadlines.sendFile` stands beside `operate`. Its deadline
bounds the wait for the socket to be writable, which is where a peer that stopped reading holds a send: no send asks for
more than the socket has room for, so none waits on the peer once it runs. A deadline that has passed sends nothing even
to a writable socket; a peer that took one piece at a time would else draw a file out for as long as it liked. Off a
runtime it is `Unimplemented` and the caller copies under `operate`: std's `Io` has no such send to bound.

## Workers

A runtime made without `workers` runs the logical CPUs less one, and on Darwin a quarter of them. The kernel's loopback path there costs more per message with more threads in it (a thread for each socket plateaus at ~165k 64-byte round trips a second however many there are; system time per message on 15 workers was twice that on 4), so tasks that talk to each other through sockets run faster on a few workers, while arithmetic-only tasks scale to every CPU. The quarter is measured on one machine (Apple M3 Max, 16 CPUs): 2 to 4 workers were best for sockets, 15 for arithmetic.

**Task-local values** (`TaskLocal`, `ops/locals.zig`). A value is set for one call and gone when it returns, so it
stands in that call's frame: no allocation, and none left by an error or a cancel. A task holds one pointer, to the last
value set, and a switch between tasks does nothing for them. They are not inherited: a task may outlive the frame its
value stands in, and a copy for each task started would be paid by every program. A frame that is not on its task's own
stack (a simulation's task inside a runtime's) is refused, because such a scheduler may end two `with` calls in the
order they began. Where a runtime started no task the value is the thread's, and `with` takes only the `Io`s whose code
keeps to its thread's stack.

**Busy time** (`Options.measure_busy`, `scheduler/waited.zig`). A processor counts the time it waits in its kernel with
nothing to do; the rest is busy. A clock read at each end of a wait is all it costs, where a count of the time in tasks
would read it at every switch. One word holds the total and whether a wait is under way, so another thread reads both of
one moment, and a worker that has waited for an hour does not look busy until it wakes.

**Names, CPUs and hooks** (`Options.threads`, `scheduler/Threads.zig`). Each thread takes its name and its CPU by
itself, before it runs a task: Darwin names only the calling thread. `init` first tries every CPU on the home thread, so
one that cannot be had is its error and not a worker that runs elsewhere, unsaid. Only workers are held. A spare stands
in for a worker whose task computes, and held to that worker's CPU it would wait for the task it is there to go around.
On Linux and FreeBSD a thread begins with the CPUs of the thread that makes it, and a worker makes a lane's, so a lane
grows with the home thread's CPUs put back for as long. The hooks are for the threads that run tasks and the monitor; a
lane's are its executor's.

## Startup and executor capacity

`init` reserves storage, then starts the scheduler workers and the monitor.
What it guarantees is the reservations and the caps: every task stack's
address space and the `max_tasks` bound, the lanes' closure and scratch pools,
the loops' tables. What is lazy is everything a program may never use: a task
stack is made usable when first taken, and a lane starts no thread until a
call needs one. An owned lane with no thread allowed, and an injected executor
too small to run a call and its cancel, are refused before any thread starts.
Every failure, an allocation or a thread the system refuses, takes back what
came before it: the threads made are joined and the memory freed, so there is
no runtime that exists and does not run, and none half made for the caller to
deinit. A program on the default options measured on an Apple M3 Max: `init`
0.74 ms, its threads included, `deinit` 0.1 ms, 11 MiB resident; with every
stack guarded at init and the lane workers warmed there, `init` took 8.8 ms,
`deinit` 5 ms, and 16 MiB were resident. The rest of that resident memory is
the tables sized by `max_tasks` (the loops' operation tables, task records),
about half a KiB a task.

An owned lane grows before a call starts on it to two threads for each call
it runs (the call's own, and one a cancel of it runs on) and three more (two
for child termination, one for a thread still leaving), never past its cap's
`2 × cap + 3`, and never shrinks. A cancel and a control call therefore never
wait on a thread being made, and submission waits only for a leaving thread's
bookkeeping. Growth starts reserve jobs on the lane's executor until it has
made enough threads (std's makes one only when none is idle; a reserve job
that finds its thread new counts it); they hold their threads apart from the
executor's ready pool, and one is let go into it only when every thread there
is busy, so sequential calls reuse one warm thread.
When a lane cannot grow (the system refuses a thread), the call queues behind
the calls the lane runs, which hold their threads; a lane running none refuses
it: a raw call returns `ConcurrencyUnavailable`, and a fixed signature, which
has no error for it, waits and tries again as it waits for admission. A call
the lane refused is the lane's no more: a cancel that comes before it has
finished only marks it, and its task sees the cancel when it looks.

Admission reserves execution and cancellation together. A queued call has its
own reservation; completing a call may serve the next queue member without
releasing the completed call's reservation. The reservation survives until
both its execution group and its individual cancellation group have retired.
Detached resolver requests retain their reservation and storage until reuse
or shutdown. Queue admission is bounded by the configured task and lookup
bounds. Owned executors use fixed closure and scratch pools and the threads
their lanes grew.

An injected executor supplies an `Io` and declares capacity exclusive to the
runtime. Its guarantee covers submitted execution and cancellation groups,
including retirement after callbacks return. Admission charges two units per
call across all lanes, with two units kept for child termination. Termination
bypasses occupied ordinary wait slots; its reservation also survives
retirement. A capacity violation by the executor is a contract violation for a
fixed signature or cancellation, rather than an ordinary late refusal. Hosts
using a bounded executor must account for its retirement semantics when
declaring capacity.

Raw `blocking` and hook calls report `ConcurrencyUnavailable` at admission or
executor refusal, without running user code; a refused call never runs
inline. A fixed signature waits for admission capacity and keeps its
specified result type. The explicit `.none` profile borrows calls on the
caller's thread and counts them; it creates no lane threads. Outside callers
retain their stack through both executor groups. Foreign-runtime tasks resume
on their own scheduler.

## Suite measurements

The measurements of a package's suite belong to its move onto reactor. The
[isolated harness](../bench/suite/prepare.zig) keeps the seams already
investigated: cloak has no published TLS suite; airlock's raw close bypassed
fixed-file invalidation on Linux (fixed in 0.8.6: such a file is never held)
and its macOS write-call bound differs;
conduit uses a thread-spin mutex with a parked holder in its zero-worker
profile; relic has allocation, concurrency and transport questions; the
Windows uplink fixture crashes between tests and needs adoption-time
isolation.

## Safety types

Values that mean different things are different types, and data sits behind
the lock that guards it. aegis supplies them; nothing here costs more than the
hand-written form it replaced, and the hot paths were measured against the
code before.

- **Time.** The loop keeps one timeline, the awake clock. `clock.Awake` is a
  point on it in nanoseconds, `clock.Tick` the same point in the wheel's
  microseconds, `clock.Span` a length. They convert only through `clock`,
  which says how each rounds: a timer's tick rounds up, a clock reading's
  rounds down. A time from the caller (a deadline, `budget_time`, a stall
  threshold) saturates at the ends of the timeline instead of wrapping: a
  deadline 600 years away is a wait that never ends. `Wheel` takes and
  returns ticks; inside, a tick is a plain integer, since its placement is bit
  arithmetic on one kind of number. The kernel's own units (a timespec,
  whole milliseconds for `poll`, 100 ns on Windows) are cut in one place each.
- **Guards.** A lock beside its data is a `BlockingGuarded` (`Guarded`, the
  spin form, for a few stores that never park): the lane queue, launch workers
  and admission counts, the global inject queue, the spare-thread pool, a
  buffer ring's publication, a Windows job's notification mailbox, and a futex bucket's waiters. A
  parked task keeps its bucket's guard until it is off its stack; the
  scheduler releases it there.
- **Limits.** Executor capacity is a `Budget`: two units per admitted call,
  held by the call as a reservation from `admit` to `retire`, so a limit that
  would wrap refuses instead. The spare pool's processors and threads are
  `Buffer`s that cannot grow, and a Windows job's messages a `Ring` of 32.
- **Identity.** A stack is a `stacks.Number` among all of a runtime's, which
  shuttle's `Pool.number` gives; the records and trims beside the pool are
  indexed by it. A provided-buffer group is a
  `BufferRing.Id` with `BufferRing.Entries` buffers.
- **Bytes.** Stack sizes, `zero_copy_min`, a lane's scratch and a receiver
  pool's buffer length are `units.Bytes` in the options. Sizes and counts that
  come from the caller are multiplied and rounded with checks at the point
  they become a mapping or an allocation: past the address space they are
  refused (`SystemResources`, `OutOfMemory`, `TooManyTasks`), as are a worker
  count that would wrap the processor count.

### Raw sites kept

A plain integer or hand-written lock stays where one of these holds, and says
which beside the code (`// c-os-boundary: <reason>`):

- **c-os-boundary**: the raw call itself: a `timespec`, `poll`'s i32 of
  milliseconds, an epoll or kevent field, a ring's index mask, a buffer group
  in the kernel's registration, an absolute deadline on the `real` or `boot`
  clock handed to a kernel timer, Windows' 100 ns, and the completion key a
  job notification carries (which holds the record's generation).
- **measured-boundary**: the wheel's placement, validated where a tick enters.
- **safe-type-internals**: an atomic cell that holds an `Awake`'s integer.
- **design**, no type fits:
  - A bit lock inside a word: a task's `cancel` word and a group's `token`,
    which std's `Io.Group` lays out.
  - Lock-free structures: the run queues, the inboxes, and the tagged free
    lists of lane closures and receive buffers (shuttle's pool keeps the
    stacks'). These are stacks of
    indices with a tag against ABA, not generation-checked slot maps, and no
    pool sits between the kernel and a lease.
  - The standard-error mutex, held across `lockStderr` and `unlockStderr`, two
    calls of std's vtable, and recursive by holder.
  - `Signals`' table, which the handlers read without a lock.

### Lock order

Each lock is taken by itself, except these nestings, always in this order: a
lane's queue before its launch workers, a task's cancel bit before a futex bucket (a cancel
hook runs under the bit and unlinks the waiter from its bucket), a group's lock before a member's
cancel bit, and a task's cancel bit before that of the future it awaits, hand over hand down a chain
of them. Every lock
here is taken uncancelable, since a cancel must not leave one half held, and
aegis's ordered guards only take a lock that may return `Canceled`; the order
is kept by this list and the tests rather than a checked rank.

## Why these choices

- **Three layers a user can stop at** (`Loop`, `Runtime`, the extensions over any `Io`), because std 0.17's
  evented `Io`s are incomplete (its Uring and Dispatch refuse listen, accept, connect and lookup; its Kqueue
  panics in most slots), its `Threaded` costs a thread per task and panics on a connect timeout, and no Zig `Io`
  can be driven by a host's loop. A host that owns its loop drives reactor, and reactor never takes the host's
  thread.
- **Stackful tasks**, because `std.Io` is blocking-shaped: `io.operate` returns into its caller's frame, so only
  a task with its own stack can suspend inside it.
- **Work stealing with a budget by default** (tokio's and Go's shape; one hot connection must not starve its
  worker), `per_core` shared-nothing as an option.
- **Backends:** io_uring, with epoll where io_uring is missing, refused or below the README's floor, which a new ring
  is held to by the operations its kernel names (Docker's default seccomp and
  `kernel.io_uring_disabled` refuse it in common deployments); kqueue on macOS, FreeBSD and NetBSD, one backend and no
  GCD threads; IOCP over AFD on Windows, where std's sockets already are AFD endpoints.
- **Blocking calls run on lanes, never inline on a worker.** A refused lane call returns its refusal as an
  error, since running it inline would block the worker the lanes protect.
- **Cancellation is std's rule, and completion wins**: bytes read, a socket accepted or a connection made are
  never lost to a cancel. A timeout never returns while the kernel holds an operation (std's Uring did, and the
  kernel later wrote into freed memory).
- **Default workers**: the logical CPUs less one, and on Darwin a quarter of them, since loopback-heavy traffic
  inside one process gains nothing past that there; a compute-bound host sets `workers`.
- **The resolver is bounded**: a lookup never puts more than the caller's queue holds (std's ignores its own
  bound), through `getaddrinfo` on the `lookup` lane with libc, `GetAddrInfoExW` on Windows, and reactor's stub
  resolver elsewhere.
- **airlock stays a leaf**: its durability options take a `Blocking` executor, and reactor's `syncLaneFor`
  makes one. A library depends on `std.Io`, never on an `Io` implementation.
- **reactor's own logic replays deterministically** on a seeded fake backend and a virtual clock, inside its
  tests only; simulating user code is shakedown's `Sim`, and sharing it would close a cycle.

## Rivals and scope

Measured against tokio (the scheduler's shape, the coop budget), Go's runtime (processor and thread split,
handoff) and std's `Threaded` (the differential oracle); libuv, Asio, libxev, TigerBeetle and compio are the
embedding API `Loop` matches; glommio and monoio `per_core`; Seastar, Netty, BEAM and .NET the lanes and budgets.
Their drivers and results live outside this repository.

Out, and why: pre-emption of CPU-bound tasks and growable stacks (both need the compiler: safe points, stack
maps); NUMA placement (`threads.cpus` holds a worker to a CPU; memory is where the system puts it); a live console (`stats` and `dump` are in); io_uring direct
descriptors (callers pass real descriptors to `setsockopt` and children); NAPI busy poll and zero-copy receive
(the raw SQE escape reaches them); directory reading as a ring op (none in mainline); DNS caching and DoH (uplink's
resolver seam); terminals, watching and spawning policy (conduit, lookout); wasm, WASI and 32-bit targets (no
fiber switch).
