using TypeFlow.Native;

int count = 0;
void Check(bool condition, string message)
{
    if (!condition) throw new Exception(message);
    count++;
}

foreach (var cls in new[] { "GLFW30", "LWJGL", "SDL_app", "SDL3_app" })
    Check(MinecraftInput.Matches("javaw", cls, "Modpack | Minecraft 1.21"), cls);
Check(MinecraftInput.Matches("java", "GLFW30", "minecraft*"), "case");
Check(!MinecraftInput.Matches("javaw", "SunAwtFrame", "Minecraft"), "Java editor");
Check(!MinecraftInput.Matches("javaw", "GLFW30", "Minecraft Launcher"), "launcher");
Check(!MinecraftInput.Matches("javaw", "GLFW30", "Other game"), "other Java game");
Check(!MinecraftInput.Matches("other", "GLFW30", "Minecraft"), "other process");

var game = new MinecraftInput();
game.Observe(false, 0);
Check(!game.Editing, "unknown");
game.Observe(false, 2);
Check(!game.Editing, "constant default context");
game.BeginShift(160, 0);
Check(!game.EndShift(160, 100), "sneak");
game.Observe(false, 1);
game.Observe(false, 2);
Check(game.Editing, "reassociated context");
game.BeginShift(160, 0);
Check(game.EndShift(160, 170), "tap while chatting");
game.BeginShift(160, 0);
game.BeginShift(160, 500);
Check(!game.EndShift(160, 550), "repeat cannot restart tap timer");
game.BeginShift(161, 0);
game.CancelShift();
Check(!game.EndShift(161, 150), "mouse click cancels right Shift");
game.Close();
game.Observe(false, 2);
Check(!game.Editing, "stale context after Escape");
game.Observe(false, 1);
game.Observe(false, 2);
Check(game.Editing, "next text field");
game.Observe(false, 1);
Check(!game.Editing, "back to gameplay");
game.Toggle();
game.Observe(false, 0);
Check(game.ManualInput && game.Editing, "manual input with no signal");
game.Close();
Check(!game.Editing, "close manual input");
game.Observe(true, 0);
Check(game.Editing, "native caret");
game.Toggle();
Check(!game.Editing, "manual passthrough");
game.Observe(false, 0);
game.Observe(true, 0);
Check(game.Editing, "caret returns");
game.Ascii = true;
game = new MinecraftInput();
game.Observe(false, 2);
Check(!game.Editing && !game.Ascii, "new foreground visit");
Console.WriteLine($"Minecraft input: {count} checks passed");
