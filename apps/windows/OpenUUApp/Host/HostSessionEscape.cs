namespace OpenUU.Host;

/// <summary>
/// 被控端本地安全逃生通道：物理输入屏蔽与隐私屏共用同一个物理快捷键。
/// 任一功能检测到该快捷键或需要强制恢复时都会触发 <see cref="Triggered"/>，
/// 各功能收到后必须立即 Stop，保证本机操作者随时能重新控制桌面。
/// </summary>
public static class HostSessionEscape
{
    /// <summary>本地物理恢复快捷键（Ctrl + Alt + Shift + U）。</summary>
    public const string HotkeyLabel = "Ctrl + Alt + Shift + U";

    public static event Action? Triggered;

    internal static void Raise()
    {
        try { Triggered?.Invoke(); }
        catch { }
    }
}
