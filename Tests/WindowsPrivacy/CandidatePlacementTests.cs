using System.Drawing;
using TypeFlow.UI;

internal static class CandidatePlacementTests
{
    internal static void Run()
    {
        static Rectangle Check(Rectangle work, Rectangle caret, Size size, int gap, Rectangle cover = default)
        {
            var result = CandidatePlacement.Place(work, caret, size, gap, cover);
            if (result.Size != size || !work.Contains(result) || (!cover.IsEmpty && result.IntersectsWith(cover)))
                throw new Exception($"Candidate bounds {result} invalid for {work}, cover {cover}");
            return result;
        }
        var primary = new Rectangle(0, 0, 1696, 960);
        var caret = new Rectangle(312, 972, 2, 20);
        var panel = new Rectangle(236, 178, 820, 780);
        var size = new Size(450, 132);
        var normal = Check(primary, caret, size, 8);
        if (normal.Bottom > primary.Bottom - 8 || normal.X != caret.X || !normal.IntersectsWith(panel))
            throw new Exception("Taskbar caret must open above the taskbar");
        var alternate = Check(primary, caret, size, 8, panel);
        if (alternate.Left != panel.Right + 8) throw new Exception("Search must leave room at the right");
        var secondary = new Rectangle(-1920, -320, 1920, 1040);
        var left = Check(secondary, new(-102, 730, 1, 30), new(590, 192), 12, new(-972, -285, 970, 1000));
        if (left.Right != -984) throw new Exception("Scaled left-side monitor");
        var above = Check(primary, new(660, 644, 2, 22), size, 8, new(0, 600, 1696, 360));
        if (above.Bottom != 592) throw new Exception("Use space above a full-width overlay");
        var below = Check(primary, new(662, 12, 2, 22), size, 8, new(0, 0, 1696, 214));
        if (below.Top != 222) throw new Exception("Use space below a full-width overlay");
        if (CandidatePlacement.Place(primary, caret, size, 8, primary) != normal)
            throw new Exception("No room: keep candidates in the work area");
        var editor = Check(primary, new(110, 210, 2, 20), size, 8, new(1200, 0, 496, 560));
        if (editor.Location != new Point(110, 238)) throw new Exception("Uncovered caret must not move");
        Console.WriteLine("Candidate placement passed for taskbar, shell panels, negative origins and scaled displays.");
    }
}
