using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

// Directly connected Ethernet/Wi-Fi clients only. No relay, PXE or other subnets.
public static class DshDhcp
{
    private static readonly IPAddress Server = IPAddress.Parse("192.168.137.1");
    private static readonly IPAddress SubnetBroadcast = IPAddress.Parse("192.168.137.255");
    private static readonly object Lifecycle = new object();
    private static Worker _worker;

    public static bool IsRunning
    {
        get { lock (Lifecycle) return _worker != null && _worker.Running; }
    }

    public static string LastError
    {
        get { lock (Lifecycle) return _worker == null ? "" : _worker.State.Error; }
    }

    public static string Stats()
    {
        lock (Lifecycle) return _worker == null ? "DHCP stopped" : _worker.State.Stats();
    }

    // Fail before starting a publisher or pausing sharing. Start reads the
    // file again because it can change while Windows brings up the adapter.
    public static void CheckLeaseFile(string dir)
    {
        new Protocol(dir, DateTime.UtcNow);
    }

    public static void Start(string dir, int interfaceIndex, int mtu, string[] dnsServers)
    {
        lock (Lifecycle)
        {
            if (_worker != null) throw new InvalidOperationException("Stop the previous DHCP worker first.");
            if (String.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir))
                throw new DirectoryNotFoundException("DHCP state directory not found.");
            var state = new Protocol(dir, interfaceIndex, mtu, dnsServers, DateTime.UtcNow);
            var worker = new Worker(state);
            worker.Start();
            _worker = worker;
        }
    }

    public static void Stop()
    {
        lock (Lifecycle)
        {
            if (_worker == null) return;
            _worker.Stop();
            _worker = null;
        }
    }

    // A lost datagram can be retried by the client. A broken socket cannot.
    // Keep receive and transmit health separate: requests may still arrive on
    // the wildcard socket after the sending interface goes down.
    internal sealed class DatagramGuard
    {
        private readonly Protocol state;
        private int failures;

        internal DatagramGuard(Protocol state) { this.state = state; }

        internal void Success() { failures = 0; }

        internal bool Recover(SocketException ex)
        {
            switch (ex.SocketErrorCode)
            {
                case SocketError.ConnectionReset: // delayed UDP ICMP errors
                case SocketError.ConnectionRefused:
                case SocketError.HostUnreachable:
                case SocketError.HostDown:
                case SocketError.MessageSize:
                    break; // a single unreachable client cannot take down the service
                case SocketError.TimedOut:
                case SocketError.WouldBlock:
                case SocketError.Interrupted:
                case SocketError.NetworkReset:
                case SocketError.NetworkDown:
                case SocketError.NetworkUnreachable:
                case SocketError.AddressNotAvailable:
                case SocketError.NoBufferSpaceAvailable:
                    if (++failures >= 8) return false;
                    break;
                default: return false;
            }
            Interlocked.Increment(ref state.TransientErrors);
            return true;
        }

        internal void Send(Func<byte[], EndPoint, int> send, byte[] packet, EndPoint target)
        {
            try { send(packet, target); Success(); }
            catch (SocketException ex) { if (!Recover(ex)) throw; }
        }
    }

    // Plain Winsock sendto(255.255.255.255) can broadcast on every interface.
    // WSASendMsg + IP_PKTINFO selects both the source and the interface per
    // datagram. Never retry a failed send with an unscoped broadcast.
    internal static class InterfaceSender
    {
        [StructLayout(LayoutKind.Sequential)]
        internal struct WsaBuffer { internal int Length; internal IntPtr Data; }

        [StructLayout(LayoutKind.Sequential)]
        internal struct Message
        {
            internal IntPtr Destination;
            internal int DestinationLength;
            internal IntPtr Buffers;
            internal int Count;
            internal WsaBuffer Control;
            internal int Flags;
        }

        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [DllImport("ws2_32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern int WSASendMsg(HandleRef socket, ref Message message, int flags,
            out int sent, IntPtr overlapped, IntPtr completion);

        internal delegate int Dispatch(ref Message message);

        internal static int Send(Socket socket, int index, byte[] packet, EndPoint target)
        {
            return WithMessage(index, packet, target, delegate(ref Message message) {
                int sent;
                if (WSASendMsg(new HandleRef(socket, socket.Handle), ref message, 0, out sent,
                    IntPtr.Zero, IntPtr.Zero) != 0) throw new SocketException(Marshal.GetLastWin32Error());
                return sent;
            });
        }

        // Keep all native pointers valid for the synchronous call only. This
        // also lets offline tests inspect the exact Winsock message without I/O.
        internal static int WithMessage(int index, byte[] packet, EndPoint target, Dispatch dispatch)
        {
            if (index <= 0) throw new ArgumentOutOfRangeException("index");
            var client = target as IPEndPoint;
            if (client == null || client.Port != 68 || client.AddressFamily != AddressFamily.InterNetwork)
                throw new ArgumentException("Expected an IPv4 DHCP client.");
            SocketAddress address = client.Serialize();
            // WSACMSGHDR (SIZE_T, int, int) followed by IN_PKTINFO (IN_ADDR, ULONG).
            int headerSize = IntPtr.Size + 8;
            int controlSize = headerSize + 8;
            int bufferSize = Marshal.SizeOf(typeof(WsaBuffer));
            IntPtr memory = Marshal.AllocHGlobal(checked(address.Size + controlSize + bufferSize + packet.Length));
            try
            {
                for (int i = 0; i < address.Size; i++) Marshal.WriteByte(memory, i, address[i]);
                IntPtr control = IntPtr.Add(memory, address.Size);
                Marshal.WriteIntPtr(control, new IntPtr(controlSize));
                Marshal.WriteInt32(control, IntPtr.Size, (int)SocketOptionLevel.IP);
                Marshal.WriteInt32(control, IntPtr.Size + 4, (int)SocketOptionName.PacketInformation);
                Marshal.Copy(Server.GetAddressBytes(), 0, IntPtr.Add(control, headerSize), 4);
                Marshal.WriteInt32(control, headerSize + 4, index); // ipi_ifindex is in host byte order
                IntPtr buffers = IntPtr.Add(control, controlSize);
                IntPtr payload = IntPtr.Add(buffers, bufferSize);
                Marshal.Copy(packet, 0, payload, packet.Length);
                Marshal.StructureToPtr(new WsaBuffer { Length = packet.Length, Data = payload }, buffers, false);
                var message = new Message {
                    Destination = memory, DestinationLength = address.Size, Buffers = buffers, Count = 1,
                    Control = new WsaBuffer { Length = controlSize, Data = control }
                };
                return dispatch(ref message);
            }
            finally { Marshal.FreeHGlobal(memory); }
        }
    }

    // One reader for both sockets serializes requests. The wildcard socket receives
    // initial broadcasts. The bound socket receives renewals and pins the source IP.
    private sealed class Worker
    {
        internal readonly Protocol State;
        internal volatile bool Running;
        private readonly Thread _thread;
        private readonly Socket _any = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        private readonly Socket _local = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);

        internal Worker(Protocol state)
        {
            State = state;
            _thread = new Thread(Loop) { IsBackground = true, Name = "Hotspot DHCP" };
        }

        private static void Bind(Socket socket, IPAddress address)
        {
            socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            socket.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.PacketInformation, true);
            socket.Bind(new IPEndPoint(address, 67));
        }

        internal void Start()
        {
            try
            {
                Bind(_any, IPAddress.Any);
                Bind(_local, Server);
                _local.EnableBroadcast = true;
                _local.SendTimeout = 2000;
                Running = true;
                _thread.Start();
            }
            catch
            {
                Running = false;
                _any.Close();
                _local.Close();
                throw;
            }
        }

        internal void Stop()
        {
            Running = false;
            _any.Close();
            // Socket.Handle must stay open for the entire native send.
            lock (_local) { _local.Close(); }
            _thread.Join();
        }

        private int SendReply(byte[] packet, EndPoint target)
        {
            lock (_local)
            {
                if (!Running) return 0;
                return InterfaceSender.Send(_local, State.InterfaceIndex, packet, target);
            }
        }

        private void Loop()
        {
            var buffer = new byte[65535];
            var ready = new List<Socket>(2);
            var input = new DatagramGuard(State);
            var output = new DatagramGuard(State);
            try
            {
                while (Running)
                {
                    ready.Clear();
                    ready.Add(_any);
                    ready.Add(_local);
                    try { Socket.Select(ready, null, null, 500000); }
                    catch (SocketException ex)
                    {
                        if (!input.Recover(ex)) throw;
                        Thread.Sleep(100);
                        continue;
                    }
                    foreach (var socket in ready)
                    {
                        if (!Running) break;
                        EndPoint remote = new IPEndPoint(IPAddress.Any, 0);
                        SocketFlags flags = SocketFlags.None;
                        IPPacketInformation info;
                        int count;
                        try
                        {
                            count = socket.ReceiveMessageFrom(buffer, 0, buffer.Length, ref flags, ref remote, out info);
                            input.Success();
                        }
                        catch (SocketException ex)
                        {
                            if (!input.Recover(ex)) throw;
                            if (ex.SocketErrorCode != SocketError.ConnectionReset) Thread.Sleep(100);
                            continue;
                        }
                        if ((flags & (SocketFlags.Truncated | SocketFlags.ControlDataTruncated)) != 0) continue;
                        IPEndPoint target;
                        byte[] reply = State.Process(buffer, count, info.Interface, info.Address,
                            (IPEndPoint)remote, DateTime.UtcNow, out target);
                        if (reply != null && Running) output.Send(SendReply, reply, target);
                    }
                }
            }
            catch (Exception ex)
            {
                if (Running && !(ex is IOException && State.Error.StartsWith("lease-", StringComparison.Ordinal)))
                    State.Error = ex is SocketException ? ((SocketException)ex).SocketErrorCode.ToString() : ex.GetType().Name;
            }
            finally
            {
                Running = false;
                _any.Close();
                _local.Close();
            }
        }
    }

    // This layer is independent of sockets. Tests supply packet metadata and UTC time.
    internal sealed class Protocol
    {
        private const int First = 20, Last = 199, LeaseSeconds = 3600, OfferSeconds = 60;
        private const int ConflictSeconds = 600, ClockRollbackGraceSeconds = 300;
        private readonly int _index, _mtu;
        internal int InterfaceIndex { get { return _index; } }
        private readonly byte[] _dns;
        private readonly string _file, _declines;
        private readonly object _gate = new object();
        private readonly Slot[] _pool = new Slot[Last + 1];
        private readonly long[] _declinedUntil = new long[Last + 1];
        private long _requests, _offers, _acks, _naks;
        internal long TransientErrors;
        private int _writeFailures;
        internal volatile string Error = "";

        private sealed class Slot
        {
            internal string Key;
            internal DateTime Expires;
            internal bool Confirmed;
            internal bool Conflict { get { return Key == null; } }
        }

        internal Protocol(string dir, DateTime now)
        {
            _file = Path.Combine(dir, "leases.txt");
            _declines = Path.Combine(dir, "leases.declines.txt");
            Load(now, false);
            Load(now, true);
        }

        internal Protocol(string dir, int index, int mtu, string[] dns, DateTime now) : this(dir, now)
        {
            if (index <= 0) throw new ArgumentOutOfRangeException("index");
            if (mtu != 0 && (mtu < 576 || mtu > 1500)) throw new ArgumentOutOfRangeException("mtu");
            if (dns == null || dns.Length < 1 || dns.Length > 2)
                throw new ArgumentException("Supply one or two IPv4 DNS servers.");
            _index = index;
            _mtu = mtu;
            _dns = new byte[4 * dns.Length];
            for (int i = 0; i < dns.Length; i++)
            {
                IPAddress ip;
                if (!IPAddress.TryParse(dns[i], out ip) || ip.AddressFamily != AddressFamily.InterNetwork ||
                    ip.ToString() != dns[i] || IPAddress.IsLoopback(ip) || ip.GetAddressBytes()[0] == 0 ||
                    ip.GetAddressBytes()[0] >= 224 || ip.Equals(SubnetBroadcast))
                    throw new ArgumentException("Invalid IPv4 DNS server.");
                ip.GetAddressBytes().CopyTo(_dns, 4 * i);
            }
        }

        internal string Stats()
        {
            lock (_gate)
            {
                int leased = 0, pending = 0, conflicts = 0;
                DateTime now = DateTime.UtcNow;
                for (int i = First; i <= Last; i++)
                {
                    Slot slot = _pool[i];
                    if (slot == null || slot.Expires <= now) continue;
                    if (slot.Conflict) conflicts++;
                    else if (slot.Confirmed) leased++;
                    else pending++;
                }
                return String.Format("leases={0} pending={1} conflicts={2} requests={3} offers={4} acks={5} naks={6} err={7} transient={8}",
                    leased, pending, conflicts, _requests, _offers, _acks, _naks, Error, Interlocked.Read(ref TransientErrors));
            }
        }

        private static string Checksum(string body)
        {
            using (var sha = SHA256.Create())
                return "#v1 " + BitConverter.ToString(sha.ComputeHash(Encoding.ASCII.GetBytes(body))).Replace("-", "");
        }

        private void Load(DateTime now, bool conflictsOnly)
        {
            string file = conflictsOnly ? _declines : _file;
            // File.Exists also returns false for access errors. Only a genuinely
            // missing snapshot permits starting with a new pool.
            string body;
            try
            {
                using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (var reader = new StreamReader(stream, Encoding.ASCII, false))
                {
                    if (stream.Length > 32768) throw new InvalidOperationException("lease-invalid");
                    // A recent zero-byte file may be a torn write or the last
                    // release from v1.0.2. Never guess while a lease can be live.
                    if (stream.Length == 0)
                    {
                        if (conflictsOnly) throw new InvalidOperationException("lease-invalid");
                        DateTime written = File.GetLastWriteTimeUtc(file);
                        if (written <= DateTime.FromFileTimeUtc(0) || written > now.AddSeconds(-LeaseSeconds))
                            throw new InvalidOperationException("lease-empty-recent");
                        return;
                    }
                    body = reader.ReadToEnd();
                }
            }
            catch (FileNotFoundException) { return; }
            catch (IOException) { throw new InvalidOperationException("lease-unavailable"); }
            catch (UnauthorizedAccessException) { throw new InvalidOperationException("lease-unavailable"); }

            // v1.0.2 wrote plain records (zero bytes after the last release).
            // New snapshots have a checksum so even valid-looking changes fail closed.
            // Both writers terminate every record. A torn legacy timestamp can
            // otherwise parse as a much smaller, apparently expired tick count.
            if (body.Length > 0 && !body.EndsWith("\n", StringComparison.Ordinal))
                throw new InvalidOperationException("lease-invalid");
            if (body.StartsWith("#v1 ", StringComparison.Ordinal))
            {
                int split = body.IndexOf('\n');
                if (split < 0 || body.Substring(0, split).TrimEnd('\r') != Checksum(body.Substring(split + 1)))
                    throw new InvalidOperationException("lease-invalid");
                body = body.Substring(split + 1);
            }
            else if (conflictsOnly) throw new InvalidOperationException("lease-invalid");
            var keys = new HashSet<string>();
            using (var reader = new StringReader(body))
            for (string line; (line = reader.ReadLine()) != null; )
            {
                string[] fields = line.Split(' ');
                int host;
                long ticks;
                // "-" marks a temporarily unavailable address with no owner.
                fields[0] = fields[0].ToUpperInvariant();
                bool conflict = fields[0] == "-";
                // Allow a small clock rollback on reload without shortening the recorded expiry.
                int maxSeconds = (conflict ? ConflictSeconds : LeaseSeconds) + ClockRollbackGraceSeconds;
                if (fields.Length != 3 || (conflictsOnly && !conflict) ||
                    !Int32.TryParse(fields[1], NumberStyles.None, CultureInfo.InvariantCulture, out host) ||
                    host < First || host > Last ||
                    !Int64.TryParse(fields[2], NumberStyles.None, CultureInfo.InvariantCulture, out ticks) ||
                    ticks <= 0 || ticks > now.AddSeconds(maxSeconds).Ticks ||
                    (!conflict && (fields[0].Length != 64 || !Array.TrueForAll(fields[0].ToCharArray(), Uri.IsHexDigit))))
                    throw new InvalidOperationException("lease-invalid");
                // A failed DECLINE leaves the old owner on disk. Even when
                // quarantine has expired, discard the lease granted before
                // the report, never a newer lease issued after it.
                if (conflictsOnly)
                {
                    if (_declinedUntil[host] != 0) throw new InvalidOperationException("lease-invalid");
                    _declinedUntil[host] = ticks;
                    Slot prior = _pool[host];
                    if (prior != null && prior.Confirmed && prior.Expires.Ticks <=
                        ticks + (LeaseSeconds - ConflictSeconds) * TimeSpan.TicksPerSecond)
                        _pool[host] = null;
                }
                if (ticks <= now.Ticks) continue;
                if ((!conflictsOnly && _pool[host] != null) || (!conflict && !keys.Add(fields[0])))
                    throw new InvalidOperationException("lease-invalid");
                _pool[host] = new Slot { Key = conflict ? null : fields[0], Confirmed = !conflict,
                    Expires = new DateTime(ticks, DateTimeKind.Utc) };
            }
        }

        private bool Save(DateTime now, bool decline = false)
        {
            if (TryWrite(now, false))
            {
                Error = "";
                _writeFailures = 0;
                return true;
            }
            // Do not resurrect a declined lease on restart if leases.txt was
            // locked. Preserve all live conflicts, even on the last retry.
            if (decline && !TryWrite(now, true)) throw new IOException(Error);
            if (++_writeFailures >= 8) throw new IOException("lease-write-failed");
            return false;
        }

        private bool TryWrite(DateTime now, bool conflictsOnly)
        {
            // Never leave a partially written snapshot on power loss. No MACs or
            // client identifiers are written verbatim. Offers stay in memory.
            string file = conflictsOnly ? _declines : _file;
            string tmp = file + "." + Path.GetRandomFileName() + ".tmp";
            bool created = false;
            try
            {
                var records = new StringBuilder();
                for (int i = First; i <= Last; i++)
                {
                    Slot s = _pool[i];
                    if (conflictsOnly)
                    {
                        // Retain the revocation until even the most recent
                        // pre-DECLINE lease on disk must have expired.
                        if (s != null && s.Conflict) _declinedUntil[i] = s.Expires.Ticks;
                        if (_declinedUntil[i] > now.Ticks - (LeaseSeconds - ConflictSeconds) * TimeSpan.TicksPerSecond)
                            records.AppendFormat(CultureInfo.InvariantCulture, "- {0} {1}\r\n", i, _declinedUntil[i]);
                    }
                    else if (s != null && (s.Confirmed || s.Conflict) && s.Expires > now)
                        records.AppendFormat(CultureInfo.InvariantCulture, "{0} {1} {2}\r\n", s.Key ?? "-", i, s.Expires.Ticks);
                }
                string body = records.ToString();
                byte[] snapshot = Encoding.ASCII.GetBytes(Checksum(body) + "\r\n" + body);
                using (var stream = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    created = true;
                    stream.Write(snapshot, 0, snapshot.Length);
                    stream.Flush(true);
                }
                if (File.Exists(file)) File.Replace(tmp, file, null);
                else File.Move(tmp, file);
                created = false;
                return true;
            }
            catch (IOException) { Error = "lease-write-failed"; }
            catch (UnauthorizedAccessException) { Error = "lease-write-denied"; }
            finally
            {
                if (created)
                {
                    try { File.Delete(tmp); }
                    catch (IOException) { Error = "lease-temp-cleanup-failed"; }
                    catch (UnauthorizedAccessException) { Error = "lease-temp-cleanup-denied"; }
                }
            }
            return false;
        }

        private static bool OnLink(IPAddress ip)
        {
            if (ip.AddressFamily != AddressFamily.InterNetwork) return false;
            byte[] b = ip.GetAddressBytes();
            return b[0] == 192 && b[1] == 168 && b[2] == 137 && b[3] > 1 && b[3] < 255;
        }

        private static int PoolIndex(IPAddress ip)
        {
            if (ip == null || !OnLink(ip)) return 0;
            int n = ip.GetAddressBytes()[3];
            return n >= First && n <= Last ? n : 0;
        }

        private static IPAddress ReadIp(byte[] p, int offset)
        {
            return new IPAddress(new byte[] { p[offset], p[offset + 1], p[offset + 2], p[offset + 3] });
        }

        internal byte[] Process(byte[] p, int count, int index, IPAddress destination, IPEndPoint remote,
            DateTime now, out IPEndPoint target)
        {
            target = null;
            // Missing packet metadata fails closed. A new client legitimately uses 0.0.0.0.
            if (index <= 0 || index != _index || remote.Port != 68 ||
                !(Server.Equals(destination) || SubnetBroadcast.Equals(destination) || IPAddress.Broadcast.Equals(destination)) ||
                !(IPAddress.Any.Equals(remote.Address) || OnLink(remote.Address))) return null;
            if (count < 244 || count > p.Length || p[0] != 1 || p[1] != 1 || p[2] != 6 ||
                p[3] != 0 || !ReadIp(p, 24).Equals(IPAddress.Any) ||
                p[236] != 99 || p[237] != 130 || p[238] != 83 || p[239] != 99) return null;

            int msg = 0;
            IPAddress requested = null, serverId = null;
            byte[] clientId = null;
            bool end = false;
            for (int i = 240; i < count;)
            {
                int code = p[i++];
                if (code == 255) { end = true; break; }
                if (code == 0) continue;
                if (i >= count) return null;
                int len = p[i++];
                if (i + len > count) return null;
                if (code == 53)
                {
                    if (msg != 0 || len != 1 || p[i] == 0) return null;
                    msg = p[i];
                }
                if (code == 50 || code == 54)
                {
                    if (len != 4 || (code == 50 ? requested != null : serverId != null)) return null;
                    if (code == 50) requested = ReadIp(p, i);
                    else serverId = ReadIp(p, i);
                }
                if (code == 61)
                {
                    if (len < 2 || clientId != null) return null;
                    clientId = new byte[len];
                    Array.Copy(p, i, clientId, 0, len);
                }
                i += len;
            }
            if (!end || (msg != 1 && msg != 3 && msg != 4 && msg != 7 && msg != 8)) return null;
            if (serverId != null && !Server.Equals(serverId)) return null;

            IPAddress ci = ReadIp(p, 12);
            bool configured = !ci.Equals(IPAddress.Any);
            if (configured && (!OnLink(ci) || !ci.Equals(remote.Address))) return null;
            if (msg == 1 && (configured || serverId != null)) return null;
            if (msg == 3 && (configured == (requested != null) || (configured && serverId != null))) return null;
            if (msg == 4 && (configured || requested == null || serverId == null ||
                !(remote.Address.Equals(IPAddress.Any) || remote.Address.Equals(requested)))) return null;
            if (msg == 7 && (!configured || serverId == null || requested != null)) return null;
            if (msg == 8 && (!configured || requested != null || serverId != null)) return null;

            lock (_gate)
            {
                _requests++;
                if (msg == 8) // DHCPINFORM returns configuration only; no address or lease.
                    return Reply(p, clientId, 5, 0, out target);

                string key;
                using (var sha = SHA256.Create())
                {
                    // An opaque option 61 must not alias six identical chaddr bytes.
                    byte[] identifier = new byte[1 + (clientId == null ? 6 : clientId.Length)];
                    if (clientId == null) Array.Copy(p, 28, identifier, 1, 6);
                    else { identifier[0] = 61; clientId.CopyTo(identifier, 1); }
                    key = BitConverter.ToString(sha.ComputeHash(identifier)).Replace("-", "");
                }
                int known = 0, free = 0;
                for (int i = First; i <= Last; i++)
                {
                    if (_pool[i] != null && _pool[i].Expires <= now) _pool[i] = null;
                    if (_pool[i] == null) { if (free == 0) free = i; }
                    else if (_pool[i].Key == key) known = i;
                }

                int want = PoolIndex(requested ?? ci);
                if (msg == 4) // DHCPDECLINE: only the confirmed owner can report this address.
                {
                    if (known != 0 && known == want && _pool[known].Confirmed)
                    {
                        _pool[known] = new Slot { Expires = now.AddSeconds(ConflictSeconds) };
                        Save(now, decline: true);
                    }
                    return null;
                }
                if (msg == 7)
                {
                    if (known != 0 && known == want)
                    {
                        _pool[known] = null;
                        Save(now);
                    }
                    return null;
                }
                if (msg == 1)
                {
                    int host = known != 0 ? known : (want != 0 && _pool[want] == null ? want : free);
                    if (host == 0) return null;
                    if (known == 0 || !_pool[host].Confirmed)
                        _pool[host] = new Slot { Key = key, Expires = now.AddSeconds(OfferSeconds) };
                    return Reply(p, clientId, 2, host, out target);
                }

                // SELECTING must match our offer. INIT-REBOOT for an unknown client
                // on this link is ignored, so the client can retry with DISCOVER.
                if (serverId == null && known == 0 && OnLink(requested ?? ci)) return null;
                if (known == 0 || known != want || (configured && !_pool[known].Confirmed))
                    return Reply(p, clientId, 6, 0, out target);
                // Do not grant a lease that would disappear on a quick restart.
                Slot previous = _pool[known];
                _pool[known] = new Slot { Key = key, Confirmed = true, Expires = now.AddSeconds(LeaseSeconds) };
                if (!Save(now))
                {
                    _pool[known] = previous;
                    return null;
                }
                return Reply(p, clientId, 5, known, out target);
            }
        }

        private byte[] Reply(byte[] req, byte[] clientId, byte kind, int host, out IPEndPoint target)
        {
            // RFC 2131 section 4.1: direct NAKs always use the limited broadcast.
            // Before assignment UDP cannot select the client's link-layer
            // address, so also use the permitted broadcast fallback for a
            // clear B bit. Renewals and INFORM have an already verified ciaddr.
            IPAddress ci = kind == 5 ? ReadIp(req, 12) : IPAddress.Any;
            target = new IPEndPoint(ci.Equals(IPAddress.Any) ? IPAddress.Broadcast : ci, 68);
            if (kind == 2) _offers++;
            else if (kind == 5) _acks++;
            else _naks++;

            byte[] r = new byte[548];
            r[0] = 2; r[1] = 1; r[2] = 6;
            Array.Copy(req, 4, r, 4, 4);      // transaction ID
            r[10] = (byte)(req[10] & 0x80);  // echo B independently of actual delivery
            ci.GetAddressBytes().CopyTo(r, 12);
            if (host != 0) new byte[] { 192, 168, 137, (byte)host }.CopyTo(r, 16);
            Array.Copy(req, 28, r, 28, 6);    // chaddr
            Array.Copy(req, 236, r, 236, 4);  // magic cookie
            int i = 240;
            Option(r, ref i, 53, kind);
            Option(r, ref i, 54, Server.GetAddressBytes());
            if (clientId != null) Option(r, ref i, 61, clientId);
            if (kind != 6)
            {
                if (host != 0) Option(r, ref i, 51, BitConverter.GetBytes(IPAddress.HostToNetworkOrder(LeaseSeconds)));
                Option(r, ref i, 1, 255, 255, 255, 0);
                Option(r, ref i, 3, Server.GetAddressBytes());
                Option(r, ref i, 6, _dns);
                if (_mtu != 0) Option(r, ref i, 26, (byte)(_mtu >> 8), (byte)_mtu);
            }
            r[i] = 255;
            return r;
        }

        private static void Option(byte[] p, ref int offset, byte code, params byte[] value)
        {
            p[offset++] = code;
            p[offset++] = (byte)value.Length;
            value.CopyTo(p, offset);
            offset += value.Length;
        }
    }
}
