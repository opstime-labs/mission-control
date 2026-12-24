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

    [LibraryImport("sensor_hal", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    internal static partial int read_sensor_frame(string devicePath, uint seq, out SensorFrame outFrame);

    [LibraryImport("sensor_hal")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial int sensor_frame_to_json(in SensorFrame frame, Span<byte> json, nuint jsonSize);

    // The frame as UTF-8 JSON, written by the C library (cJSON). Null if the library refuses.
    internal static byte[]? ToJson(in SensorFrame frame)
    {
        Span<byte> buffer = stackalloc byte[256];
        int length = sensor_frame_to_json(in frame, buffer, (nuint)buffer.Length);
        return length < 0 ? null : buffer[..length].ToArray();
    }
}
