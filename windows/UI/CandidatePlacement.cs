using System.Drawing;

namespace TypeFlow.UI;

// All coordinates are physical screen pixels, including negative monitor origins.
internal static class CandidatePlacement
{
    internal static Rectangle Place(Rectangle work, Rectangle caret, Size size, int gap, Rectangle obstacle = default)
    {
        int left = work.Left + gap, top = work.Top + gap;
        int right = Math.Max(left, work.Right - size.Width - gap);
        int bottom = Math.Max(top, work.Bottom - size.Height - gap);
        int x = Math.Clamp(caret.Left, left, right);
        int y = caret.Bottom + gap;
        if (y > bottom) y = caret.Top - size.Height - gap;
        var preferred = new Rectangle(x, Math.Clamp(y, top, bottom), size.Width, size.Height);
        if (obstacle.IsEmpty || !preferred.IntersectsWith(obstacle)) return preferred;

        // Taskbar search and other shell panels may be above HWND_TOPMOST.
        // Choose the closest edge with room for the entire candidate list.
        var best = preferred;
        long distance = long.MaxValue;
        void Consider(int px, int py)
        {
            if (px < left || px > right || py < top || py > bottom) return;
            long dx = px - preferred.X, dy = py - preferred.Y;
            long score = dx * dx + dy * dy;
            if (score >= distance) return;
            best = new Rectangle(px, py, size.Width, size.Height);
            distance = score;
        }
        Consider(obstacle.Right + gap, preferred.Y);
        Consider(obstacle.Left - gap - size.Width, preferred.Y);
        Consider(preferred.X, obstacle.Top - gap - size.Height);
        Consider(preferred.X, obstacle.Bottom + gap);
        return best;
    }
}
