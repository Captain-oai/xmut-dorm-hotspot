using System;
using System.Runtime.InteropServices;

// Native Wi-Fi status only. No network scans, profile lookup or radio changes.
public static class WifiRadio
{
    private const int RadioStateOpcode = 4; // wlan_intf_opcode_radio_state
    private const int InterfaceBytes = 16 + 2 * 256 + 4; // GUID, WCHAR[256], state
    private const int MaxPhys = 64;
    private const int PhyBytes = 12; // index, software state, hardware state

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("wlanapi.dll", ExactSpelling = true)]
    private static extern int WlanOpenHandle(int version, IntPtr reserved,
        out int negotiated, out IntPtr client);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("wlanapi.dll", ExactSpelling = true)]
    private static extern int WlanEnumInterfaces(IntPtr client, IntPtr reserved, out IntPtr list);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("wlanapi.dll", ExactSpelling = true)]
    private static extern int WlanQueryInterface(IntPtr client, IntPtr interfaceGuid,
        int opcode, IntPtr reserved, out int size, out IntPtr data, IntPtr valueType);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("wlanapi.dll", ExactSpelling = true)]
    private static extern void WlanFreeMemory(IntPtr data);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("wlanapi.dll", ExactSpelling = true)]
    private static extern int WlanCloseHandle(IntPtr client, IntPtr reserved);

    private static string Failure(int code)
    {
        // ERROR_SERVICE_DISABLED / ERROR_SERVICE_NOT_ACTIVE. In particular,
        // access denied cannot establish that the radio is off.
        return code == 1058 || code == 1062 ? "ServiceStopped" : "Unknown";
    }

    // Aggregate across both PHYs and adapters. One usable PHY suffices.
    // Unknown data prevents an "off" diagnosis. If all PHYs are off, favor
    // the actionable software toggle when any PHY only needs that toggle.
    private static string Merge(string current, string next)
    {
        if (current == "On" || next == "On") return "On";
        if (current == "Unknown" || next == "Unknown") return "Unknown";
        if (current == "SoftwareOff" || next == "SoftwareOff") return "SoftwareOff";
        return "HardwareOff";
    }

    private static string ReadRadio(IntPtr data, int bytes)
    {
        if (data == IntPtr.Zero || bytes < 4) return "Unknown";
        int count = Marshal.ReadInt32(data);
        if (count < 1 || count > MaxPhys || bytes < 4 + count * PhyBytes) return "Unknown";
        string state = null;
        for (int i = 0; i < count; i++)
        {
            int offset = 4 + i * PhyBytes;
            int software = Marshal.ReadInt32(data, offset + 4);
            int hardware = Marshal.ReadInt32(data, offset + 8);
            // DOT11_RADIO_STATE: 0 unknown, 1 on, 2 off. Either off blocks a PHY.
            string phy = hardware == 2 ? "HardwareOff" : software == 2 ? "SoftwareOff" :
                hardware == 1 && software == 1 ? "On" : "Unknown";
            state = Merge(state, phy);
        }
        return state;
    }

    private static string Query()
    {
        int negotiated;
        IntPtr client;
        int error = WlanOpenHandle(2, IntPtr.Zero, out negotiated, out client);
        if (error != 0 || client == IntPtr.Zero) return Failure(error);
        IntPtr list = IntPtr.Zero;
        try
        {
            error = WlanEnumInterfaces(client, IntPtr.Zero, out list);
            if (error != 0 || list == IntPtr.Zero) return Failure(error);
            int count = Marshal.ReadInt32(list);
            if (count == 0) return "NoAdapter";
            if (count < 0 || count > 4096) return "Unknown";
            string state = null;
            for (int i = 0; i < count; i++)
            {
                // WLAN_INTERFACE_INFO_LIST starts with two DWORDs. Pass the
                // GUID pointer directly without copying identifiers or names.
                IntPtr id = IntPtr.Add(list, 8 + i * InterfaceBytes);
                IntPtr data = IntPtr.Zero;
                try
                {
                    int bytes;
                    error = WlanQueryInterface(client, id, RadioStateOpcode,
                        IntPtr.Zero, out bytes, out data, IntPtr.Zero);
                    string result = error == 0 ? ReadRadio(data, bytes) : Failure(error);
                    if (result == "ServiceStopped") return result;
                    state = Merge(state, result);
                    if (state == "On") return state;
                }
                finally { if (data != IntPtr.Zero) WlanFreeMemory(data); }
            }
            return state;
        }
        finally
        {
            if (list != IntPtr.Zero) WlanFreeMemory(list);
            WlanCloseHandle(client, IntPtr.Zero);
        }
    }

    public static string GetState()
    {
        try { return Query(); }
        catch (DllNotFoundException) { return "Unknown"; }
        catch (EntryPointNotFoundException) { return "Unknown"; }
        catch (UnauthorizedAccessException) { return "Unknown"; }
    }
}
