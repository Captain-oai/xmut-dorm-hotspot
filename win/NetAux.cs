using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// Both helpers belong to one private IPv4 /24. Firewall rules also limit the interface.
internal static class DshAccess
{
    internal static IPAddress BindAddress(string text)
    {
        IPAddress ip = IPAddress.Parse(text);
        byte[] b = ip.GetAddressBytes();
        if (b.Length != 4 || b[3] == 0 || b[3] == 255 ||
            !(b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
              (b[0] == 192 && b[1] == 168)))
            throw new ArgumentException("Expected a private IPv4 hotspot address");
        return ip;
    }

    internal static bool ClientAllowed(IPAddress bind, IPAddress remote)
    {
        byte[] a = bind.GetAddressBytes(), b = remote.GetAddressBytes();
        return a.Length == 4 && b.Length == 4 && a[0] == b[0] && a[1] == b[1] &&
               a[2] == b[2] && b[3] > 0 && b[3] < 255 && b[3] != a[3];
    }

    internal static bool PublicIPv4(IPAddress ip)
    {
        byte[] b = ip.GetAddressBytes();
        if (b.Length != 4) return false;
        int x = b[0], y = b[1], z = b[2];
        return !(x == 0 || x == 10 || x == 127 || x >= 224 ||
                 (x == 100 && y >= 64 && y <= 127) ||
                 (x == 169 && y == 254) || (x == 172 && y >= 16 && y <= 31) ||
                 (x == 192 && (y == 168 || (y == 0 && (z == 0 || z == 2)) ||
                   (y == 88 && z == 99))) ||
                 (x == 198 && (y == 18 || y == 19 || (y == 51 && z == 100))) ||
                 (x == 203 && y == 0 && z == 113));
    }

    internal static bool LocalNetwork(IPAddress ip, IPAddress local, IPAddress mask)
    {
        if (ip.Equals(local)) return true;
        if (mask == null || mask.Equals(IPAddress.Any)) return false;
        byte[] a = ip.GetAddressBytes(), b = local.GetAddressBytes(), m = mask.GetAddressBytes();
        for (int i = 0; i < 4; i++)
            if ((a[i] & m[i]) != (b[i] & m[i])) return false;
        return true;
    }

    internal static bool AllowedDestination(IPAddress ip)
    {
        if (!PublicIPv4(ip)) return false;
        foreach (NetworkInterface adapter in NetworkInterface.GetAllNetworkInterfaces())
            foreach (UnicastIPAddressInformation u in adapter.GetIPProperties().UnicastAddresses)
                if (u.Address.AddressFamily == AddressFamily.InterNetwork &&
                    LocalNetwork(ip, u.Address, u.IPv4Mask)) return false;
        return true;
    }
}

// Cache only ordinary positive IN A/AAAA replies. Other DNS types can still be forwarded.
// Times are monotonic milliseconds. Tests pass an explicit time to avoid real sleeps.
internal sealed class DshDnsCache
{
    internal const int Capacity = 512, MaxPacket = 4096;
    private sealed class Entry
    {
        internal byte[] Packet;
        internal List<int> Ttls;
        internal long Stored, Expires;
    }
    private readonly Dictionary<string, Entry> entries = new Dictionary<string, Entry>();
    private long nextSweep;

    private static int U16(byte[] b, int i) { return (b[i] << 8) | b[i + 1]; }
    private static uint U32(byte[] b, int i) { return ((uint)U16(b, i) << 16) | (uint)U16(b, i + 2); }

    private static bool ValidOptions(byte[] b, int pos, int end)
    {
        while (pos < end)
        {
            if (end - pos < 4) return false;
            pos += 4 + U16(b, pos + 2);
        }
        return pos == end;
    }

    private static bool Name(byte[] b, ref int pos, bool compressed)
    {
        int i = pos, end = -1, length = 0, jumps = 0;
        while (i < b.Length)
        {
            int n = b[i++];
            if (n == 0) { pos = end < 0 ? i : end; return length < 255; }
            if (n >= 192)
            {
                if (!compressed || i >= b.Length || ++jumps > 32) return false;
                int target = ((n & 63) << 8) | b[i++];
                if (target < 12 || target >= i - 2) return false;
                if (end < 0) end = i;
                i = target;
                continue;
            }
            if (n > 63 || i + n > b.Length || (length += n + 1) >= 255) return false;
            i += n;
        }
        return false;
    }

    // The exact wire question, flags and EDNS options are part of the key. Only the ID varies.
    internal static int Question(byte[] q, out string key)
    {
        key = null;
        if (q == null || q.Length < 17 || q.Length > MaxPacket || (q[2] & 0xfe) != 0 ||
            (q[3] & 0xcf) != 0 || U16(q, 4) != 1 || U32(q, 6) != 0 || U16(q, 10) > 1) return 0;
        int i = 12;
        if (!Name(q, ref i, false) || i + 4 > q.Length) return 0;
        int type = U16(q, i), end = i + 4;
        bool ordinary = (type == 1 || type == 28) && U16(q, i + 2) == 1;
        if (U16(q, 10) == 1)
        {
            if (end + 11 > q.Length || q[end] != 0 || U16(q, end + 1) != 41 ||
                end + 11 + U16(q, end + 9) != q.Length ||
                !ValidOptions(q, end + 11, q.Length)) return 0;
            ordinary &= end + 11 == q.Length && U16(q, end + 5) == 0;
        }
        else if (end != q.Length) return 0;
        if (ordinary) key = Convert.ToBase64String(q, 2, q.Length - 2);
        return end;
    }

    // Reject unmatched replies. Pass through legitimate errors and TC replies without caching.
    internal bool Accept(byte[] q, int end, string key, byte[] a, long now)
    {
        if (end < 17 || a == null || a.Length < end || a.Length > MaxPacket ||
            U16(q, 0) != U16(a, 0) || (a[2] & 0xf8) != 0x80 || (a[3] & 0x40) != 0 ||
            U16(a, 4) != 1) return false;
        for (int i = 12; i < end; i++) if (q[i] != a[i]) return false;
        if ((a[2] & 2) != 0) return true;

        int answers = U16(a, 6), authority = U16(a, 8), extra = U16(a, 10), pos = end;
        bool cacheable = key != null && answers > 0 && (a[3] & 15) == 0;
        bool positive = false, opt = false;
        uint life = 600;
        var ttls = new List<int>();
        for (int n = 0; n < answers + authority + extra; n++)
        {
            int nameStart = pos;
            if (!Name(a, ref pos, true) || pos + 10 > a.Length) return false;
            int type = U16(a, pos), size = U16(a, pos + 8), next = pos + 10 + size;
            if (next > a.Length) return false;
            if (type == 41)
            {
                // OPT's "TTL" is an extended status/version/flags field.
                if (opt || n < answers + authority || a[nameStart] != 0 ||
                    !ValidOptions(a, pos + 10, next)) return false;
                opt = true;
                cacheable &= U16(a, pos + 4) == 0 && size == 0;
            }
            else
            {
                if ((type == 1 && size != 4) || (type == 28 && size != 16)) return false;
                if (type == 5)
                {
                    int start = pos + 10;
                    if (!Name(a, ref start, true) || start != next) return false;
                }
                if (n < answers && type == U16(q, end - 4)) positive = true;
                uint ttl = U32(a, pos + 4);
                cacheable &= (type == 1 || type == 28 || type == 5) &&
                             U16(a, pos + 2) == 1 && ttl > 0 && ttl <= int.MaxValue;
                life = Math.Min(life, ttl);
                ttls.Add(pos + 4);
            }
            pos = next;
        }
        if (pos != a.Length) return false;
        if (cacheable && positive)
        {
            lock (entries)
            {
                Sweep(now);
                if (entries.Count < Capacity || entries.ContainsKey(key))
                    entries[key] = new Entry { Packet = (byte[])a.Clone(), Ttls = ttls,
                        Stored = now, Expires = now + life * 1000L };
            }
        }
        return true;
    }

    internal void Sweep(long now)
    {
        lock (entries)
        {
            if (now < nextSweep) return;
            nextSweep = now + 5000;
            var expired = new List<string>();
            foreach (var item in entries) if (item.Value.Expires <= now) expired.Add(item.Key);
            foreach (string key in expired) entries.Remove(key);
        }
    }

    internal byte[] Lookup(string key, byte[] q, long now)
    {
        if (key == null) return null;
        Entry e;
        lock (entries)
        {
            if (!entries.TryGetValue(key, out e)) return null;
            if (now >= e.Expires) { entries.Remove(key); return null; }
        }
        byte[] a = (byte[])e.Packet.Clone();
        a[0] = q[0]; a[1] = q[1];
        uint age = (uint)((now - e.Stored) / 1000L);
        foreach (int i in e.Ttls)
        {
            uint ttl = U32(a, i) - age;
            a[i] = (byte)(ttl >> 24); a[i+1] = (byte)(ttl >> 16);
            a[i+2] = (byte)(ttl >> 8); a[i+3] = (byte)ttl;
        }
        return a;
    }
}

public static class DshDnsFwd
{
    private static readonly object gate = new object();
    private static readonly HashSet<CancellationTokenSource> pending = new HashSet<CancellationTokenSource>();
    private static volatile UdpClient listener;
    private static volatile string error = "";
    private static long queries, replies, hits, rejected;
    private static readonly Stopwatch clock = Stopwatch.StartNew();

    public static bool IsRunning { get { return listener != null; } }

    public static string Stats()
    {
        return string.Format("dnsQ={0} dnsR={1} dnsHit={2} dnsRejected={3} dnsErr={4}",
            Interlocked.Read(ref queries), Interlocked.Read(ref replies), Interlocked.Read(ref hits),
            Interlocked.Read(ref rejected), error);
    }

    public static void Stop()
    {
        lock (gate)
        {
            UdpClient old = listener;
            listener = null;
            if (old != null) old.Close();
            var requests = new List<CancellationTokenSource>(pending);
            pending.Clear();
            foreach (var request in requests) request.Cancel();
        }
    }

    public static void Start(string bindIp, params string[] upstream)
    {
        lock (gate)
        {
            if (IsRunning) return;
            IPAddress bind = DshAccess.BindAddress(bindIp);
            if (upstream == null || upstream.Length < 1 || upstream.Length > 2)
                throw new ArgumentException("Supply one or two DNS servers");
            var servers = new IPEndPoint[upstream.Length];
            for (int i = 0; i < upstream.Length; i++)
            {
                IPAddress ip;
                if (!IPAddress.TryParse(upstream[i], out ip) || ip.AddressFamily != AddressFamily.InterNetwork ||
                    IPAddress.IsLoopback(ip) || DshAccess.LocalNetwork(ip, bind, IPAddress.Parse("255.255.255.0")) ||
                    ip.GetAddressBytes()[0] == 0 || ip.GetAddressBytes()[0] >= 224)
                    throw new ArgumentException("Invalid IPv4 DNS server");
                servers[i] = new IPEndPoint(ip, 53);
            }
            var udp = new UdpClient();
            try
            {
                udp.ExclusiveAddressUse = true;
                udp.Client.ReceiveTimeout = 5000;
                udp.Client.Bind(new IPEndPoint(bind, 53));
                error = "";
                listener = udp;
                var t = new Thread(delegate() { Loop(udp, bind, servers); });
                t.IsBackground = true;
                t.Start();
            }
            catch { listener = null; udp.Close(); throw; }
        }
    }

    private static void Loop(UdpClient udp, IPAddress bind, IPEndPoint[] servers)
    {
        var cache = new DshDnsCache();
        try
        {
            while (listener == udp)
            {
                cache.Sweep(clock.ElapsedMilliseconds);
                var client = new IPEndPoint(IPAddress.Any, 0);
                byte[] q;
                try { q = udp.Receive(ref client); }
                catch (SocketException ex)
                {
                    if (ex.SocketErrorCode == SocketError.TimedOut ||
                        ex.SocketErrorCode == SocketError.ConnectionReset) continue;
                    throw;
                }
                string key;
                int end = DshDnsCache.Question(q, out key);
                if (!DshAccess.ClientAllowed(bind, client.Address) || client.Port == 0 || end == 0)
                { Interlocked.Increment(ref rejected); continue; }
                Interlocked.Increment(ref queries);
                byte[] hit = cache.Lookup(key, q, clock.ElapsedMilliseconds);
                if (hit != null)
                {
                    if (Send(udp, client, hit)) Interlocked.Increment(ref hits);
                    continue;
                }
                CancellationTokenSource request;
                lock (gate)
                {
                    if (listener != udp) break;
                    if (pending.Count >= 32) { Interlocked.Increment(ref rejected); continue; }
                    request = new CancellationTokenSource();
                    pending.Add(request);
                }
                Forward(udp, request, servers, client, cache, q, end, key);
            }
        }
        catch (Exception ex) { if (listener == udp) error = ex.GetType().Name; }
        finally { lock (gate) { if (listener == udp) Stop(); } }
    }

    private static bool Send(UdpClient udp, IPEndPoint client, byte[] packet)
    {
        // Serialize sends on the shared listener. Never reply from a prior generation.
        lock (gate)
        {
            if (listener != udp) return false;
            try { udp.Send(packet, packet.Length, client); return true; }
            catch (SocketException ex) { error = ex.SocketErrorCode.ToString(); return false; }
        }
    }

    // Each attempt has a fresh connected socket. Reserve half the budget for a
    // second resolver; an early failure leaves the rest available to it.
    internal static async Task<byte[]> Resolve(IPEndPoint[] servers, byte[] q, int end, string key,
        DshDnsCache cache, CancellationToken cancel, int budgetMs)
    {
        long deadline = clock.ElapsedMilliseconds + budgetMs;
        byte[] failure = null;
        for (int i = 0; i < servers.Length && !cancel.IsCancellationRequested; i++)
        {
            int remaining = (int)(deadline - clock.ElapsedMilliseconds);
            if (remaining <= 0) break;
            int slice = Math.Max(1, remaining / (servers.Length - i));
            try
            {
                using (var up = new UdpClient())
                using (var attempt = CancellationTokenSource.CreateLinkedTokenSource(cancel))
                using (attempt.Token.Register(up.Client.Close))
                {
                    attempt.CancelAfter(slice);
                    up.Connect(servers[i]);
                    up.Send(q, q.Length);
                    var result = await up.ReceiveAsync().ConfigureAwait(false);
                    if (attempt.IsCancellationRequested || clock.ElapsedMilliseconds > deadline) continue;
                    if (!result.RemoteEndPoint.Equals(servers[i]) ||
                        !cache.Accept(q, end, key, result.Buffer, clock.ElapsedMilliseconds))
                    { Interlocked.Increment(ref rejected); continue; }
                    int rcode = result.Buffer[3] & 15;
                    // Retry SERVFAIL and REFUSED only. NXDOMAIN, NODATA and TC
                    // are meaningful responses and should reach the client intact.
                    if ((result.Buffer[2] & 2) != 0 || (rcode != 2 && rcode != 5)) return result.Buffer;
                    failure = result.Buffer;
                }
            }
            catch (SocketException) { }
            catch (ObjectDisposedException) { }
        }
        return cancel.IsCancellationRequested ? null : failure;
    }

    private static async void Forward(UdpClient udp, CancellationTokenSource request, IPEndPoint[] servers,
        IPEndPoint client, DshDnsCache cache, byte[] q, int end, string key)
    {
        try
        {
            byte[] answer = await Resolve(servers, q, end, key, cache, request.Token, 3000).ConfigureAwait(false);
            if (request.IsCancellationRequested) return;
            if (answer == null)
            {
                // Return SERVFAIL for this question alone. Do not include EDNS options.
                if (listener == udp) error = "upstream-unavailable";
                answer = new byte[end];
                Array.Copy(q, answer, end);
                answer[2] |= 128;
                answer[3] = (byte)(130 | (q[3] & 16));
                answer[10] = answer[11] = 0;
            }
            if (Send(udp, client, answer)) Interlocked.Increment(ref replies);
        }
        catch (Exception ex) { if (listener == udp) error = ex.GetType().Name; }
        finally
        {
            lock (gate) pending.Remove(request);
            request.Dispose();
        }
    }
}

public static class DshProxy
{
    private static readonly object gate = new object();
    private static readonly HashSet<Session> sessions = new HashSet<Session>();
    private static volatile TcpListener listener;
    private static volatile string error = "";
    private static long connections, rejected;
    private const string WinUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    public static bool IsRunning { get { return listener != null; } }

    public static string Stats()
    {
        return string.Format("proxyConns={0} proxyRejected={1} proxyErr={2}",
            Interlocked.Read(ref connections), Interlocked.Read(ref rejected), error);
    }

    public static void Stop()
    {
        lock (gate)
        {
            TcpListener old = listener;
            listener = null;
            if (old != null) old.Stop();
            var active = new List<Session>(sessions);
            sessions.Clear();
            foreach (Session s in active) s.Close();
        }
    }

    public static void Start(string bindIp, int port)
    {
        lock (gate)
        {
            if (IsRunning) return;
            IPAddress bind = DshAccess.BindAddress(bindIp);
            var tcp = new TcpListener(bind, port);
            try
            {
                tcp.ExclusiveAddressUse = true;
                tcp.Start(32);
                error = "";
                listener = tcp;
                var t = new Thread(delegate() { AcceptLoop(tcp, bind); });
                t.IsBackground = true;
                t.Start();
            }
            catch { listener = null; tcp.Stop(); throw; }
        }
    }

    private static void AcceptLoop(TcpListener tcp, IPAddress bind)
    {
        try
        {
            while (listener == tcp)
            {
                TcpClient c;
                try { c = tcp.AcceptTcpClient(); }
                catch (SocketException ex)
                {
                    if (ex.SocketErrorCode == SocketError.ConnectionReset ||
                        ex.SocketErrorCode == SocketError.ConnectionAborted) continue;
                    throw;
                }
                try
                {
                    var remote = (IPEndPoint)c.Client.RemoteEndPoint;
                    Session session;
                    lock (gate)
                    {
                        if (listener != tcp || !DshAccess.ClientAllowed(bind, remote.Address) || sessions.Count >= 32)
                        { Interlocked.Increment(ref rejected); continue; }
                        session = new Session(c, new TcpClient());
                        sessions.Add(session);
                    }
                    c = null; // Session now owns the client.
                    Interlocked.Increment(ref connections);
                    session.Run(tcp);
                }
                catch (SocketException ex) { error = ex.SocketErrorCode.ToString(); }
                finally { if (c != null) c.Close(); }
            }
        }
        catch (Exception ex) { if (listener == tcp) error = ex.GetType().Name; }
        finally { lock (gate) { if (listener == tcp) Stop(); } }
    }

    internal static bool Target(string method, string target, out string host, out int port, out Uri uri)
    {
        uri = null;
        host = null;
        port = 0;
        if (method.Equals("CONNECT", StringComparison.OrdinalIgnoreCase))
        {
            if (!target.EndsWith(":443", StringComparison.Ordinal)) return false;
            host = target.Substring(0, target.Length - 4);
            port = 443;
        }
        else
        {
            if (!Uri.TryCreate(target, UriKind.Absolute, out uri) || uri.Scheme != "http" ||
                uri.Port != 80 || uri.UserInfo.Length != 0 || uri.Fragment.Length != 0) return false;
            host = uri.Host;
            port = 80;
        }
        IPAddress literal;
        if (IPAddress.TryParse(host, out literal)) return DshAccess.PublicIPv4(literal);
        return Uri.CheckHostName(host) == UriHostNameType.Dns && host.TrimEnd('.').Contains(".");
    }

    internal sealed class Request
    {
        internal string Host;
        internal int Port;
        internal byte[] Header, Buffer;
        internal int Offset, Count;
        internal long Length;
        internal bool Tunnel { get { return Header == null; } }
    }

    private static bool Token(string value)
    {
        foreach (char c in value)
            if (c < 33 || c > 126 || "()<>@,;:\\\"/[]?={}".IndexOf(c) >= 0) return false;
        return value.Length > 0;
    }

    // A plain HTTP connection carries exactly one framed request. Never pass a
    // pipelined request to an origin selected by an earlier request. CONNECT
    // switches to an opaque byte stream only after the target has been vetted.
    internal static async Task<Request> ReadRequest(Stream input)
    {
        var data = new byte[32768];
        int used = 0, end = 0;
        while (end == 0)
        {
            if (used == data.Length) throw new InvalidDataException();
            int n = await input.ReadAsync(data, used, data.Length - used).ConfigureAwait(false);
            if (n == 0) return null;
            int start = Math.Max(used, 3);
            used += n;
            for (int i = start; i < used; i++)
            {
                if (data[i-3] == 13 && data[i-2] == 10 && data[i-1] == 13 && data[i] == 10)
                { end = i + 1; break; }
            }
        }

        var wire = Encoding.GetEncoding(28591);
        string[] lines = wire.GetString(data, 0, end - 4).Split(new string[] { "\r\n" }, StringSplitOptions.None);
        foreach (char c in lines[0]) if (c < 32 || c > 126) throw new InvalidDataException();
        string[] p = lines[0].Split(' ');
        var request = new Request { Buffer = data, Offset = end, Count = used - end };
        Uri uri;
        if (p.Length != 3 || !Token(p[0]) || (p[2] != "HTTP/1.1" && p[2] != "HTTP/1.0") ||
            !Target(p[0], p[1], out request.Host, out request.Port, out uri))
            throw new InvalidDataException();

        var drop = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "Host", "Connection", "Content-Length", "Keep-Alive", "Accept-Encoding", "TE"
        };
        bool host = false, length = false, transfer = false;
        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon <= 0) throw new InvalidDataException();
            string name = lines[i].Substring(0, colon);
            if (!Token(name)) throw new InvalidDataException();
            string value = lines[i].Substring(colon + 1).Trim(' ', '\t');
            foreach (char c in value) if ((c < 32 && c != '\t') || c == 127) throw new InvalidDataException();
            switch (name.ToLowerInvariant())
            {
                case "host":
                    if (host || value.Length == 0) throw new InvalidDataException();
                    host = true;
                    break;
                case "content-length":
                    if (length || !Int64.TryParse(value, System.Globalization.NumberStyles.None,
                            System.Globalization.CultureInfo.InvariantCulture, out request.Length))
                        throw new InvalidDataException();
                    length = true;
                    break;
                case "connection":
                case "proxy-connection":
                    foreach (string part in value.Split(','))
                    {
                        string token = part.Trim(' ', '\t');
                        if (!Token(token)) throw new InvalidDataException();
                        drop.Add(token);
                    }
                    break;
                case "transfer-encoding": transfer = true; break;
                case "trailer":
                case "upgrade": throw new NotSupportedException();
            }
        }
        if ((!host && p[2] == "HTTP/1.1") || (transfer && length) || (uri == null && request.Length != 0))
            throw new InvalidDataException();
        // Never infer a request body boundary from EOF or forward an unknown coding.
        if (transfer) throw new NotSupportedException();
        if (uri == null) return request;

        var sb = new StringBuilder();
        sb.Append(p[0]).Append(' ').Append(uri.PathAndQuery).Append(' ').Append(p[2]).Append("\r\n");
        sb.Append("Host: ").Append(uri.Authority).Append("\r\nConnection: close\r\n");
        if (length) sb.Append("Content-Length: ").Append(request.Length.ToString(System.Globalization.CultureInfo.InvariantCulture)).Append("\r\n");
        for (int i = 1; i < lines.Length; i++)
        {
            string name = lines[i].Substring(0, lines[i].IndexOf(':'));
            if (drop.Contains(name) || name.StartsWith("Proxy-", StringComparison.OrdinalIgnoreCase)) continue;
            if (name.Equals("User-Agent", StringComparison.OrdinalIgnoreCase))
                sb.Append("User-Agent: ").Append(WinUA);
            else sb.Append(lines[i]);
            sb.Append("\r\n");
        }
        request.Header = wire.GetBytes(sb.Append("\r\n").ToString());
        return request;
    }

    internal sealed class Session
    {
        private readonly TcpClient client, upstream;
        private readonly Timer timeout;
        private int closed;
        private const int IdleMs = 120000;

        internal Session(TcpClient c, TcpClient server)
        {
            client = c;
            upstream = server;
            timeout = new Timer(delegate { Close(); }, null, 10000, Timeout.Infinite);
        }

        internal void Close()
        {
            if (Interlocked.Exchange(ref closed, 1) != 0) return;
            timeout.Dispose();
            client.Close();
            upstream.Close();
        }

        internal async void Run(TcpListener tcp)
        {
            try
            {
                client.NoDelay = true;
                NetworkStream cs = client.GetStream();
                Request request = null;
                string failure = null;
                try { request = await ReadRequest(cs).ConfigureAwait(false); }
                catch (InvalidDataException) { failure = "400 Bad Request"; }
                catch (NotSupportedException) { failure = "501 Not Implemented"; }
                if (failure != null)
                {
                    Interlocked.Increment(ref rejected);
                    byte[] reject = Encoding.ASCII.GetBytes("HTTP/1.1 " + failure + "\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                    await cs.WriteAsync(reject, 0, reject.Length).ConfigureAwait(false);
                    return;
                }
                if (request == null) return;

                timeout.Change(8000, Timeout.Infinite);
                // Check the concrete address, then connect to that address without a second lookup.
                IPAddress literal;
                IPAddress[] ips = IPAddress.TryParse(request.Host, out literal) ? new IPAddress[] { literal } :
                    await Dns.GetHostAddressesAsync(request.Host).ConfigureAwait(false);
                IPAddress destination = null;
                foreach (IPAddress ip in ips)
                    if (DshAccess.AllowedDestination(ip)) { destination = ip; break; }
                if (destination == null) { Interlocked.Increment(ref rejected); return; }
                if (closed != 0) return;
                await upstream.ConnectAsync(destination, request.Port).ConfigureAwait(false);
                upstream.NoDelay = true;
                await Relay(request).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                if (listener == tcp && closed == 0) error = ex.GetType().Name;
            }
            finally
            {
                Close();
                lock (gate) sessions.Remove(this);
            }
        }

        internal async Task Relay(Request request)
        {
            NetworkStream cs = client.GetStream(), us = upstream.GetStream();
            timeout.Change(IdleMs, Timeout.Infinite);
            if (request.Tunnel)
            {
                byte[] ok = Encoding.ASCII.GetBytes("HTTP/1.1 200 Connection Established\r\n\r\n");
                await cs.WriteAsync(ok, 0, ok.Length).ConfigureAwait(false);
            }
            else await us.WriteAsync(request.Header, 0, request.Header.Length).ConfigureAwait(false);

            long remaining = request.Tunnel ? Int64.MaxValue : request.Length;
            int buffered = (int)Math.Min(remaining, request.Count);
            if (buffered > 0) await us.WriteAsync(request.Buffer, request.Offset, buffered).ConfigureAwait(false);
            Task send = Copy(cs, us, upstream.Client, remaining - buffered);
            Task receive = Copy(us, cs, client.Client, Int64.MaxValue);
            Task first = await Task.WhenAny(send, receive).ConfigureAwait(false);
            // A refused HTTP upload can get an early final response. Only abort
            // on errors or when the complete plain response has already drained.
            if (first.IsFaulted || (!request.Tunnel && first == receive)) Close();
            await Task.WhenAll(send, receive).ConfigureAwait(false);
        }

        private async Task Copy(Stream from, Stream to, Socket destination, long remaining)
        {
            byte[] buffer = new byte[65536];
            while (remaining > 0)
            {
                int n = await from.ReadAsync(buffer, 0, (int)Math.Min(remaining, buffer.Length)).ConfigureAwait(false);
                if (n <= 0) break;
                await to.WriteAsync(buffer, 0, n).ConfigureAwait(false);
                remaining -= n;
                // A large download can have a completely idle upload direction.
                timeout.Change(IdleMs, Timeout.Infinite);
            }
            destination.Shutdown(SocketShutdown.Send);
        }
    }
}
