using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;

namespace MissionControl.Api;

[StructLayout(LayoutKind.Sequential)]
internal readonly struct SensorFrame
{
    public readonly uint SequenceId;
    public readonly int TemperatureMc;
    public readonly ushort BusVoltageMv;
    public readonly byte HardwarePresent;
}

internal static partial class NativeSensorHal
{
    static NativeSensorHal()
    {
        NativeLibrary.SetDllImportResolver(typeof(NativeSensorHal).Assembly, ResolveNativeLibrary);
    }

    private static IntPtr ResolveNativeLibrary(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (libraryName == "sensor_hal")
        {
            string libPath = Path.Combine(AppContext.BaseDirectory, "libsensor_hal.so");
            if (File.Exists(libPath) && NativeLibrary.TryLoad(libPath, out IntPtr handle))
            {
                return handle;
            }
        }

        return IntPtr.Zero;
    }

    // LibraryImport avoids runtime marshaling overhead and supports Native AOT
    [LibraryImport("sensor_hal", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    internal static partial int read_sensor_frame(string devicePath, uint seq, out SensorFrame outFrame);

    [LibraryImport("sensor_hal")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial int sensor_frame_to_json(in SensorFrame frame, Span<byte> json, nuint jsonSize);

    // One reading as UTF-8 JSON, written by the C library (cJSON). Null if the library reports an error.
    internal static byte[]? ReadJson(string devicePath, uint seq, int bufferSize = 256)
    {
        byte[] buffer = new byte[bufferSize];
        int length = read_sensor_frame(devicePath, seq, out SensorFrame frame) == 0
            ? sensor_frame_to_json(in frame, buffer, (nuint)buffer.Length)
            : -1;
        return length < 0 ? null : buffer[..length];
    }
}
