using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Button = System.Windows.Controls.Button;
using TextBox = System.Windows.Controls.TextBox;

namespace OpenUU.Shared;

public enum DesktopSessionAction
{
    Query, Capabilities, Chat, Lock, Restart, LockOnDisconnect, VirtualDisplay, Result,
    Voice, VoiceResponse, BlockLocalInput, Privacy, SwitchSides, SwitchSidesComplete
}

public sealed record DesktopSwitchOffer(
    [property: System.Text.Json.Serialization.JsonPropertyName("target")] string Target,
    [property: System.Text.Json.Serialization.JsonPropertyName("nonce")] string Nonce);

internal sealed class DesktopVoiceSession
{
    private readonly DesktopVoiceCapture _capture = new();
    private OpenUU.Client.AudioStreamPlayer? _playback;
    private Window? _indicator;
    private bool _outgoing;
    private bool _incoming;
    private int _generation;
    public bool Engaged => _playback != null || _outgoing || _incoming;
    public bool IsActive => _playback != null;
    public Action? OnCaptureChanged { get; set; }

    public void Toggle(OpenUUBridge bridge)
    {
        if (Engaged) Stop(bridge);
        else _outgoing = bridge.SendDesktopAction(DesktopSessionAction.Voice, enabled: true);
    }

    public void Handle(DesktopSessionAction action, bool enabled, OpenUUBridge bridge)
    {
        if (action == DesktopSessionAction.Voice && enabled)
        {
            if (Engaged)
            {
                bridge.SendDesktopAction(DesktopSessionAction.VoiceResponse);
                return;
            }
            _incoming = true;
            int generation = _generation;
            bool accepted = System.Windows.MessageBox.Show(Text("接受后将与对端共享麦克风。", "Accepting shares your microphone with the peer."),
                Text("接受语音通话？", "Accept voice call?"), MessageBoxButton.YesNo, MessageBoxImage.Question,
                MessageBoxResult.No) == MessageBoxResult.Yes;
            if (_generation != generation) return;
            _incoming = false;
            bridge.SendDesktopAction(DesktopSessionAction.VoiceResponse, enabled: accepted && Start(bridge));
        }
        else if (action == DesktopSessionAction.VoiceResponse)
        {
            if (!_outgoing) return;
            _outgoing = false;
            if (enabled && !Start(bridge)) bridge.SendDesktopAction(DesktopSessionAction.Voice);
        }
        else Stop();
    }

    public void Receive(EncodedAudioPacket packet)
    {
        if (packet.Codec == 1 && packet.Channels == 1 && packet.SampleRate is >= 8000 and <= 48000 &&
            packet.Data.Length <= 8192 && packet.Data.Length % 2 == 0)
            System.Threading.Volatile.Read(ref _playback)?.Enqueue(packet);
    }

    public void Stop(OpenUUBridge? bridge = null)
    {
        if (Engaged) bridge?.SendDesktopAction(DesktopSessionAction.Voice);
        _generation++;
        _outgoing = false;
        _incoming = false;
        _capture.Stop();
        var playback = System.Threading.Interlocked.Exchange(ref _playback, null);
        playback?.Dispose();
        var indicator = _indicator;
        _indicator = null;
        indicator?.Close();
        if (playback != null) OnCaptureChanged?.Invoke();
    }

    private bool Start(OpenUUBridge bridge)
    {
        if (!_capture.Start(packet => bridge.SendAudioFrame(packet.Codec, packet.Flags, packet.Channels,
            packet.SampleRate, packet.TimestampUs, packet.Data))) return false;
        _playback = new OpenUU.Client.AudioStreamPlayer();
        OnCaptureChanged?.Invoke();
        var button = new Button { Content = Text("结束通话", "End Call"), Margin = new Thickness(12) };
        button.Click += (_, _) => Stop(bridge);
        var indicator = new Window { Title = Text("麦克风正在共享", "Microphone is on"), Width = 260, Height = 102,
            ResizeMode = ResizeMode.NoResize, Content = button, ShowActivated = false };
        indicator.Closed += (_, _) => { if (_indicator == indicator) { _indicator = null; Stop(bridge); } };
        _indicator = indicator;
        indicator.Show();
        return true;
    }

    private static string Text(string chinese, string english) =>
        L10n.Current is ResolvedLanguage.ZhHans or ResolvedLanguage.ZhHant ? chinese : english;
}

public sealed class DesktopSessionChat
{
    public const uint Vp9Capability = 1u << 16;
    private readonly Window _window;
    private readonly TextBox _transcript;
    private readonly TextBox _input;
    private readonly Func<string, bool> _send;

    public DesktopSessionChat(Func<string, bool> send)
    {
        _send = send;
        _transcript = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        _input = new TextBox { MaxLength = 4096, Margin = new Thickness(0, 0, 8, 0) };
        _input.KeyDown += (_, args) => { if (args.Key == Key.Enter) { Send(); args.Handled = true; } };
        var button = new Button { Content = Text("发送", "Send"), MinWidth = 64 };
        button.Click += (_, _) => Send();
        var row = new DockPanel { Margin = new Thickness(0, 8, 0, 0) };
        DockPanel.SetDock(button, Dock.Right);
        row.Children.Add(button);
        row.Children.Add(_input);
        var root = new DockPanel { Margin = new Thickness(10) };
        DockPanel.SetDock(row, Dock.Bottom);
        root.Children.Add(row);
        root.Children.Add(_transcript);
        _window = new Window { Title = Text("会话聊天", "Session Chat"), Width = 420, Height = 280, MinWidth = 270, MinHeight = 160, Content = root };
        _window.Closing += HideOnClose;
    }

    public static uint Capability(DesktopSessionAction action) => 1u << (int)action;

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool LockWorkStation();

    public void Show() { if (!_window.IsVisible) _window.Show(); _window.Activate(); _input.Focus(); }

    public void Receive(string text)
    {
        Append(Text("对端", "Peer"), text);
        if (!_window.IsVisible) _window.ShowActivated = false;
        if (!_window.IsVisible) _window.Show();
    }

    public void Close() { _window.Closing -= HideOnClose; _window.Close(); }

    private void HideOnClose(object? sender, System.ComponentModel.CancelEventArgs args) { args.Cancel = true; _window.Hide(); }

    private void Send()
    {
        string text = _input.Text.Trim();
        if (text.Length == 0 || Encoding.UTF8.GetByteCount(text) > 4096 || !_send(text)) return;
        _input.Clear();
        Append(Text("我", "Me"), text);
    }

    private void Append(string sender, string text)
    {
        _transcript.AppendText($"{sender}: {text}\n");
        if (_transcript.Text.Length > 65536) _transcript.Text = _transcript.Text[^65536..];
        _transcript.ScrollToEnd();
    }

    private static string Text(string chinese, string english) =>
        L10n.Current is ResolvedLanguage.ZhHans or ResolvedLanguage.ZhHant ? chinese : english;
}
