using System.Runtime.InteropServices;
using TypeFlow.Core;

internal static class CompatibilityDiagnosticsTests
{
    internal static void Run()
    {
        static void Check(bool condition, string message)
        {
            if (!condition) throw new Exception(message);
        }

        long now = 200;
        const uint pid = 12345;
        var current = (Window: (nint)10, Pid: pid);
        int reads = 0;
        var recorder = new CompatibilityDiagnostics(() => { reads++; return current; },
            p => p == pid ? TargetArchitecture.X86 : TargetArchitecture.Unknown, () => now);
        void Observe(CompatibilitySignal signal) => recorder.Observe(signal, 10, pid, 20);
        Observe(CompatibilitySignal.Focus);
        Check(recorder.Read() == default && reads == 0, "Disabled diagnostics sampled a process");
        recorder.Start();
        var (seconds, initial) = recorder.Read();
        Check(seconds == 60 && initial.HasTarget && initial.Architecture == TargetArchitecture.X86 &&
            !initial.Focus && initial.LocalMode == null && initial.Candidate == null &&
            !initial.ModePostFailed && initial.Describe().Contains("窗口通信  未观测"), "Missing TSF evidence became a failure");
        recorder.Observe(CompatibilitySignal.ModeQuery, 10, pid, 20, false, true);
        var probe = recorder.Read().Snapshot;
        Check(probe.ModeQuery && !probe.Focus && probe.LocalMode == false && probe.EngineReady == true,
            "Mode query must not claim focus or engine failure");
        recorder.Observe(CompatibilitySignal.Focus, 11, pid, 20);
        recorder.Observe(CompatibilitySignal.Focus, 10, pid + 1, 20);
        Check(recorder.Read().Snapshot == probe, "Background events changed the report");
        Observe(CompatibilitySignal.Recovered);
        Observe(CompatibilitySignal.Negotiating);
        Check(recorder.Read().Snapshot.Describe().Contains("绘制归属未定"), "Negotiation claimed a renderer");
        Observe(CompatibilitySignal.DesktopSuppressed);
        Check(recorder.Read().Snapshot.Describe().Contains("宿主绘制未确认"), "Hidden HUD claimed host painting");
        Observe(CompatibilitySignal.DesktopRequested);
        recorder.Observe(CompatibilitySignal.ModePostFailed, 10, pid, 20, true, true);
        var report = recorder.Read().Snapshot;
        Check(report.Recovered && report.ModePostFailed && report.Describe().Contains("实际可见性未知"), "Observed mode failure or visibility");
        current = (11, pid + 1);
        Check(recorder.Read().Snapshot == report, "A transient task switcher replaced TSF evidence");
        current = (30, (uint)Environment.ProcessId);
        recorder.Observe(CompatibilitySignal.Focus, current.Window, current.Pid, 40);
        Observe(CompatibilitySignal.EngineResponse);
        Check(recorder.Read().Snapshot == report, "Settings or stale traffic replaced the external report");
        current = (10, pid);
        Observe(CompatibilitySignal.Focus);
        Check(recorder.Read().Snapshot is { Focus: true, Candidate: null, ModePostFailed: false, ModeQuery: false },
            "Same editor carried stale state after returning from settings");
        current = (11, pid + 1);
        recorder.Observe(CompatibilitySignal.ModeQuery, 11, pid + 1, 22, true, true);
        var unknown = recorder.Read().Snapshot;
        Check(unknown.Architecture == TargetArchitecture.Unknown && !unknown.Focus, "Another target inherited the previous session");
        now += 59_999;
        Check(recorder.Read().Seconds == 1, "Diagnostics ended early");
        now++;
        current = (10, pid);
        int before = reads;
        Observe(CompatibilitySignal.Focus);
        Check(recorder.Read() == (0, unknown) && reads == before, "Expiry depended on UI ticks");
        recorder.Start();
        Observe(CompatibilitySignal.Focus);
        recorder.Clear();
        Observe(CompatibilitySignal.Focus);
        Check(recorder.Read() == default, "Clear retained observations");

        foreach (var property in typeof(CompatibilitySnapshot).GetProperties())
        {
            var type = Nullable.GetUnderlyingType(property.PropertyType) ?? property.PropertyType;
            Check(type == typeof(bool) || type == typeof(TargetArchitecture) || type == typeof(CompatibilitySignal),
                "Unexpected data in compatibility report");
        }
        if (RuntimeInformation.ProcessArchitecture == Architecture.X64)
            Check(CompatibilityDiagnostics.QueryArchitecture((uint)Environment.ProcessId) == TargetArchitecture.X64,
                "Windows process architecture probe");
        Check(CompatibilityDiagnostics.QueryArchitecture(0) == TargetArchitecture.Unknown, "Invalid process guessed");
        VerifyControls(recorder);
        Console.WriteLine("Compatibility privacy, session isolation, architecture and 60-second expiry passed.");
    }

    private static void VerifyControls(CompatibilityDiagnostics recorder)
    {
        Exception? error = null;
        var sta = new Thread(() =>
        {
            try
            {
                var window = new TypeFlow.UI.PreferencesWindow(recorder);
                void Click() => window.CompatibilityButton.RaiseEvent(new System.Windows.RoutedEventArgs(
                    System.Windows.Controls.Button.ClickEvent));
                if (recorder.Read() != default) throw new Exception("Window opened with diagnostics enabled");
                Click();
                if (recorder.Read().Seconds != 60 || !window.CompatibilityStatus.Text.Contains("60") ||
                    window.ModelTestPanel.Visibility != System.Windows.Visibility.Collapsed)
                    throw new Exception("Diagnostics start");
                Click();
                if (recorder.Read() != default || window.CompatibilityResult.Text.Length != 0 ||
                    window.ModelTestPanel.Visibility != System.Windows.Visibility.Visible)
                    throw new Exception("Diagnostics clear");
                Click();
                window.Close();
                if (recorder.Read() != default) throw new Exception("Closing preferences left diagnostics running");
            }
            catch (Exception ex) { error = ex; }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join();
        if (error != null) throw new Exception("Compatibility controls failed", error);
    }
}
