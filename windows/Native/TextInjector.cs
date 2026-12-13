using System.Diagnostics;
using System.Runtime.InteropServices;

namespace TypeFlow.Native;

internal static class TextInjector
{
    private static int _internalClipboardDepth;
    private static uint _lastInternalOnlySequence;

    internal static bool IsInternalClipboardBusy => Volatile.Read(ref _internalClipboardDepth) > 0;
    internal static uint LastInternalOnlySequence => Volatile.Read(ref _lastInternalOnlySequence);

    internal static void BeginInternalClipboard() => Interlocked.Increment(ref _internalClipboardDepth);
    internal static void EndInternalClipboard() => Interlocked.Decrement(ref _internalClipboardDepth);

    public static async Task<string?> TryGrabSelectedTextAsync()
    {
        return await System.Windows.Application.Current.Dispatcher.InvokeAsync(async () =>
        {
            BeginInternalClipboard();
            try
            {
                string? backupText = null;
                bool hadText = false;

                try
                {
                    if (System.Windows.Clipboard.ContainsText())
                    {
                        backupText = System.Windows.Clipboard.GetText();
                        hadText = true;
                    }
                }
                catch
                {
                    // Clipboard busy
                }

                var seqBefore = Win32Api.GetClipboardSequenceNumber();
                ReleaseAllModifiers();
                SendCtrlKey(0x43); // Ctrl+C

                string? grabbed = null;
                for (int i = 0; i < 6; i++)
                {
                    await Task.Delay(15);
                    if (Win32Api.GetClipboardSequenceNumber() != seqBefore)
                    {
                        try
                        {
                            if (System.Windows.Clipboard.ContainsText())
                            {
                                grabbed = System.Windows.Clipboard.GetText();
                            }
                        }
                        catch
                        {
                            // Transient clipboard lock
                        }
                        break;
                    }
                }

                if (grabbed != null && hadText && backupText != null)
                {
                    try
                    {
                        System.Windows.Clipboard.SetText(backupText);
                    }
                    catch
                    {
                        // Ignore
                    }
                }
                else if (grabbed != null)
                {
                    Volatile.Write(ref _lastInternalOnlySequence, Win32Api.GetClipboardSequenceNumber());
                }

                return string.IsNullOrWhiteSpace(grabbed) ? null : grabbed;
            }
            finally
            {
                EndInternalClipboard();
            }
        }).Task.Unwrap();
    }

    public static async Task<long?> ReplaceTextAsync(int backspacesToDelete, string newText, bool replaceSelection)
    {
        ReleaseAllModifiers();

        bool deletionSent = true;
        if (!replaceSelection && backspacesToDelete > 0)
        {
            deletionSent = SendBackspaces(backspacesToDelete);
            var settleMs = Math.Clamp(20 + backspacesToDelete / 4, 25, 120);
            await Task.Delay(settleMs);
        }

        var insertionTimestamp = newText.Length <= 40 && !newText.Contains('\n')
            ? SendUnicodeString(newText)
            : await PasteViaClipboardAsync(newText);
        return deletionSent ? insertionTimestamp : null;
    }

    public static void SendVirtualKey(ushort vk)
    {
        var inputs = new[]
        {
            CreateKeyInput(vk, 0, 0),
            CreateKeyInput(vk, 0, Win32Api.KEYEVENTF_KEYUP)
        };
        SendInputs(inputs);
    }

    public static void ReleaseAllModifiers()
    {
        int[] modifiers =
        [
            Win32Api.VK_MENU, Win32Api.VK_LMENU, Win32Api.VK_RMENU,
            Win32Api.VK_SHIFT, Win32Api.VK_LSHIFT, Win32Api.VK_RSHIFT,
            Win32Api.VK_CONTROL, Win32Api.VK_LCONTROL, Win32Api.VK_RCONTROL
        ];

        var inputs = new List<Win32Api.INPUT>();
        foreach (var vk in modifiers)
        {
            if (Win32Api.IsKeyDown(vk))
            {
                inputs.Add(CreateKeyInput((ushort)vk, 0, Win32Api.KEYEVENTF_KEYUP));
            }
        }

        if (inputs.Count > 0)
        {
            SendInputs(inputs.ToArray());
        }
    }

    private static bool SendBackspaces(int count)
    {
        const int chunkSize = 20;
        int remaining = count;
        bool allSent = true;
        while (remaining > 0)
        {
            int batch = Math.Min(remaining, chunkSize);
            var inputs = new Win32Api.INPUT[batch * 2];
            for (int i = 0; i < batch; i++)
            {
                inputs[i * 2] = CreateKeyInput(Win32Api.VK_BACK, 0, 0);
                inputs[i * 2 + 1] = CreateKeyInput(Win32Api.VK_BACK, 0, Win32Api.KEYEVENTF_KEYUP);
            }
            allSent &= SendInputs(inputs);
            remaining -= batch;
        }
        return allSent;
    }

    private static long? SendUnicodeString(string text)
    {
        if (string.IsNullOrEmpty(text)) return null;

        var inputs = new List<Win32Api.INPUT>(text.Length * 2);
        foreach (var ch in text)
        {
            inputs.Add(CreateKeyInput(0, ch, Win32Api.KEYEVENTF_UNICODE));
            inputs.Add(CreateKeyInput(0, ch, Win32Api.KEYEVENTF_UNICODE | Win32Api.KEYEVENTF_KEYUP));
        }
        return SendInputs(inputs.ToArray()) ? Stopwatch.GetTimestamp() : null;
    }

    private static async Task<long?> PasteViaClipboardAsync(string text)
    {
        return await System.Windows.Application.Current.Dispatcher.InvokeAsync(async () =>
        {
            BeginInternalClipboard();
            try
            {
                string? backupText = null;
                bool hadText = false;
                try
                {
                    if (System.Windows.Clipboard.ContainsText())
                    {
                        backupText = System.Windows.Clipboard.GetText();
                        hadText = true;
                    }
                    System.Windows.Clipboard.SetText(text);
                }
                catch
                {
                    return SendUnicodeString(text);
                }

                long? insertionTimestamp = SendCtrlKey(0x56) ? Stopwatch.GetTimestamp() : null; // Ctrl+V

                await Task.Delay(120);
                if (hadText && backupText != null)
                {
                    try
                    {
                        System.Windows.Clipboard.SetText(backupText);
                    }
                    catch
                    {
                        // Ignore
                    }
                }
                else
                {
                    Volatile.Write(ref _lastInternalOnlySequence, Win32Api.GetClipboardSequenceNumber());
                }
                return insertionTimestamp;
            }
            finally
            {
                EndInternalClipboard();
            }
        }).Task.Unwrap();
    }

    private static bool SendCtrlKey(ushort vk)
    {
        var inputs = new[]
        {
            CreateKeyInput(Win32Api.VK_CONTROL, 0, 0),
            CreateKeyInput(vk, 0, 0),
            CreateKeyInput(vk, 0, Win32Api.KEYEVENTF_KEYUP),
            CreateKeyInput(Win32Api.VK_CONTROL, 0, Win32Api.KEYEVENTF_KEYUP)
        };
        return SendInputs(inputs);
    }

    private static Win32Api.INPUT CreateKeyInput(ushort vk, ushort scan, uint flags) => new()
    {
        type = Win32Api.INPUT_KEYBOARD,
        u = new Win32Api.INPUTUNION
        {
            ki = new Win32Api.KEYBDINPUT
            {
                wVk = vk,
                wScan = scan,
                dwFlags = flags,
                time = 0,
                dwExtraInfo = IntPtr.Zero
            }
        }
    };

    private static bool SendInputs(Win32Api.INPUT[] inputs)
    {
        return inputs.Length == 0 ||
            Win32Api.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Api.INPUT>()) == (uint)inputs.Length;
    }
}
