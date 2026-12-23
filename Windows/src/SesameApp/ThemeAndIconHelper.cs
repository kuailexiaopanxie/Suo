using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace SesameApp;

/// <summary>
/// Detects Windows 10/11 Light vs Dark mode and renders monochrome Arched Door tray icons
/// adapting cleanly to taskbar contrast.
/// </summary>
public static class ThemeAndIconHelper
{
    public static bool IsSystemAppsLightTheme()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            var val = key?.GetValue("AppsUseLightTheme");
            return val is int i ? i != 0 : true;
        }
        catch
        {
            return true;
        }
    }

    public static bool IsTaskbarLightTheme()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            var val = key?.GetValue("SystemUsesLightTheme");
            return val is int i ? i != 0 : true;
        }
        catch
        {
            return true;
        }
    }

    public static void ApplyAdaptiveAppTheme(ResourceDictionary resources)
    {
        bool light = IsSystemAppsLightTheme();
        SetBrush(resources, "CanvasBgBrush", light ? "#F5F5F7" : "#1C1C1E");
        SetBrush(resources, "SurfaceBrush", light ? "#FFFFFF" : "#262629");
        SetBrush(resources, "BorderBrushSubtle", light ? "#E5E5E6" : "#38383C");
        SetBrush(resources, "DividerBrush", light ? "#EBEBED" : "#323236");
        SetBrush(resources, "TextPrimaryBrush", light ? "#1D1D1F" : "#F5F5F7");
        SetBrush(resources, "TextSecondaryBrush", light ? "#6E6E73" : "#A1A1A6");
        SetBrush(resources, "TextMutedBrush", light ? "#86868B" : "#8E8E93");
        SetBrush(resources, "SoftButtonFillBrush", light ? "#F0F0F3" : "#333337");
        SetBrush(resources, "SoftButtonHoverBrush", light ? "#E6E6EB" : "#3D3D42");
        SetBrush(resources, "OutlineBorderBrush", light ? "#DADADE" : "#48484D");
        SetBrush(resources, "SegTrackBrush", light ? "#EAEAEF" : "#2C2C30");
        SetBrush(resources, "SwitchOffBrush", light ? "#DCDCE2" : "#44444A");
        SetBrush(resources, "GreenBrush", light ? "#28A759" : "#30D158");
        SetBrush(resources, "OrangeBrush", light ? "#E17A1E" : "#FF9F0A");
        SetBrush(resources, "RedBrush", light ? "#D9383A" : "#FF453A");
        SetBrush(resources, "RedTintBrush", light ? "#FDF2F2" : "#24FF453A");
        SetBrush(resources, "OrangeTintBrush", light ? "#FEF7EF" : "#24FF9F0A");
    }

    private static void SetBrush(ResourceDictionary resources, string key, string hex)
    {
        var color = (System.Windows.Media.Color)System.Windows.Media.ColorConverter.ConvertFromString(hex);
        resources[key] = new SolidColorBrush(color);
    }

    /// <summary>Renders crisp 32x32 monochrome Arched Door tray icon matching macOS template icon.</summary>
    public static Icon CreateTrayDoorIcon(bool isOpen, bool lightTaskbar)
    {
        using var bmp = new Bitmap(32, 32, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(System.Drawing.Color.Transparent);

            var ink = lightTaskbar
                ? System.Drawing.Color.FromArgb(255, 29, 29, 31)
                : System.Drawing.Color.FromArgb(255, 245, 245, 247);

            using var pen = new System.Drawing.Pen(ink, 2.7f)
            {
                StartCap = LineCap.Round,
                EndCap = LineCap.Round
            };
            using var brush = new System.Drawing.SolidBrush(ink);

            if (isOpen)
            {
                g.DrawLine(pen, 5.0f, 11.5f, 8.2f, 12.8f);
                g.DrawLine(pen, 4.2f, 16.5f, 8.0f, 15.8f);
            }

            // Arched doorway frame
            using var arch = new GraphicsPath();
            arch.AddLine(11.5f, 25.0f, 11.5f, 11.8f);
            arch.AddBezier(11.5f, 6.8f, 15.5f, 5.2f, 19.2f, 5.5f, 22.8f, 7.8f);
            g.DrawPath(pen, arch);

            if (isOpen)
            {
                PointF[] leaf =
                [
                    new PointF(18.0f, 9.6f),
                    new PointF(27.5f, 6.4f),
                    new PointF(27.5f, 24.4f),
                    new PointF(18.0f, 28.0f)
                ];
                g.FillPolygon(brush, leaf);
                g.CompositingMode = CompositingMode.SourceCopy;
                using var clear = new System.Drawing.SolidBrush(System.Drawing.Color.Transparent);
                g.FillEllipse(clear, 19.8f, 15.8f, 3.2f, 3.2f);
            }
            else
            {
                g.FillRectangle(brush, 13.8f, 8.6f, 10.2f, 17.0f);
                g.CompositingMode = CompositingMode.SourceCopy;
                using var clear = new System.Drawing.SolidBrush(System.Drawing.Color.Transparent);
                g.FillEllipse(clear, 19.6f, 15.8f, 2.8f, 2.8f);
            }
        }

        IntPtr hIcon = bmp.GetHicon();
        try
        {
            return (Icon)Icon.FromHandle(hIcon).Clone();
        }
        finally
        {
            DestroyIcon(hIcon);
        }
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr hIcon);
}
