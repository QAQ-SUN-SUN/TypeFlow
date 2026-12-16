namespace TypeFlow.Native;

// A Java window can keep its default HIMC even while playing. Only trust an
// association after observing the game disable input in this foreground visit.
internal sealed class MinecraftInput
{
    internal static bool IsJava(string process) => process is "java" or "javaw";

    internal static bool Matches(string process, string windowClass, string title) =>
        IsJava(process) && (windowClass is "GLFW30" or "LWJGL" or "SDL_app" or "SDL3_app") &&
        title.Contains("Minecraft", StringComparison.OrdinalIgnoreCase) &&
        !title.Contains("Launcher", StringComparison.OrdinalIgnoreCase);

    private bool sawDisabled;
    private bool automatic;
    private bool? manual;
    internal bool Editing => manual ?? automatic;
    internal bool ManualInput => manual == true;
    private int shift;
    private long shiftStart;
    internal void BeginShift(int key, long now)
    {
        if (shift == key) return;
        shift = key;
        shiftStart = now;
    }

    internal void CancelShift() => shift = 0;

    internal bool EndShift(int key, long now)
    {
        var tap = Editing && shift == key && now - shiftStart <= 300;
        CancelShift();
        return tap;
    }

    internal bool Ascii { get; set; }

    internal void Observe(bool caret, int context)
    {
        // 0 = unavailable (including old TSF), 1 = disabled, 2 = associated.
        if (context == 1) sawDisabled = true;
        var next = caret || (sawDisabled && context == 2);
        if (next != automatic) manual = null;
        automatic = next;
    }

    internal void Toggle() => manual = !Editing;

    internal void Close()
    {
        manual = automatic ? false : null;
    }
}
