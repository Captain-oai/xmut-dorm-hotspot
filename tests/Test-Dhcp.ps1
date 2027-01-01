#Requires -Version 5.1
# Run in a fresh PowerShell process. No DHCP worker, sockets or admin privileges.
$ErrorActionPreference = 'Stop'
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '..\win\DhcpSrv.cs')
$tests = @'
public static class OfflineDhcpTests
{
    const int Index = 7;
    static readonly IPAddress Any = IPAddress.Any, Gateway = Ip(1);
    static readonly string[] Dns = { "192.0.2.53", "198.51.100.53" };
    static DateTime now = DateTime.UtcNow;
    static DshDhcp.Protocol state;
    static IPEndPoint target;
    static int checks;
    static IPAddress Ip(int n) { return new IPAddress(new byte[] { 192, 168, 137, (byte)n }); }
    static void Check(bool ok, string label)
    {
        if (!ok) throw new Exception("DHCP test failed: " + label);
        checks++;
    }

    static byte[] Request(int type, int id, IPAddress want = null, IPAddress server = null,
                          IPAddress ci = null, byte[] clientId = null)
    {
        var b = new List<byte>(new byte[240]);
        b[0] = 1; b[1] = 1; b[2] = 6; b[7] = 77;
        b[28] = 2; b[32] = (byte)(id >> 8); b[33] = (byte)id;
        if (ci != null) for (int j = 0; j < 4; j++) b[j + 12] = ci.GetAddressBytes()[j];
        b.AddRange(new byte[] { 53, 1, (byte)type });
        b[236] = 99; b[237] = 130; b[238] = 83; b[239] = 99;
        if (want != null) { b.Add(50); b.Add(4); b.AddRange(want.GetAddressBytes()); }
        if (server != null) { b.Add(54); b.Add(4); b.AddRange(server.GetAddressBytes()); }
        if (clientId != null) { b.Add(61); b.Add((byte)clientId.Length); b.AddRange(clientId); }
        b.Add(255);
        return b.ToArray();
    }

    static byte[] Receive(byte[] req, int index = Index, IPAddress source = null, int port = 68, IPAddress dest = null)
    {
        return state.Process(req, req.Length, index, dest ?? IPAddress.Broadcast,
            new IPEndPoint(source ?? Any, port), now, out target);
    }

    static string Option(byte[] r, int code)
    {
        for (int i = 240; r[i] != 255; i += 2 + r[i+1])
            if (r[i] == code) return BitConverter.ToString(r, i+2, r[i+1]);
        return null;
    }

    static void CheckReplyTarget(byte[] packet, IPAddress address)
    {
        Check(target.Port == 68 && target.Address.Equals(address), "DHCP client endpoint");
        Check(state.InterfaceIndex == Index, "originating interface");
        int calls = 0;
        int sent = DshDhcp.InterfaceSender.WithMessage(state.InterfaceIndex, packet, target,
            delegate(ref DshDhcp.InterfaceSender.Message msg) {
                calls++;
                Check(Marshal.SizeOf(msg) == (IntPtr.Size == 8 ? 56 : 28) && msg.Count == 1 &&
                    msg.DestinationLength == 16 && msg.Flags == 0, "native WSAMSG layout");
                var dest = new byte[4];
                Marshal.Copy(IntPtr.Add(msg.Destination, 4), dest, 0, 4);
                Check(Marshal.ReadInt16(msg.Destination) == 2 && Marshal.ReadByte(msg.Destination, 2) == 0 &&
                    Marshal.ReadByte(msg.Destination, 3) == 68 && address.Equals(new IPAddress(dest)),
                    "SOCKADDR_IN destination and network order port");
                var control = msg.Control.Data;
                int header = IntPtr.Size == 8 ? 16 : 12;
                Check(msg.Control.Length == header + 8 && Marshal.ReadIntPtr(control).ToInt64() == header + 8 &&
                    Marshal.ReadInt32(control, header - 8) == 0 && Marshal.ReadInt32(control, header - 4) == 19,
                    "WSACMSGHDR IPv4 IP_PKTINFO");
                var source = new byte[4];
                Marshal.Copy(IntPtr.Add(control, header), source, 0, 4);
                Check(Gateway.Equals(new IPAddress(source)) && Marshal.ReadInt32(control, header + 4) == Index,
                    "IN_PKTINFO forces gateway source and exact interface index");
                Check(Marshal.ReadInt32(msg.Buffers) == packet.Length, "WSABUF length");
                var actual = new byte[packet.Length];
                Marshal.Copy(Marshal.ReadIntPtr(msg.Buffers, IntPtr.Size), actual, 0, actual.Length);
                Check(BitConverter.ToString(actual) == BitConverter.ToString(packet), "unchanged payload");
                return actual.Length;
            });
        Check(calls == 1 && sent == packet.Length, "exactly one scoped datagram");
    }

    static void CheckBroadcast(byte[] reply, byte kind, byte bit, byte host)
    {
        CheckReplyTarget(reply, IPAddress.Broadcast);
        Check(reply[242] == kind && reply[10] == bit && reply[11] == 0, "reply type and client B flag");
        Check(BitConverter.ToUInt32(reply,12) == 0 && BitConverter.ToUInt32(reply,20) == 0 &&
            BitConverter.ToUInt32(reply,24) == 0, "no client, boot server or relay address");
        Check(host == 0 ? BitConverter.ToUInt32(reply,16) == 0 :
            BitConverter.ToString(reply,16,4) == BitConverter.ToString(Ip(host).GetAddressBytes()), "yiaddr");
    }

    static void RejectConfig(string dir, int index, int mtu, params string[] dns)
    {
        try { new DshDhcp.Protocol(dir, index, mtu, dns, now); }
        catch (ArgumentException) { checks++; return; }
        throw new Exception("Invalid configuration accepted");
    }

    static void RejectSnapshot(string dir, string reason)
    {
        try { new DshDhcp.Protocol(dir, Index, 0, Dns, now); }
        catch (InvalidOperationException e) { Check(e.Message == reason, "specific snapshot failure"); return; }
        throw new Exception("Unsafe lease snapshot accepted");
    }

    static void CheckClockRollback(string dir, int host, int seconds)
    {
        var original = state;
        DateTime issued = now;
        now = issued.AddSeconds(-300);
        state = new DshDhcp.Protocol(dir, Index, 0, Dns, now);
        now = now.AddTicks(-1);
        RejectSnapshot(dir, "lease-invalid");
        now = issued.AddSeconds(seconds).AddTicks(-1);
        Check(Receive(Request(1,90,Ip(host)))[19] != host, "rollback must not shorten expiry");
        now = now.AddTicks(1);
        Check(Receive(Request(1,91,Ip(host)))[19] == host, "rollback preserves original expiry");
        now = issued;
        state = original;
    }

    static bool NoTempFiles(string dir)
    {
        // Windows filter drivers may briefly list a delete-pending entry.
        return SpinWait.SpinUntil(delegate { return Directory.GetFiles(dir, "*.tmp").Length == 0; }, 2000);
    }

    public static int Run(string dir)
    {
        string path = Path.Combine(dir, "leases.txt");
        RejectConfig(dir, 0, 1480, Dns);
        RejectConfig(dir, Index, 575, Dns);
        RejectConfig(dir, Index, 1501, Dns);
        RejectConfig(dir, Index, 0);
        RejectConfig(dir, Index, 0, "::1");
        RejectConfig(dir, Index, 0, "127.0.0.1");
        RejectConfig(dir, Index, 0, "192.0.2.3", "192.0.2.4", "192.0.2.5");
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        bool blocked = false;
        try {
            DshDhcp.InterfaceSender.WithMessage(0, new byte[1], new IPEndPoint(IPAddress.Broadcast, 68),
                delegate { throw new Exception("unscoped message reached dispatch"); });
        }
        catch (ArgumentOutOfRangeException) { blocked = true; }
        Check(blocked, "never send without an interface");
        foreach (byte bit in new byte[] { 0, 0x80 })
        {
            // INIT-REBOOT after a different subnet. An old mask can make
            // 192.168.137.255 unreachable, so NAK must use 255.255.255.255.
            var old = Request(3, 83, IPAddress.Parse("192.0.2.25"), clientId:new byte[] {1,2,3});
            old[10] = bit;
            Check(Receive(old, index:Index+1) == null && target == null, "no NAK on other interface");
            var negative = Receive(old);
            CheckBroadcast(negative, 6, bit, 0);
            Check(negative[7] == 77 && negative[33] == 83 && Option(negative,61) == "01-02-03" &&
                Option(negative,54) == "C0-A8-89-01" && Option(negative,51) == null &&
                Option(negative,1) == null && Option(negative,3) == null && Option(negative,6) == null,
                "NAK identifies transaction and server without lease or network options");
        }
        byte[] discover = Request(1, 1, Ip(23));
        Check(Receive(discover, 9) == null && Receive(discover, 0) == null, "wrong or absent interface");
        Check(Receive(discover, port:67) == null, "relay source port");
        Check(Receive(discover, dest:Ip(55)) == null, "unrelated destination");
        Check(Receive(discover, source:IPAddress.Parse("192.0.2.88")) == null, "foreign source");
        byte[] bad = Request(1, 2); bad[236] = 1;
        Check(Receive(bad) == null, "invalid cookie");
        bad = Request(1, 2); bad[24] = 1;
        Check(Receive(bad) == null, "relay agent");
        bad = Request(1, 2); bad[241] = 8;
        Check(Receive(bad) == null, "overrun");
        bad = Request(1, 2); bad[243] = 0;
        Check(Receive(bad) == null, "missing end marker");
        var offer = Receive(discover);
        Check(offer[0] == 2 && offer[7] == 77 && offer[19] == 23 && Option(offer,53) == "02", "offer");
        CheckBroadcast(offer, 2, 0, 23);
        var discoverB = Request(1, 1, Ip(23)); discoverB[10] = 0x80;
        CheckBroadcast(Receive(discoverB, dest:Ip(255)), 2, 0x80, 23);
        var io = new DshDhcp.DatagramGuard(state);
        int sent = 0;
        io.Send(delegate { throw new SocketException((int)SocketError.HostUnreachable); }, offer, target);
        io.Send(delegate(byte[] b, EndPoint to) { sent++; return b.Length; }, Receive(discover), target);
        Check(sent == 1 && state.Stats().Contains("transient=1"), "valid reply after transient send error");
        bool fatal = false;
        try { io.Send(delegate { throw new SocketException((int)SocketError.NotSocket); }, offer, target); }
        catch (SocketException ex) { fatal = ex.SocketErrorCode == SocketError.NotSocket; }
        Check(fatal, "fatal send error surfaces to worker");
        var down = new SocketException((int)SocketError.NetworkDown);
        Check(io.Recover(down), "allow a transient interruption");
        io.Success();
        int retries = 0;
        while (retries < 16 && io.Recover(down)) retries++;
        Check(retries == 7, "persistent network loss escapes retry loop");
        Check(Option(offer,54) == "C0-A8-89-01" && Option(offer,26) == "05-C8", "server and MTU");
        Check(Option(offer,6) == "C0-00-02-35-C6-33-64-35", "two DNS servers");
        Check(Receive(Request(1,2,Ip(23)))[19] != 23 && !File.Exists(path), "temporary reservation");
        Check(Receive(Request(3,1,Ip(23),Ip(5))) == null, "other server selected");
        Check(Receive(Request(3,1,null,Gateway)) == null, "missing requested address");
        var nak = Receive(Request(3,1,Ip(80),Gateway));
        Check(Option(nak,53) == "06" && nak[19] == 0 && Option(nak,51) == null, "never ACK another IP");
        // A v1.0.2 snapshot can be empty after the last release. A lock on that
        // file must not turn an unsuccessful commit into a one-hour ACK.
        using (File.Open(path, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            RejectSnapshot(dir, "lease-unavailable");
            Check(Receive(Request(3,1,Ip(23),Gateway)) == null, "no ACK on failed persistence");
            Check(Receive(Request(1,2,Ip(23)))[19] != 23, "pending reservation survives commit failure");
        }
        var ack = Receive(Request(3,1,Ip(23),Gateway));
        Check(Option(ack,53) == "05" && Option(ack,51) == "00-00-0E-10" && ack[19] == 23, "one hour ACK");
        CheckBroadcast(ack, 5, 0, 23);
        var selectB = Request(3,1,Ip(23),Gateway); selectB[10] = 0x80;
        CheckBroadcast(Receive(selectB), 5, 0x80, 23);
        CheckBroadcast(Receive(Request(3,1,ci:Ip(24)), source:Ip(24), dest:Gateway), 6, 0, 0);
        Check(state.Error == "" && NoTempFiles(dir), "write recovery and temp cleanup");
        var opaque = new byte[] { 2,0,0,0,0,1 };
        Check(Receive(Request(1,2,Ip(23),clientId:opaque))[19] != 23, "client ID distinct from raw MAC");
        Check(Receive(Request(3,2,Ip(23),Gateway))[19] == 0, "occupied address cannot be confirmed");
        string[] lines = File.ReadAllLines(path);
        Check(lines.Length == 2 && !lines[1].Contains("02-00-00-00-00-01"), "only hashed confirmed leases persisted");
        CheckClockRollback(dir, 23, 3600);

        // A truncated file and a legitimate legacy release have the same
        // contents. Retain it until any possible lease could have expired.
        File.WriteAllBytes(path, new byte[0]);
        RejectSnapshot(dir, "lease-empty-recent");
        Check(new FileInfo(path).Length == 0, "empty snapshot preserved");
        File.SetLastWriteTimeUtc(path, now.AddHours(-2));
        new DshDhcp.Protocol(dir, Index, 0, Dns, now);
        Check(new FileInfo(path).Length == 0, "legacy empty snapshot accepted after lease window");
        File.WriteAllLines(path, lines);
        File.AppendAllText(path, "02-00-00-00-00-02 192.168.137.20\r\njunk\r\n");
        RejectSnapshot(dir, "lease-invalid");
        Check(File.ReadAllText(path).Contains("junk"), "damaged snapshot retained");
        File.WriteAllText(path, lines[0] + "\r\n" + lines[1].Replace(" 23 ", " 24 ") + "\r\n");
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllLines(path, new string[] { lines[1], lines[1] });
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllText(path, lines[1].Split(' ')[0] + " 23 " + now.AddHours(5).Ticks + "\r\n");
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllText(path, lines[1] + "\r\ngarbage\r\n");
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllText(path, lines[1].Substring(0, lines[1].Length - 2));
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllText(path, lines[1] + "\r\n"); // legacy snapshot, no checksum
        state = new DshDhcp.Protocol(dir, Index, 0, new string[] { Dns[0] }, now);
        Check(Receive(Request(3,2,Ip(20))) == null, "ignore unconfirmed INIT-REBOOT");
        Check(Receive(Request(3,1,Ip(23)))[19] == 23, "confirmed lease survives reload");
        now = now.AddMinutes(30);
        var renew = Receive(Request(3,1,ci:Ip(23)), source:Ip(23), dest:Gateway);
        Check(Option(renew,53) == "05" && target.Address.Equals(Ip(23)), "unicast renewal");
        CheckReplyTarget(renew, Ip(23));
        string clientIp = BitConverter.ToString(Ip(23).GetAddressBytes());
        Check(BitConverter.ToString(renew,12,4) == clientIp && BitConverter.ToString(renew,16,4) == clientIp,
            "renewal ciaddr and yiaddr");
        Check(Receive(Request(8,2,ci:Ip(23)),source:Ip(24)) == null, "mismatched INFORM source");
        var inform = Receive(Request(8,2,ci:Ip(23)), source:Ip(23));
        Check(inform[19] == 0 && Option(inform,51) == null && target.Address.Equals(Ip(23)), "INFORM no lease");
        Check(Option(inform,6) == "C0-00-02-35" && Option(inform,26) == null, "single DNS, omit MTU");
        Check(Receive(Request(7,2,server:Gateway,ci:Ip(23)), source:Ip(23)) == null, "foreign release silent");
        now = now.AddMinutes(32);
        Check(Receive(Request(1,3,Ip(23)))[19] != 23, "renewal extends and INFORM/foreign release cannot take lease");
        Check(Receive(Request(7,1,server:Gateway,ci:Ip(23)), source:Ip(23)) == null, "release silent");
        Check(Receive(Request(1,4,Ip(23)))[19] == 23 && File.ReadAllLines(path).Length == 1, "released slot reusable");
        Receive(Request(3,4,Ip(23),Gateway));
        now = now.AddSeconds(3601);
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(1,5,Ip(23)))[19] == 23, "expired lease ignored on reload");
        Receive(Request(3,5,Ip(23),Gateway));
        now = now.AddSeconds(3601);
        Check(Receive(Request(1,6,Ip(23)))[19] == 23, "expired lease reused at runtime");
        var clientId = new byte[255]; clientId[0] = 1;
        var largest = Receive(Request(1,7,clientId:clientId));
        Check(Option(largest,61) == BitConverter.ToString(clientId) && Option(largest,26) != null, "maximum client ID");
        now = now.AddSeconds(61);

        var hosts = new byte[180];
        System.Threading.Tasks.Parallel.For(0, hosts.Length, delegate(int i) {
            IPEndPoint local;
            byte[] p = Request(1, 1000+i, Ip(20));
            var r = state.Process(p, p.Length, Index, IPAddress.Broadcast, new IPEndPoint(Any,68), now, out local);
            hosts[i] = r[19];
        });
        Check(new HashSet<byte>(hosts).Count == hosts.Length && Receive(Request(1,9)) == null, "atomic full pool");
        now = now.AddSeconds(61);
        Check(Receive(Request(1,9))[19] == 20, "expired offers reclaimed");
        state = new DshDhcp.Protocol(dir, Index, 0, new string[] { Gateway.ToString() }, now);
        Check(Option(Receive(Request(1,9)),6) == "C0-A8-89-01", "optional hotspot DNS relay");

        // DECLINE applies to the confirmed lease only. Ignore unrelated reports.
        var decline = Request(4,9,Ip(20),Gateway);
        Check(Receive(decline) == null && Receive(Request(3,9,Ip(20),Gateway))[19] == 20, "unconfirmed offer cannot be declined");
        Receive(Request(4,10,Ip(20),Gateway));
        Receive(Request(4,9,Ip(20),Ip(5)));
        Receive(Request(4,9,Ip(20)));
        Receive(Request(4,9,Ip(21),Gateway));
        Receive(Request(4,9,Ip(20),Gateway,Ip(20)), source:Ip(20));
        Receive(decline, source:Ip(22));
        Receive(decline, index:Index+1);
        Check(Receive(Request(3,9,Ip(20)))[19] == 20, "invalid reports leave lease intact");
        Check(Receive(decline) == null, "confirmed DECLINE silent");
        CheckClockRollback(dir, 20, 600);
        now = now.AddSeconds(20);
        Check(Receive(Request(1,9,Ip(20)))[19] == 21, "client gets another address after conflict");
        Check(Receive(Request(1,10,Ip(20)))[19] == 22, "other clients cannot take the conflicting address");
        Receive(Request(3,9,Ip(21),Gateway));
        Receive(decline);
        Check(Receive(Request(3,9,Ip(21)))[19] == 21, "late DECLINE cannot revoke replacement");
        Receive(Request(4,9,Ip(21),Gateway));
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(1,11,Ip(20)))[19] == 22, "both conflicts survive restart");
        now = now.AddSeconds(580);
        Check(Receive(Request(1,12,Ip(21)))[19] == 20, "first conflict expires separately after ten minutes");
        now = now.AddSeconds(20);
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(1,13,Ip(21)))[19] == 21, "expired conflict ignored on reload");
        string snapshot = File.ReadAllText(path);
        using (File.Open(path, FileMode.Open, FileAccess.Read, FileShare.None))
        {
            bool stopped = false;
            for (int i = 0; i < 10; i++)
            {
                try { Check(Receive(Request(3,13,Ip(21),Gateway)) == null, "never confirm an uncommitted lease"); }
                catch (IOException) { stopped = true; break; }
            }
            Check(stopped && state.Error.StartsWith("lease-"), "persistent write failure reported");
        }
        Check(File.ReadAllText(path) == snapshot && NoTempFiles(dir),
            "prior snapshot intact after repeated write failures");

        // A locked leases.txt must not resurrect an acknowledged lease after
        // a DECLINE. One lease will expire during quarantine, another after it.
        string declines = Path.Combine(dir, "leases.declines.txt");
        Check(!File.Exists(declines), "normal saves need no fallback");
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Receive(Request(1,14,Ip(23)));
        Check(Receive(Request(3,14,Ip(23),Gateway))[19] == 23, "lease before failed DECLINE save");
        now = now.AddSeconds(3540);
        Receive(Request(1,15,Ip(24)));
        Receive(Request(3,15,Ip(24),Gateway));
        Receive(Request(1,16,Ip(25)));
        Receive(Request(3,16,Ip(25),Gateway));
        snapshot = File.ReadAllText(path);
        using (File.Open(path, FileMode.Open, FileAccess.Read, FileShare.None))
        {
            Check(Receive(Request(4,14,Ip(23),Gateway)) == null && state.Error.StartsWith("lease-"),
                "failed DECLINE save visible and silent");
            Check(Receive(Request(1,14,Ip(23)))[19] != 23, "conflict retained in memory");
            now = now.AddSeconds(5);
            Receive(Request(4,14,Ip(23),Gateway)); // duplicate must not extend quarantine
            for (int i = 0; i < 6; i++) Receive(Request(3,16,Ip(25)));
            bool stopped = false;
            try { Receive(Request(4,15,Ip(24),Gateway)); }
            catch (IOException) { stopped = true; }
            Check(stopped, "eighth failed write stops worker after recording second conflict");
            RejectSnapshot(dir, "lease-unavailable");
        }
        Check(File.ReadAllText(path) == snapshot, "locked lease snapshot preserved");
        string[] fallback = File.ReadAllLines(declines);
        Check(fallback.Length == 3 && fallback[1].StartsWith("- 23 ") && fallback[2].StartsWith("- 24 "),
            "only conflicts in fallback");
        File.AppendAllText(declines, "junk\r\n");
        RejectSnapshot(dir, "lease-invalid");
        File.WriteAllLines(declines, fallback);
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(3,14,Ip(23))) == null && Receive(Request(3,15,Ip(24))) == null,
            "restart must not renew either declined lease");
        Check(Receive(Request(1,14,Ip(23)))[19] != 23, "restart must not offer old address to owner");
        Check(Receive(Request(1,16,Ip(26)))[19] == 25, "unrelated lease preserved");
        now = now.AddSeconds(56);
        Check(Receive(Request(1,17,Ip(23)))[19] != 23, "quarantine outlives old lease after restart");
        now = now.AddSeconds(539);
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(1,18,Ip(23)))[19] == 23 && Receive(Request(1,19,Ip(24)))[19] != 24,
            "recovered conflicts expire independently");
        now = now.AddSeconds(5);
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        using (File.Open(path, FileMode.Open, FileAccess.Read, FileShare.None))
            Receive(Request(4,16,Ip(25),Gateway));
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(3,15,Ip(24))) == null, "later failed save must not resurrect a still-unexpired old lease");
        Check(Receive(Request(1,16,Ip(25)))[19] != 25, "later failed save preserves the new conflict");
        Check(Receive(Request(1,20,Ip(24)))[19] == 24, "expired conflict releases the declined lease");
        Check(Receive(Request(3,20,Ip(24),Gateway))[19] == 24, "normal persistence recovers");
        state = new DshDhcp.Protocol(dir, Index, 1480, Dns, now);
        Check(Receive(Request(3,20,Ip(24)))[19] == 24, "expired fallback cannot cancel a newer lease");
        using (File.Open(path, FileMode.Open, FileAccess.Read, FileShare.None))
        using (File.Open(declines, FileMode.Open, FileAccess.Read, FileShare.None))
        {
            bool stopped = false;
            try { Receive(Request(4,20,Ip(24),Gateway)); }
            catch (IOException) { stopped = true; }
            Check(stopped && state.Error.StartsWith("lease-") && NoTempFiles(dir),
                "stop immediately if neither snapshot is writable");
        }
        return checks;
    }
}
'@
Add-Type -TypeDefinition ($source + [Environment]::NewLine + $tests) -Language CSharp
$folder = Join-Path ([System.IO.Path]::GetTempPath()) ('dhcp-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $folder
try {
    $count = [OfflineDhcpTests]::Run($folder)
    Write-Output "DHCP offline checks passed ($count)"
}
finally {
    $declines = Join-Path $folder 'leases.declines.txt'
    if (Test-Path -LiteralPath $declines -PathType Leaf) { Remove-Item -LiteralPath $declines -Force }
    $lease = Join-Path $folder 'leases.txt'
    if (Test-Path -LiteralPath $lease -PathType Leaf) { Remove-Item -LiteralPath $lease -Force }
    # File.Replace can leave a delete-pending entry briefly on some filter drivers.
    for ($attempt = 0; $attempt -lt 20 -and (Test-Path -LiteralPath $folder); $attempt++) {
        try { [System.IO.Directory]::Delete($folder, $false); break }
        catch [System.IO.IOException] { Start-Sleep -Milliseconds 100 }
    }
    if (Test-Path -LiteralPath $folder) { Write-Warning 'Temporary test directory retained, no recursive cleanup.' }
}
