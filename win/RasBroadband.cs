using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;

// Queries active Windows RAS sessions only. Never opens a phonebook,
// requests credentials, or initiates/changes a connection.
public static class RasBroadband
{
    private const int BufferTooSmall = 603;
    private const int Connected = 0x2000; // RASCS_Connected

    // Windows SDK Ras.h uses 4-byte packing even on x64. Leave the device
    // name and phonebook path opaque; neither is needed to identify PPPoE.
    [StructLayout(LayoutKind.Sequential, Size = (129 + 260) * 2)]
    private struct UnusedStrings { }

    [StructLayout(LayoutKind.Sequential, Pack = 4, CharSet = CharSet.Unicode)]
    private struct Connection
    {
        public int Size;
        public IntPtr Handle;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 257)] public string Entry;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)] public string DeviceType;
        public UnusedStrings Unused;
        public int SubEntry;
        public Guid EntryId;
        public int Flags;
        public long Luid;
        public Guid CorrelationId;
    }

    // RASCONNSTATUSW (Windows 7+). Only the first three DWORDs are used.
    [StructLayout(LayoutKind.Sequential, Pack = 4, Size = 608)]
    private struct Status
    {
        public int Size;
        public int State;
        public int Error;
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("rasapi32.dll", ExactSpelling = true)]
    private static extern int RasEnumConnectionsW([In, Out] Connection[] connections,
        ref int bufferBytes, out int count);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("rasapi32.dll", ExactSpelling = true)]
    private static extern int RasGetConnectStatusW(IntPtr handle, ref Status status);

    private static bool IsBroadband(string deviceType)
    {
        return string.Equals(deviceType, "PPPoE", StringComparison.OrdinalIgnoreCase);
    }

    public static string[] GetNames()
    {
        int size = Marshal.SizeOf(typeof(Connection));
        int capacity = 1;
        // The session count can change between enumeration calls.
        for (int attempt = 0; attempt < 4; attempt++)
        {
            var records = new Connection[capacity];
            records[0].Size = size;
            int bytes = checked(capacity * size);
            int count;
            int result = RasEnumConnectionsW(records, ref bytes, out count);
            if (result == BufferTooSmall)
            {
                capacity = checked((bytes + size - 1) / size);
                if (capacity < 1) throw new Win32Exception(result);
                continue;
            }
            if (result != 0) throw new Win32Exception(result);

            var names = new List<string>();
            for (int i = 0; i < count; i++)
            {
                Connection item = records[i];
                if (!IsBroadband(item.DeviceType) || string.IsNullOrWhiteSpace(item.Entry)) continue;
                var status = new Status { Size = Marshal.SizeOf(typeof(Status)) };
                result = RasGetConnectStatusW(item.Handle, ref status);
                // A handle can disappear between enumeration and this query.
                if (result == 6 || result == 601 || result == 606 || result == 668) continue;
                if (result != 0) throw new Win32Exception(result);
                if (status.State == Connected && status.Error == 0) names.Add(item.Entry);
            }
            return names.ToArray();
        }
        throw new Win32Exception(BufferTooSmall);
    }
}
