// SPDX-License-Identifier: MIT
// Original implementation for this project. QR Code Model 2, byte mode, level L.
// Both chosen versions have equal-sized RS blocks and 8-bit byte counts.
using System;
using System.Text;

public static class WifiQr
{
    private static readonly Encoding Utf8 = new UTF8Encoding(false, true);

    public static bool[,] Encode(string ssid, string password)
    {
        if (String.IsNullOrWhiteSpace(ssid) || Utf8.GetByteCount(ssid) > 32)
            throw new ArgumentException("Expected a 1-32 byte SSID.", "ssid");
        foreach (char c in ssid)
            if (Char.IsControl(c)) throw new ArgumentException("Invalid SSID.", "ssid");
        if (password == null || password.Length < 8 || password.Length > 63)
            throw new ArgumentException("Expected an 8-63 character WPA passphrase.", "password");
        foreach (char c in password)
            if (c < ' ' || c > '~') throw new ArgumentException("Expected printable ASCII.", "password");

        string payload = "WIFI:T:WPA;S:" + Escape(ssid) + ";P:" + Escape(password) + ";;";
        byte[] data = Utf8.GetBytes(payload);
        bool eci = data.Length != payload.Length;
        try { return new Symbol(data, eci).Render(); }
        finally { Array.Clear(data, 0, data.Length); }
    }

    private static string Escape(string value)
    {
        var s = new StringBuilder();
        foreach (char c in value)
        {
            if (c == '\\' || c == '"' || c == ';' || c == ',' || c == ':') s.Append('\\');
            s.Append(c);
        }
        return s.ToString();
    }

    private sealed class Symbol
    {
        private readonly int size;
        private readonly bool[,] reserved;
        private readonly bool[,] modules;

        internal Symbol(byte[] data, bool eci)
        {
            // Mode + byte count + terminator = 16 bits, UTF-8 ECI adds 12.
            int bits = data.Length * 8 + 16 + (eci ? 12 : 0);
            if (bits > 232 * 8) throw new ArgumentException("Wi-Fi payload too large.");
            bool small = bits <= 108 * 8;
            int version = small ? 5 : 9;
            size = 17 + 4 * version;
            reserved = new bool[size, size];
            modules = new bool[size, size];
            Layout(version);
            byte[] bytes = Codewords(data, eci, small ? 1 : 2, small ? 108 : 116, small ? 26 : 30);
            Place(bytes);
        }

        private static void WriteBits(byte[] bytes, ref int pos, int value, int width)
        {
            for (int i = width - 1; i >= 0; i--, pos++)
                bytes[pos / 8] |= (byte)(((value >> i) & 1) << (7 - pos % 8));
        }

        // GF(256) with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1.
        private static byte Product(int a, int b)
        {
            int result = 0;
            while (b != 0)
            {
                if ((b & 1) != 0) result ^= a;
                b >>= 1;
                a <<= 1;
                if (a >= 256) a ^= 0x11D;
            }
            return (byte)result;
        }

        private static byte[] Codewords(byte[] data, bool eci, int blocks, int count, int parity)
        {
            int pos = 0;
            byte[] bytes = new byte[blocks * count];
            if (eci)
            {
                WriteBits(bytes, ref pos, 7, 4);
                WriteBits(bytes, ref pos, 26, 8); // UTF-8
            }
            WriteBits(bytes, ref pos, 4, 4); // byte mode
            WriteBits(bytes, ref pos, data.Length, 8);
            foreach (byte b in data) WriteBits(bytes, ref pos, b, 8);
            int firstPad = (pos + 4 + 7) / 8; // terminator and zero bit padding
            for (int i = firstPad; i < bytes.Length; i++)
                bytes[i] = (byte)((i - firstPad) % 2 == 0 ? 0xEC : 0x11);

            // Build the monic Reed-Solomon generator with successive powers of 2 as roots.
            byte[] divisor = new byte[parity + 1];
            divisor[0] = 1;
            byte root = 1;
            for (int i = 0; i < parity; i++)
            {
                for (int j = i + 1; j > 0; j--) divisor[j] ^= Product(root, divisor[j - 1]);
                root = Product(root, 2);
            }
            byte[] output = new byte[(count + parity) * blocks];
            for (int b = 0; b < blocks; b++)
            {
                byte[] work = new byte[count + parity];
                Array.Copy(bytes, b * count, work, 0, count);
                for (int i = 0; i < count; i++)
                {
                    output[i * blocks + b] = bytes[b * count + i];
                    byte factor = work[i];
                    for (int j = 1; j <= parity; j++) work[i + j] ^= Product(factor, divisor[j]);
                }
                for (int i = count; i < work.Length; i++) output[i * blocks + b] = work[i];
            }
            return output;
        }

        // Matrix indexing throughout is [row,column], true means dark. No quiet zone.
        private void Mark(int row, int col, bool dark)
        {
            reserved[row, col] = true;
            modules[row, col] = dark;
        }

        private void Square(int row, int col, int radius)
        {
            for (int y = Math.Max(0, row - radius); y <= Math.Min(size - 1, row + radius); y++)
                for (int x = Math.Max(0, col - radius); x <= Math.Min(size - 1, col + radius); x++)
                {
                    int ring = Math.Max(Math.Abs(y - row), Math.Abs(x - col));
                    Mark(y, x, radius == 4 ? ring <= 1 || ring == 3 : ring != 1);
                }
        }

        private static int WithCheckBits(int value, int width, int polynomial)
        {
            int check = value << width;
            for (int i = width + 5; i >= width; i--)
                if ((check & (1 << i)) != 0) check ^= polynomial << (i - width);
            return (value << width) | check;
        }

        private void Layout(int version)
        {
            for (int i = 0; i < size; i++)
            {
                Mark(6, i, (i & 1) == 0);
                Mark(i, 6, (i & 1) == 0);
            }
            Square(3, 3, 4);
            Square(3, size - 4, 4);
            Square(size - 4, 3, 4);
            Square(size - 7, size - 7, 2);
            if (version == 9)
            {
                // Alignment centres 6,26,46 except the three finders.
                Square(26, 6, 2);
                Square(6, 26, 2);
                Square(26, 26, 2);
                Square(26, 46, 2);
                Square(46, 26, 2);
                int code = WithCheckBits(version, 12, 0x1F25);
                for (int i = 0; i < 18; i++)
                {
                    bool dark = ((code >> i) & 1) != 0;
                    Mark(i / 3, size - 11 + i % 3, dark);
                    Mark(size - 11 + i % 3, i / 3, dark);
                }
            }
            Format(0); // reserve both copies
            Mark(size - 8, 8, true);
        }

        private void Format(int mask)
        {
            int bits = WithCheckBits(8 | mask, 10, 0x537) ^ 0x5412; // L = 01
            for (int i = 0; i < 15; i++)
            {
                bool dark = ((bits >> i) & 1) != 0;
                if (i < 8) Mark(i < 6 ? i : i + 1, 8, dark);
                else Mark(8, i == 8 ? 7 : 14 - i, dark);
                if (i < 8) Mark(8, size - 1 - i, dark);
                else Mark(size - 15 + i, 8, dark);
            }
        }

        private void Place(byte[] bytes)
        {
            int pos = 0;
            bool up = true;
            for (int right = size - 1; right > 0; right -= 2)
            {
                if (right == 6) right--; // skip timing column
                for (int step = 0; step < size; step++)
                {
                    int y = up ? size - 1 - step : step;
                    for (int x = right; x >= right - 1; x--)
                    {
                        if (reserved[y, x]) continue;
                        if (pos < 8 * bytes.Length)
                            modules[y, x] = ((bytes[pos / 8] >> (7 - pos % 8)) & 1) != 0;
                        pos++;
                    }
                }
                up = !up;
            }
            if (pos != bytes.Length * 8 + (size == 37 ? 7 : 0))
                throw new InvalidOperationException("QR layout size mismatch.");
        }

        private static bool Flip(int index, int row, int col)
        {
            int product = row * col;
            switch (index)
            {
                case 0: return (row + col) % 2 == 0;
                case 1: return row % 2 == 0;
                case 2: return col % 3 == 0;
                case 3: return (row + col) % 3 == 0;
                case 4: return (row / 2 + col / 3) % 2 == 0;
                case 5: return product % 2 + product % 3 == 0;
                case 6: return (product % 2 + product % 3) % 2 == 0;
                default: return ((row + col) % 2 + product % 3) % 2 == 0;
            }
        }

        private int Penalty(bool[,] m)
        {
            // Penalize long runs, finder-like sequences, solid squares and uneven density.
            int score = 0, dark = 0;
            for (int direction = 0; direction < 2; direction++)
                for (int i = 0; i < size; i++)
                {
                    int run = 0, window = 0;
                    bool prev = false;
                    for (int j = 0; j < size; j++)
                    {
                        bool bit = direction == 0 ? m[i, j] : m[j, i];
                        run = bit == prev ? run + 1 : 1;
                        prev = bit;
                        if (run >= 5) score += run == 5 ? 3 : 1;
                        window = ((window << 1) | (bit ? 1 : 0)) & 2047;
                        if (j >= 10 && (window == 0x05D || window == 0x5D0)) score += 40;
                        if (direction != 0) continue;
                        if (bit) dark++;
                        if (i > 0 && j > 0 && bit == m[i - 1, j] && bit == m[i, j - 1] && bit == m[i - 1, j - 1])
                            score += 3;
                    }
                }
            return score + 10 * (Math.Abs(2 * dark - m.Length) * 10 / m.Length);
        }

        internal bool[,] Render()
        {
            int best = Int32.MaxValue;
            bool[,] result = null;
            for (int mask = 0; mask < 8; mask++)
            {
                Format(mask);
                bool[,] m = (bool[,])modules.Clone();
                for (int y = 0; y < size; y++)
                    for (int x = 0; x < size; x++)
                        if (!reserved[y, x] && Flip(mask, y, x)) m[y, x] = !m[y, x];
                int score = Penalty(m);
                if (score < best) { best = score; result = m; }
            }
            return result;
        }
    }
}
