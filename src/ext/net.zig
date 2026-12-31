//! Networking over any `Io`: what `std.Io` cannot say, or cannot keep on
//! every `Io` — socket options, a connect with a timeout, a bounded lookup, ending a
//! socket's operations from another task, per-operation deadlines, and
//! receives that hold no buffer while idle. Native on a runtime; on any
//! other `Io`, the best its slots allow.
const connect_file = @import("net/connect.zig");
const resolve_file = @import("net/resolve.zig");
const options_file = @import("net/options.zig");
const listen_file = @import("net/listen.zig");
const bind_file = @import("net/bind.zig");
const multicast_file = @import("net/multicast.zig");
const interfaces_file = @import("net/interfaces.zig");
const unix_datagram_file = @import("net/unix/datagram.zig");

/// The handles `connect`, `connectUnix`, `listen` and the pipes hand back,
/// each with its one owner: `deinit(io)` closes it.
pub const owned = @import("net/owned.zig");

pub const ConnectOptions = connect_file.Options;
pub const Connected = connect_file.Connected;
pub const ConnectError = connect_file.Error;
pub const connect = connect_file.connect;
pub const ConnectUnixError = connect_file.UnixError;
pub const connectUnix = connect_file.connectUnix;
pub const unixPathFits = connect_file.unixPathFits;
/// Why a `readUnix` brought nothing.
pub const ReadUnixError = @import("net/unix.zig").ReadUnixError;
/// A Unix socket's reads that hear the other end's end, where the system's
/// own waiting read can miss it.
pub const readUnix = @import("net/unix.zig").readUnix;
pub const unixReader = @import("net/unix.zig").unixReader;
/// Whether a socket is a Unix one, which its std address does not say.
pub const isUnix = @import("net/unix.zig").isUnix;
/// Who is at a Unix socket's other end: its process, user and group.
pub const UnixPeer = @import("net/unix.zig").Peer;
pub const UnixPeerError = @import("net/unix.zig").PeerError;
pub const unixPeer = @import("net/unix.zig").unixPeer;

/// Datagrams between this machine's processes, sent to a path: a socket bound
/// to one or to none, its owner, and what it receives. POSIX.
pub const UnixDatagrams = unix_datagram_file.Socket;
pub const OwnedUnixDatagrams = unix_datagram_file.Owned;
pub const UnixDatagram = unix_datagram_file.Received;
pub const BindUnixDatagramsError = unix_datagram_file.BindError;
pub const SendUnixDatagramError = unix_datagram_file.SendError;
pub const ReceiveUnixDatagramError = unix_datagram_file.ReceiveError;
pub const bindUnixDatagrams = unix_datagram_file.bind;

pub const SocketOptions = options_file.Options;
/// A time to live, and what a socket's own multicast goes out with: `SocketOptions`' parts.
pub const Ttl = options_file.Ttl;
pub const Multicast = options_file.Multicast;
pub const Keepalive = options_file.Keepalive;
pub const KeepaliveSeconds = options_file.KeepaliveSeconds;
pub const KeepaliveCount = options_file.KeepaliveCount;
pub const OptionsError = options_file.Error;
pub const setOptions = options_file.setOptions;

/// Whether an `Io`'s sockets are the system's, or a test's.
pub const hasSystemSockets = @import("net/system.zig").hasSystemSockets;

/// A look at a socket that neither waits nor takes anything (`peek`), and
/// what it finds.
pub const Peek = @import("net/peek.zig").Peek;
pub const peek = @import("net/peek.zig").peek;
pub const send_buffer_when_connected = options_file.send_buffer_when_connected;

pub const ListenOptions = listen_file.Options;
pub const ListenError = listen_file.Error;
pub const listen = listen_file.listen;

/// A datagram socket, with what must be asked of it before its bind.
pub const BindOptions = bind_file.Options;
pub const BindError = bind_file.Error;
pub const bind = bind_file.bind;

/// A datagram socket whose datagrams come with more than their bytes: the
/// ECN mark, the address they came to, the time; and which of it the system has.
pub const DatagramOptions = bind_file.DatagramOptions;
pub const DatagramsTook = bind_file.DatagramsTook;
pub const Datagrams = bind_file.Datagrams;
pub const bindDatagrams = bind_file.bindDatagrams;
/// The control messages of datagrams by this system's numbers, each a
/// `ControlKind`, null where the system has none. Reading and writing their
/// bytes is the caller's.
pub const control = @import("net/system.zig").control;
pub const ControlKind = @import("net/system.zig").ControlKind;

/// The machine's network interfaces, with the addresses of each.
pub const Interfaces = interfaces_file.Interfaces;
pub const Interface = interfaces_file.Interface;
pub const InterfaceAddress = interfaces_file.InterfaceAddress;
pub const InterfacesError = interfaces_file.Error;
pub const interfaces = interfaces_file.interfaces;

/// A multicast group as a datagram socket hears it, joined and left.
pub const Group = multicast_file.Group;
pub const GroupError = multicast_file.Error;
pub const joinGroup = multicast_file.join;
pub const leaveGroup = multicast_file.leave;
pub const isMulticast = multicast_file.isMulticast;

pub const ResolveOptions = resolve_file.Options;
pub const ResolveError = resolve_file.Error;
pub const resolve = resolve_file.resolve;
pub const max_addresses = resolve_file.max_addresses;
pub const literal = resolve_file.literal;

/// Windows named pipes: a client's connect, a server's listener.
pub const pipe = @import("net/pipe.zig");
pub const connectPipe = pipe.connectPipe;
pub const listenPipe = pipe.listenPipe;
pub const PipeListener = pipe.PipeListener;

/// Two connections joined, bytes and ends both ways, and how much went.
pub const Relayed = @import("net/relay.zig").Relayed;
pub const RelayError = @import("net/relay.zig").Error;
pub const relay = @import("net/relay.zig").relay;

pub const abort = @import("net/abort.zig").abort;
pub const reset = @import("net/reset.zig").reset;
pub const Deadlines = @import("net/Deadlines.zig");
pub const Receiver = @import("net/Receiver.zig");
/// A stream socket's messages with their control data, the kernel's own
/// answers kept apart (`BadMessage`, `KeyExpired`, `InputOutput`). POSIX.
pub const message = @import("net/message.zig");
