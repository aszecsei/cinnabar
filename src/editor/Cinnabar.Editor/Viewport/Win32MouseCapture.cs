using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Threading;
using Avalonia.VisualTree;

namespace Cinnabar.Editor.Viewport;

/// <summary>
/// The Game view's hold on the mouse on Windows (see docs/core/input.md#mouse-lock): the cursor hidden and clipped to
/// the pixel at the view's centre, and the mouse's raw motion read from WM_INPUT, unaccelerated and in the mouse's own
/// counts, as the game's own window reads it. Its window's procedure gets a hook while the view is in it. Reports come
/// many times a frame from a fast mouse, so the hook adds them up and gives them once at the input's priority. A device
/// that reports where it is, such as a remote desktop's, moves nothing.
/// </summary>
sealed partial class Win32MouseCapture : IMouseCaptureSource, IDisposable
{
    const uint WM_INPUT = 0x00FF;
    const uint RID_INPUT = 0x10000003;
    const uint RIM_TYPEMOUSE = 0;
    const ushort MOUSE_MOVE_ABSOLUTE = 0x01;
    const uint RIDEV_REMOVE = 0x00000001;
    const ushort HID_USAGE_PAGE_GENERIC = 0x01;
    const ushort HID_USAGE_GENERIC_MOUSE = 0x02;

    readonly Control _view;
    readonly TopLevel? _window;
    readonly Win32Properties.CustomWndProcHookCallback _hook;
    Hold? _hold;

    public Win32MouseCapture(Control view)
    {
        _view = view;
        _hook = OnMessage;
        // Only a window of Windows' own has a procedure to hook: the tests' headless one holds no mouse.
        var window = TopLevel.GetTopLevel(view);
        if (window?.TryGetPlatformHandle() is { HandleDescriptor: "HWND" })
        {
            _window = window;
            Win32Properties.AddWndProcHookCallback(window, _hook);
        }
    }

    public IMouseCapture? Begin(Action<int, int> moved)
    {
        if (_hold != null || _window is not WindowBase { IsActive: true } || _window.TryGetPlatformHandle()?.Handle is not { } hwnd || hwnd == 0)
        {
            return null;
        }
        GetCursorPos(out var restore);
        var device = new RawInputDevice { UsagePage = HID_USAGE_PAGE_GENERIC, Usage = HID_USAGE_GENERIC_MOUSE, Target = hwnd };
        if (!RegisterRawInputDevices(in device, 1, (uint)Marshal.SizeOf<RawInputDevice>()))
        {
            return null;
        }
        _hold = new Hold(this, moved, restore, _view.Cursor);
        _view.Cursor = new Cursor(StandardCursorType.None);
        _hold.Reclip();
        return _hold;
    }

    nint OnMessage(nint hwnd, uint message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == WM_INPUT && _hold != null)
        {
            var size = (uint)Marshal.SizeOf<RawMouseInput>();
            if (GetRawInputData(lParam, RID_INPUT, out var input, ref size, (uint)Marshal.SizeOf<RawInputHeader>()) != uint.MaxValue
                && input.Header.Type == RIM_TYPEMOUSE && (input.Flags & MOUSE_MOVE_ABSOLUTE) == 0)
            {
                _hold.Add(input.LastX, input.LastY);
            }
        }
        // Windows frees the input's memory in the default procedure, so the message goes on.
        return 0;
    }

    public void Dispose()
    {
        _hold?.Dispose();
        if (_window != null)
        {
            Win32Properties.RemoveWndProcHookCallback(_window, _hook);
        }
    }

    sealed class Hold(Win32MouseCapture owner, Action<int, int> moved, Point32 restore, Cursor? cursor) : IMouseCapture
    {
        int _dx;
        int _dy;
        bool _posted;

        public void Add(int dx, int dy)
        {
            _dx += dx;
            _dy += dy;
            if (!_posted)
            {
                _posted = true;
                Dispatcher.UIThread.Post(Flush, DispatcherPriority.Input);
            }
        }

        void Flush()
        {
            _posted = false;
            if (owner._hold != this)
            {
                return;
            }
            var (dx, dy) = (_dx, _dy);
            _dx = _dy = 0;
            moved(dx, dy);
        }

        public void Reclip()
        {
            var view = owner._view;
            var centre = view.PointToScreen(new Point(view.Bounds.Width / 2, view.Bounds.Height / 2));
            var clip = new Rect32 { Left = centre.X, Top = centre.Y, Right = centre.X + 1, Bottom = centre.Y + 1 };
            ClipCursor(in clip);
        }

        public void Dispose()
        {
            if (owner._hold != this)
            {
                return;
            }
            Flush();
            owner._hold = null;
            var device = new RawInputDevice { UsagePage = HID_USAGE_PAGE_GENERIC, Usage = HID_USAGE_GENERIC_MOUSE, Flags = RIDEV_REMOVE };
            RegisterRawInputDevices(in device, 1, (uint)Marshal.SizeOf<RawInputDevice>());
            ClipCursor(0);
            SetCursorPos(restore.X, restore.Y);
            owner._view.Cursor = cursor;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct RawInputDevice
    {
        public ushort UsagePage;
        public ushort Usage;
        public uint Flags;
        public nint Target;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct RawInputHeader
    {
        public uint Type;
        public uint Size;
        public nint Device;
        public nint WParam;
    }

    // RAWINPUT with its RAWMOUSE: usFlags, then the buttons' union at the next 4 bytes.
    [StructLayout(LayoutKind.Sequential)]
    struct RawMouseInput
    {
        public RawInputHeader Header;
        public ushort Flags;
        public ushort Padding;
        public uint Buttons;
        public uint RawButtons;
        public int LastX;
        public int LastY;
        public uint ExtraInformation;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Point32
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Rect32
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool RegisterRawInputDevices(in RawInputDevice device, uint count, uint size);

    [LibraryImport("user32.dll")]
    private static partial uint GetRawInputData(nint rawInput, uint command, out RawMouseInput data, ref uint size, uint headerSize);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetCursorPos(out Point32 point);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetCursorPos(int x, int y);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool ClipCursor(in Rect32 rect);

    [LibraryImport("user32.dll", EntryPoint = "ClipCursor")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool ClipCursor(nint none);
}
