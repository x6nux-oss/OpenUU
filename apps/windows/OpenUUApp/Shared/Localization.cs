using System.Globalization;
using System.Windows;

namespace OpenUU.Shared;

public enum AppLanguage
{
    System = 0,
    ZhHans = 1,
    ZhHant = 2,
    En = 3,
    Ja = 4,
    Ko = 5,
    De = 6,
    Es = 7,
    Fr = 8,
    PtBr = 9,
    Ru = 10
}

public enum ResolvedLanguage
{
    ZhHans = 0,
    ZhHant = 1,
    En = 2,
    Ja = 3,
    Ko = 4,
    De = 5,
    Es = 6,
    Fr = 7,
    PtBr = 8,
    Ru = 9
}

public static class AppLanguageExtensions
{
    public static string ToCode(this AppLanguage lang) => lang switch
    {
        AppLanguage.ZhHans => "zh-Hans",
        AppLanguage.ZhHant => "zh-Hant",
        AppLanguage.En => "en",
        AppLanguage.Ja => "ja",
        AppLanguage.Ko => "ko",
        AppLanguage.De => "de",
        AppLanguage.Es => "es",
        AppLanguage.Fr => "fr",
        AppLanguage.PtBr => "pt-BR",
        AppLanguage.Ru => "ru",
        _ => "system"
    };

    public static string GetDisplayName(this AppLanguage lang) => lang switch
    {
        AppLanguage.ZhHans => "简体中文",
        AppLanguage.ZhHant => "繁體中文",
        AppLanguage.En => "English",
        AppLanguage.Ja => "日本語",
        AppLanguage.Ko => "한국어",
        AppLanguage.De => "Deutsch",
        AppLanguage.Es => "Español",
        AppLanguage.Fr => "Français",
        AppLanguage.PtBr => "Português (Brasil)",
        AppLanguage.Ru => "Русский",
        _ => L10n.T("lang.follow_system")
    };

    public static AppLanguage FromCode(string? raw) => (raw ?? "").Trim().ToLowerInvariant().Replace('_', '-') switch
    {
        "zh-hans" or "zh-cn" or "zh-sg" => AppLanguage.ZhHans,
        "zh-hant" or "zh-tw" or "zh-hk" or "zh-mo" => AppLanguage.ZhHant,
        "en" or "en-us" or "en-gb" => AppLanguage.En,
        "ja" or "ja-jp" => AppLanguage.Ja,
        "ko" or "ko-kr" => AppLanguage.Ko,
        "de" or "de-de" or "de-at" or "de-ch" => AppLanguage.De,
        "es" or "es-es" or "es-mx" or "es-419" => AppLanguage.Es,
        "fr" or "fr-fr" or "fr-ca" => AppLanguage.Fr,
        "pt" or "pt-br" or "pt-pt" => AppLanguage.PtBr,
        "ru" or "ru-ru" => AppLanguage.Ru,
        _ => AppLanguage.System
    };
}

public static class L10n
{
    private static readonly object SyncLock = new();
    private static AppLanguage _selection = AppLanguage.System;
    private static ResolvedLanguage _current = ResolveSystemLanguage();
    private static ResourceDictionary? _activeResourceDict;

    public static AppLanguage Selection
    {
        get { lock (SyncLock) return _selection; }
    }

    public static ResolvedLanguage Current
    {
        get { lock (SyncLock) return _current; }
    }

    public static event Action? LanguageChanged;

    public static ResolvedLanguage ResolveSystemLanguage()
    {
        var ui = CultureInfo.CurrentUICulture;
        string name = (ui.Name ?? "").ToLowerInvariant().Replace('_', '-');
        if (name.StartsWith("zh", StringComparison.Ordinal))
        {
            if (name.Contains("hant", StringComparison.Ordinal) ||
                name.Contains("-tw", StringComparison.Ordinal) ||
                name.Contains("-hk", StringComparison.Ordinal) ||
                name.Contains("-mo", StringComparison.Ordinal))
            {
                return ResolvedLanguage.ZhHant;
            }
            return ResolvedLanguage.ZhHans;
        }
        if (name.StartsWith("ja", StringComparison.Ordinal)) return ResolvedLanguage.Ja;
        if (name.StartsWith("ko", StringComparison.Ordinal)) return ResolvedLanguage.Ko;
        if (name.StartsWith("de", StringComparison.Ordinal)) return ResolvedLanguage.De;
        if (name.StartsWith("es", StringComparison.Ordinal)) return ResolvedLanguage.Es;
        if (name.StartsWith("fr", StringComparison.Ordinal)) return ResolvedLanguage.Fr;
        if (name.StartsWith("pt", StringComparison.Ordinal)) return ResolvedLanguage.PtBr;
        if (name.StartsWith("ru", StringComparison.Ordinal)) return ResolvedLanguage.Ru;
        return ResolvedLanguage.En;
    }

    public static ResolvedLanguage Resolve(AppLanguage selection) => selection switch
    {
        AppLanguage.ZhHans => ResolvedLanguage.ZhHans,
        AppLanguage.ZhHant => ResolvedLanguage.ZhHant,
        AppLanguage.En => ResolvedLanguage.En,
        AppLanguage.Ja => ResolvedLanguage.Ja,
        AppLanguage.Ko => ResolvedLanguage.Ko,
        AppLanguage.De => ResolvedLanguage.De,
        AppLanguage.Es => ResolvedLanguage.Es,
        AppLanguage.Fr => ResolvedLanguage.Fr,
        AppLanguage.PtBr => ResolvedLanguage.PtBr,
        AppLanguage.Ru => ResolvedLanguage.Ru,
        _ => ResolveSystemLanguage()
    };

    private static Dictionary<string, string>? GetExtraTable(ResolvedLanguage lang) => lang switch
    {
        ResolvedLanguage.Ja => L10nStrings_ja.Map,
        ResolvedLanguage.Ko => L10nStrings_ko.Map,
        ResolvedLanguage.De => L10nStrings_de.Map,
        ResolvedLanguage.Es => L10nStrings_es.Map,
        ResolvedLanguage.Fr => L10nStrings_fr.Map,
        ResolvedLanguage.PtBr => L10nStrings_ptBR.Map,
        ResolvedLanguage.Ru => L10nStrings_ru.Map,
        _ => null
    };

    public static void Initialize(string? savedCode)
    {
        var sel = AppLanguageExtensions.FromCode(savedCode);
        lock (SyncLock)
        {
            _selection = sel;
            _current = Resolve(sel);
        }
        ApplyToApplicationResources();
    }

    public static void SetSelection(AppLanguage lang)
    {
        bool changed;
        lock (SyncLock)
        {
            var nextResolved = Resolve(lang);
            changed = _selection != lang || _current != nextResolved;
            _selection = lang;
            _current = nextResolved;
        }
        ApplyToApplicationResources();
        if (changed)
            LanguageChanged?.Invoke();
    }

    public static void ApplyToApplicationResources()
    {
        var app = System.Windows.Application.Current;
        if (app == null) return;

        void DoApply()
        {
            var dict = new ResourceDictionary();
            var lang = Current;
            var extra = GetExtraTable(lang);
            foreach (var kv in Strings)
            {
                string val = extra != null && extra.TryGetValue(kv.Key, out var extraVal)
                    ? extraVal
                    : lang switch
                    {
                        ResolvedLanguage.ZhHans => kv.Value.ZhHans,
                        ResolvedLanguage.ZhHant => kv.Value.ZhHant,
                        _ => kv.Value.En
                    };
                dict["L_" + kv.Key.Replace('.', '_')] = val;
            }

            var merged = app.Resources.MergedDictionaries;
            if (_activeResourceDict != null)
                merged.Remove(_activeResourceDict);
            merged.Add(dict);
            _activeResourceDict = dict;
        }

        if (app.Dispatcher.CheckAccess())
            DoApply();
        else
            app.Dispatcher.Invoke(DoApply);
    }

    public static string T(string key)
    {
        var lang = Current;
        var extra = GetExtraTable(lang);
        if (extra != null && extra.TryGetValue(key, out var extraVal))
            return extraVal;
        if (!Strings.TryGetValue(key, out var entry))
            return key;
        return lang switch
        {
            ResolvedLanguage.ZhHans => entry.ZhHans,
            ResolvedLanguage.ZhHant => entry.ZhHant,
            _ => entry.En
        };
    }

    public static string F(string key, params object[] args)
    {
        string tpl = T(key);
        if (args.Length == 0) return tpl;
        try
        {
            return string.Format(CultureInfo.InvariantCulture, tpl, args);
        }
        catch
        {
            return tpl;
        }
    }

    public static string DisplayGroupTag(string canonical) => canonical switch
    {
        "常用" => T("group.frequent"),
        "办公" => T("group.work"),
        "家里" => T("group.home"),
        "服务器" => T("group.server"),
        _ => canonical
    };

    public static string CanonicalGroupTag(string display)
    {
        string trimmed = (display ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed)) return "常用";
        if (trimmed is "常用" or "Frequent" or "よく使う" or "자주 사용" or "Häufig" or "Frecuentes" or "Fréquents" or "Frequentes" or "Частые") return "常用";
        if (trimmed is "办公" or "辦公" or "Work" or "仕事" or "업무" or "Büro" or "Trabajo" or "Bureau" or "Trabalho" or "Работа") return "办公";
        if (trimmed is "家里" or "家裡" or "Home" or "自宅" or "집" or "Zuhause" or "Casa" or "Maison" or "Дом") return "家里";
        if (trimmed is "服务器" or "伺服器" or "Server" or "サーバー" or "서버" or "Servidor" or "Serveur" or "Сервер") return "服务器";
        return trimmed;
    }

    public static bool IsIdleReadyText(string? text)
        => text is "就绪" or "就緒" or "Ready" or "準備完了" or "준비됨" or "Bereit" or "Listo" or "Prêt" or "Pronto" or "Готово";

    private static readonly Dictionary<string, string> CoreExactKeyMap = new(StringComparer.Ordinal)
    {
        ["未启动"] = "core.exact.not_started",
        ["已停止"] = "core.exact.stopped",
        ["正在连接跨网打洞/中继网络..."] = "core.exact.connecting_wan",
        ["跨网就绪（寻址服务 + 中继在线）"] = "core.exact.wan_ready",
        ["寻址服务已注册（直连 IPv6/UDP 就绪）"] = "core.exact.coord_ready",
        ["跨网中继已就绪（未配寻址服，可复制连接串跨网直连）"] = "core.exact.relay_only",
        ["局域网 / IPv6 直连就绪"] = "core.exact.lan_ready",
        ["局域网直连未响应，正在自动切换跨网穿透通道..."] = "core.exact.lan_timeout",
        ["正在解析跨网连接串并提取候选路由..."] = "core.exact.parse_ticket",
        ["寻址服务未命中，正在使用本地缓存地址尝试重连..."] = "core.exact.coord_miss",
        ["未配置 9 位设备码寻址服务地址：请在「网络与日志」点击「使用公共服务域名」，或直接粘贴被控端复制的 openuu:// 跨网连接串"] = "core.exact.no_coord_desktop",
        ["正在准备对端公钥直连与加密中继路由..."] = "core.exact.prep_routes",
        ["正在初始化本机打洞组件并探测本地 NAT 公网映射..."] = "core.exact.init_nat",
        ["连接超时：双方中继或直连 UDP 不可达"] = "core.exact.timeout_udp",
        ["原连接串可能已变更，正在向寻址服务查询最新地址..."] = "core.exact.ticket_stale",
        ["已获取最新在线地址，正在初始化第 2 次穿透重连..."] = "core.exact.retry_2nd",
        ["检测到本机网络通道可能已失效，正在重建打洞组件并自动重试..."] = "core.exact.rebuild_net",
        ["重试连接超时（22s）：请检查双方网络/代理或自建中继连通性"] = "core.exact.retry_timeout"
    };

    private static string TranslateCoreExtra(string raw, Dictionary<string, string> extra)
    {
        string TrFrag(string s) => s
            .Replace("设备代码不存在或访问密码错误", extra.GetValueOrDefault("core.frag.invalid_code_pin", "Invalid device code or access password"))
            .Replace("尝试次数过多，请稍后再试", extra.GetValueOrDefault("core.frag.rate_limited", "Too many attempts, please try again later"))
            .Replace("（无中继地址，候选直连IP=", extra.GetValueOrDefault("core.frag.no_relay_ips", " (no relay, direct IP candidates="))
            .Replace("（目标中继=", extra.GetValueOrDefault("core.frag.target_relay", " (relay="))
            .Replace("，候选直连IP=", extra.GetValueOrDefault("core.frag.direct_ips", ", direct IP candidates="))
            .Replace("）", ")")
            .Replace("局域网直连", extra.GetValueOrDefault("core.frag.lan_direct", "LAN Direct"))
            .Replace("P2P 直连", extra.GetValueOrDefault("core.frag.p2p_direct", "P2P Direct"))
            .Replace("中继保底", extra.GetValueOrDefault("core.frag.relay", "Relay"))
            .Replace("加密中继", extra.GetValueOrDefault("core.frag.encrypted_relay", "Encrypted Relay"));

        string Fmt(string key, string arg)
            => extra.TryGetValue(key, out var tpl) ? tpl.Replace("{0}", arg) : arg;

        if (CoreExactKeyMap.TryGetValue(raw, out var exactKey) && extra.TryGetValue(exactKey, out var exactVal))
            return exactVal;

        if (raw.StartsWith("error: ", StringComparison.Ordinal))
            return Fmt("core.tpl.error", TranslateCoreExtra(raw["error: ".Length..], extra));
        if (raw.StartsWith("正在解析目标地址 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
            return Fmt("core.tpl.resolving_addr", raw["正在解析目标地址 ".Length..^3]);
        if (raw.StartsWith("正在解析历史直连地址 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
            return Fmt("core.tpl.resolving_cached", raw["正在解析历史直连地址 ".Length..^3]);
        if (raw.StartsWith("正在向 ", StringComparison.Ordinal) && raw.EndsWith(" 发起 QUIC 加密握手与身份验证...", StringComparison.Ordinal))
            return Fmt("core.tpl.quic_handshake", raw["正在向 ".Length..^" 发起 QUIC 加密握手与身份验证...".Length]);
        if (raw.StartsWith("正在查询设备代码 ", StringComparison.Ordinal) && raw.EndsWith(" 的在线地址与中继路由...", StringComparison.Ordinal))
            return Fmt("core.tpl.lookup_code", raw["正在查询设备代码 ".Length..^" 的在线地址与中继路由...".Length]);
        if (raw.StartsWith("已获取目标节点路由", StringComparison.Ordinal))
            return Fmt("core.tpl.resolved_route", TrFrag(raw["已获取目标节点路由".Length..]));
        if (raw.StartsWith("正在通过 ", StringComparison.Ordinal) && raw.EndsWith(" 尝试穿透连接目标设备...", StringComparison.Ordinal))
            return Fmt("core.tpl.traversal_via", TrFrag(raw["正在通过 ".Length..^" 尝试穿透连接目标设备...".Length]));
        if (raw.StartsWith("正在通过 ", StringComparison.Ordinal) && raw.EndsWith(" 重试连接目标设备...", StringComparison.Ordinal))
            return Fmt("core.tpl.retry_via", TrFrag(raw["正在通过 ".Length..^" 重试连接目标设备...".Length]));
        if (raw.StartsWith("正在尝试局域网直连 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
            return Fmt("core.tpl.try_lan", raw["正在尝试局域网直连 ".Length..^3]);
        if (raw.StartsWith("已建立跨网安全通道（", StringComparison.Ordinal) && raw.EndsWith("），正在验证设备访问权限...", StringComparison.Ordinal))
            return Fmt("core.tpl.wan_tunnel", TrFrag(raw["已建立跨网安全通道（".Length..^"），正在验证设备访问权限...".Length]));
        if (raw.StartsWith("寻址服务返回异常 (", StringComparison.Ordinal))
            return Fmt("core.tpl.coord_err", TrFrag(raw["寻址服务返回异常 ".Length..]));
        if (raw.StartsWith("寻址服务请求失败: ", StringComparison.Ordinal))
            return Fmt("core.tpl.coord_req_fail", raw["寻址服务请求失败: ".Length..]);
        if (raw.StartsWith("寻址服务暂不可达（", StringComparison.Ordinal))
            return Fmt("core.tpl.coord_unreachable", raw["寻址服务暂不可达（".Length..].TrimEnd('）'));
        if (raw.StartsWith("访问密码或身份认证失败: ", StringComparison.Ordinal))
            return Fmt("core.tpl.auth_fail", raw["访问密码或身份认证失败: ".Length..]);
        if (raw.StartsWith("建立穿透通道失败: ", StringComparison.Ordinal))
            return Fmt("core.tpl.tunnel_fail", raw["建立穿透通道失败: ".Length..]);
        if (raw.StartsWith("直连失败 (", StringComparison.Ordinal))
            return Fmt("core.tpl.direct_fail", raw["直连失败 ".Length..]);
        if (raw.StartsWith("无法连接目标地址 ", StringComparison.Ordinal))
            return Fmt("core.tpl.cannot_connect", raw["无法连接目标地址 ".Length..]);
        if (raw.StartsWith("无法解析地址 ", StringComparison.Ordinal))
            return Fmt("core.tpl.cannot_resolve", raw["无法解析地址 ".Length..]);
        if (raw.StartsWith("跨网连接串无效: ", StringComparison.Ordinal))
            return Fmt("core.tpl.invalid_ticket", raw["跨网连接串无效: ".Length..]);
        if (raw.StartsWith("寻址服务注册失败: ", StringComparison.Ordinal))
            return Fmt("core.tpl.coord_reg_fail", raw["寻址服务注册失败: ".Length..]);

        return TrFrag(raw);
    }

    public static string TranslateCoreMessage(string raw)
    {
        var lang = Current;
        if (lang == ResolvedLanguage.ZhHans || string.IsNullOrEmpty(raw))
            return raw;

        var extra = GetExtraTable(lang);
        if (extra != null)
            return TranslateCoreExtra(raw, extra);

        if (CoreExactMap.TryGetValue(raw, out var exact))
            return lang == ResolvedLanguage.ZhHant ? exact.ZhHant : exact.En;

        if (raw.StartsWith("error: ", StringComparison.Ordinal))
        {
            string inner = TranslateCoreMessage(raw["error: ".Length..]);
            return lang == ResolvedLanguage.En ? $"Error: {inner}" : $"錯誤：{inner}";
        }
        if (raw.StartsWith("正在解析目标地址 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
        {
            string addr = raw["正在解析目标地址 ".Length..^3];
            return lang == ResolvedLanguage.ZhHant ? $"正在解析目標位址 {addr}..." : $"Resolving target address {addr}...";
        }
        if (raw.StartsWith("正在解析历史直连地址 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
        {
            string addr = raw["正在解析历史直连地址 ".Length..^3];
            return lang == ResolvedLanguage.ZhHant ? $"正在解析歷史直連位址 {addr}..." : $"Resolving cached direct address {addr}...";
        }
        if (raw.StartsWith("正在向 ", StringComparison.Ordinal) && raw.EndsWith(" 发起 QUIC 加密握手与身份验证...", StringComparison.Ordinal))
        {
            string addr = raw["正在向 ".Length..^" 发起 QUIC 加密握手与身份验证...".Length];
            return lang == ResolvedLanguage.ZhHant
                ? $"正在向 {addr} 發起 QUIC 加密交握與身分驗證..."
                : $"Starting QUIC handshake & auth with {addr}...";
        }
        if (raw.StartsWith("正在查询设备代码 ", StringComparison.Ordinal) && raw.EndsWith(" 的在线地址与中继路由...", StringComparison.Ordinal))
        {
            string code = raw["正在查询设备代码 ".Length..^" 的在线地址与中继路由...".Length];
            return lang == ResolvedLanguage.ZhHant
                ? $"正在查詢裝置代碼 {code} 的線上位址與中繼路由..."
                : $"Looking up online route for device code {code}...";
        }
        if (raw.StartsWith("已获取目标节点路由", StringComparison.Ordinal))
        {
            string rest = raw["已获取目标节点路由".Length..];
            return lang == ResolvedLanguage.ZhHant
                ? "已取得目標節點路由" + TranslateFragments(rest, lang)
                : "Resolved peer route" + TranslateFragments(rest, lang);
        }
        if (raw.StartsWith("正在通过 ", StringComparison.Ordinal) && raw.EndsWith(" 尝试穿透连接目标设备...", StringComparison.Ordinal))
        {
            string mid = raw["正在通过 ".Length..^" 尝试穿透连接目标设备...".Length];
            return lang == ResolvedLanguage.ZhHant
                ? $"正在透過 {TranslateFragments(mid, lang)} 嘗試穿透連線目標裝置..."
                : $"Attempting traversal via {TranslateFragments(mid, lang)}...";
        }
        if (raw.StartsWith("正在通过 ", StringComparison.Ordinal) && raw.EndsWith(" 重试连接目标设备...", StringComparison.Ordinal))
        {
            string mid = raw["正在通过 ".Length..^" 重试连接目标设备...".Length];
            return lang == ResolvedLanguage.ZhHant
                ? $"正在透過 {TranslateFragments(mid, lang)} 重試連線目標裝置..."
                : $"Retrying connection via {TranslateFragments(mid, lang)}...";
        }
        if (raw.StartsWith("正在尝试局域网直连 ", StringComparison.Ordinal) && raw.EndsWith("...", StringComparison.Ordinal))
        {
            string addr = raw["正在尝试局域网直连 ".Length..^3];
            return lang == ResolvedLanguage.ZhHant ? $"正在嘗試區域網路直連 {addr}..." : $"Trying LAN direct connection to {addr}...";
        }
        if (raw.StartsWith("已建立跨网安全通道（", StringComparison.Ordinal) && raw.EndsWith("），正在验证设备访问权限...", StringComparison.Ordinal))
        {
            string mode = raw["已建立跨网安全通道（".Length..^"），正在验证设备访问权限...".Length];
            return lang == ResolvedLanguage.ZhHant
                ? $"已建立跨網安全通道（{TranslateFragments(mode, lang)}），正在驗證裝置存取權限..."
                : $"Encrypted WAN tunnel established ({TranslateFragments(mode, lang)}), verifying access...";
        }
        if (raw.StartsWith("寻址服务返回异常 (", StringComparison.Ordinal))
        {
            string rest = raw["寻址服务返回异常 ".Length..];
            return lang == ResolvedLanguage.ZhHant
                ? "尋址服務回傳異常 " + TranslateFragments(rest, lang)
                : "Signaling server error " + TranslateFragments(rest, lang);
        }
        if (raw.StartsWith("寻址服务请求失败: ", StringComparison.Ordinal))
        {
            string rest = raw["寻址服务请求失败: ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"尋址服務請求失敗: {rest}" : $"Signaling request failed: {rest}";
        }
        if (raw.StartsWith("寻址服务暂不可达（", StringComparison.Ordinal))
        {
            string rest = raw["寻址服务暂不可达（".Length..].TrimEnd('）');
            return lang == ResolvedLanguage.ZhHant ? $"尋址服務暫時無法連線（{rest}）" : $"Signaling server unreachable ({rest})";
        }
        if (raw.StartsWith("访问密码或身份认证失败: ", StringComparison.Ordinal))
        {
            string rest = raw["访问密码或身份认证失败: ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"存取密碼或身分驗證失敗: {rest}" : $"Access password or auth failed: {rest}";
        }
        if (raw.StartsWith("建立穿透通道失败: ", StringComparison.Ordinal))
        {
            string rest = raw["建立穿透通道失败: ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"建立穿透通道失敗: {rest}" : $"Failed to establish traversal tunnel: {rest}";
        }
        if (raw.StartsWith("直连失败 (", StringComparison.Ordinal))
        {
            string rest = raw["直连失败 ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"直連失敗 {rest}" : $"Direct connection failed {rest}";
        }
        if (raw.StartsWith("无法连接目标地址 ", StringComparison.Ordinal))
        {
            string rest = raw["无法连接目标地址 ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"無法連線目標位址 {rest}" : $"Cannot connect to {rest}";
        }
        if (raw.StartsWith("无法解析地址 ", StringComparison.Ordinal))
        {
            string rest = raw["无法解析地址 ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"無法解析位址 {rest}" : $"Cannot resolve address {rest}";
        }
        if (raw.StartsWith("跨网连接串无效: ", StringComparison.Ordinal))
        {
            string rest = raw["跨网连接串无效: ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"跨網連線串無效: {rest}" : $"Invalid direct link: {rest}";
        }
        if (raw.StartsWith("寻址服务注册失败: ", StringComparison.Ordinal))
        {
            string rest = raw["寻址服务注册失败: ".Length..];
            return lang == ResolvedLanguage.ZhHant ? $"尋址服務註冊失敗: {rest}" : $"Signaling registration failed: {rest}";
        }

        return TranslateFragments(raw, lang);
    }

    private static string TranslateFragments(string text, ResolvedLanguage lang)
    {
        if (lang == ResolvedLanguage.ZhHant)
        {
            return text
                .Replace("设备代码不存在或访问密码错误", "裝置代碼不存在或存取密碼錯誤")
                .Replace("尝试次数过多，请稍后再试", "嘗試次數過多，請稍後再試")
                .Replace("无中继地址，候选直连IP=", "無中繼位址，候選直連 IP=")
                .Replace("目标中继=", "目標中繼=")
                .Replace("，候选直连IP=", "，候選直連 IP=")
                .Replace("局域网直连", "區域網路直連")
                .Replace("P2P 直连", "P2P 直連")
                .Replace("中继保底", "中繼備援")
                .Replace("加密中继", "加密中繼");
        }
        return text
            .Replace("设备代码不存在或访问密码错误", "Invalid device code or access password")
            .Replace("尝试次数过多，请稍后再试", "Too many attempts, please try again later")
            .Replace("（无中继地址，候选直连IP=", " (no relay, direct IP candidates=")
            .Replace("（目标中继=", " (relay=")
            .Replace("，候选直连IP=", ", direct IP candidates=")
            .Replace("）", ")")
            .Replace("局域网直连", "LAN Direct")
            .Replace("P2P 直连", "P2P Direct")
            .Replace("中继保底", "Relay")
            .Replace("加密中继", "Encrypted Relay");
    }

    private static readonly Dictionary<string, (string ZhHant, string En)> CoreExactMap = new(StringComparer.Ordinal)
    {
        ["未启动"] = ("未啟動", "Not started"),
        ["已停止"] = ("已停止", "Stopped"),
        ["正在连接跨网打洞/中继网络..."] = ("正在連線跨網打洞/中繼網路...", "Connecting to WAN traversal/relay network..."),
        ["跨网就绪（寻址服务 + 中继在线）"] = ("跨網就緒（尋址服務 + 中繼線上）", "WAN Ready (Signaling + Relay Online)"),
        ["寻址服务已注册（直连 IPv6/UDP 就绪）"] = ("尋址服務已註冊（直連 IPv6/UDP 就緒）", "Signaling Registered (Direct IPv6/UDP Ready)"),
        ["跨网中继已就绪（未配寻址服，可复制连接串跨网直连）"] = ("跨網中繼已就緒（未設定尋址服，可複製連線串跨網直連）", "WAN Relay Ready (No signaling server)"),
        ["局域网 / IPv6 直连就绪"] = ("區域網路 / IPv6 直連就緒", "LAN / IPv6 Direct Ready"),
        ["局域网直连未响应，正在自动切换跨网穿透通道..."] = ("區域網路直連未回應，正在自動切換跨網穿透通道...", "LAN direct timed out, switching to WAN traversal..."),
        ["正在解析跨网连接串并提取候选路由..."] = ("正在解析跨網連線串並擷取候選路由...", "Parsing direct link and extracting routes..."),
        ["寻址服务未命中，正在使用本地缓存地址尝试重连..."] = ("尋址服務未命中，正在使用本機快取位址嘗試重連...", "Signaling missed, retrying with cached address..."),
        ["未配置 9 位设备码寻址服务地址：请在「网络与日志」点击「使用公共服务域名」，或直接粘贴被控端复制的 openuu:// 跨网连接串"] = (
            "尚未設定 9 位裝置碼尋址服務位址：請在「網路與日誌」點擊「使用公共服務網域」，或貼上被控端複製的 openuu:// 跨網連線串",
            "Signaling server not configured: click \"Use Public Servers\" in Network & Logs, or paste an openuu:// link."
        ),
        ["正在准备对端公钥直连与加密中继路由..."] = ("正在準備對端公鑰直連與加密中繼路由...", "Preparing direct & encrypted relay routes..."),
        ["正在初始化本机打洞组件并探测本地 NAT 公网映射..."] = ("正在初始化本機打洞元件並探測本機 NAT 公網映射...", "Initializing NAT traversal and probing public endpoint..."),
        ["连接超时：双方中继或直连 UDP 不可达"] = ("連線逾時：雙方中繼或直連 UDP 無法連線", "Connection timed out: relay or direct UDP unreachable"),
        ["原连接串可能已变更，正在向寻址服务查询最新地址..."] = ("原連線串可能已變更，正在向尋址服務查詢最新位址...", "Direct link may be stale, querying signaling server..."),
        ["已获取最新在线地址，正在初始化第 2 次穿透重连..."] = ("已取得最新線上位址，正在初始化第 2 次穿透重連...", "Fetched latest address, starting 2nd traversal attempt..."),
        ["检测到本机网络通道可能已失效，正在重建打洞组件并自动重试..."] = ("偵測到本機網路通道可能已失效，正在重建打洞元件並自動重試...", "Local network path may be stale, rebuilding traversal engine..."),
        ["重试连接超时（22s）：请检查双方网络/代理或自建中继连通性"] = ("重試連線逾時（22s）：請檢查雙方網路/代理或自建中繼連通性", "Retry timed out (22s): check network, proxy, or relay")
    };

    private static readonly Dictionary<string, (string ZhHans, string ZhHant, string En)> Strings = new(StringComparer.Ordinal)
    {
        // Language Selector
        ["lang.card_title"] = ("界面语言", "介面語言", "Language"),
        ["lang.display_label"] = ("显示语言:", "顯示語言:", "Display Language:"),
        ["lang.follow_system"] = ("跟随系统", "跟隨系統", "Follow System"),

        // Groups & Filters
        ["group.frequent"] = ("常用", "常用", "Frequent"),
        ["group.work"] = ("办公", "辦公", "Work"),
        ["group.home"] = ("家里", "家裡", "Home"),
        ["group.server"] = ("服务器", "伺服器", "Server"),
        ["filter.all"] = ("全部", "全部", "All"),
        ["filter.starred"] = ("星标", "星標", "Starred"),
        ["filter.connected"] = ("已连接", "已連線", "Connected"),

        // Sidebar & Tabs
        ["brand.tagline"] = ("工作伴侣，永久免费。", "工作夥伴，永久免費。", "Your work companion. Free forever."),
        ["nav.remote"] = ("远程控制", "遠端控制", "Remote Control"),
        ["nav.devices"] = ("设备列表", "裝置清單", "Devices"),
        ["nav.security"] = ("安全与画质", "安全與畫質", "Security & Quality"),
        ["nav.network"] = ("网络与日志", "網路與日誌", "Network & Logs"),
        ["nav.remote_icon"] = ("🖥  远程控制", "🖥  遠端控制", "🖥  Remote Control"),
        ["nav.devices_icon"] = ("💻  设备列表", "💻  裝置清單", "💻  Devices"),
        ["nav.security_icon"] = ("🛡  安全与画质", "🛡  安全與畫質", "🛡  Security & Quality"),
        ["nav.network_icon"] = ("📡  网络与日志", "📡  網路與日誌", "📡  Network & Logs"),
        ["nav.remote_sub"] = ("局域网与异地自动直连 · 支持单应用无缝窗口与整屏远程桌面", "區域網路與異地自動直連 · 支援單應用無縫視窗與全螢幕遠端桌面", "Auto LAN & WAN traversal · Seamless single-app windows & full remote desktop"),
        ["nav.devices_sub"] = ("集中维护所有受控端设备与密码，支持同时连接并操控多台远端电脑", "集中維護所有受控端裝置與密碼，支援同時連線並操控多台遠端電腦", "Manage all saved hosts and passwords; control multiple computers concurrently"),
        ["nav.security_sub"] = ("配置界面语言、编码帧率、后台无感捕获、跨多机剪贴板同步及系统环境", "設定介面語言、編碼幀率、背景無感擷取、跨多機剪貼簿同步及系統環境", "Configure language, frame rate, background capture, clipboard sync, and system permissions"),
        ["nav.network_sub"] = ("配置跨网寻址与中继服务域名，查看实时分级诊断日志", "設定跨網尋址與中繼服務網域，檢視即時分級診斷日誌", "Configure WAN signaling & relay servers and inspect real-time diagnostic logs"),
        ["sidebar.host_on"] = ("本机被控：已开启", "本機被控：已開啟", "Host: Active"),
        ["sidebar.host_off"] = ("本机被控：未开启", "本機被控：未開啟", "Host: Off"),
        ["sidebar.start"] = ("开启", "開啟", "Start"),
        ["sidebar.stop"] = ("关闭", "關閉", "Stop"),
        ["sidebar.summary"] = ("并发远控：{0} 台 · {1} 窗", "並發遠控：{0} 台 · {1} 窗", "Active: {0} hosts · {1} win"),
        ["sidebar.disconnect_all"] = ("全部断开远控", "全部中斷遠控", "Disconnect All"),
        ["sidebar.update_pill"] = ("⬆ 新版本 {0} · 点击更新", "⬆ 新版本 {0} · 點擊更新", "⬆ New {0} · Update"),
        ["sidebar.update_pill_default"] = ("⬆ 发现新版本 · 点击更新", "⬆ 發現新版本 · 點擊更新", "⬆ Update Available"),

        // Window Chrome & Common Buttons
        ["top.add_device"] = ("＋ 添加受控设备", "＋ 新增受控裝置", "+ Add Device"),
        ["win.minimize"] = ("最小化", "最小化", "Minimize"),
        ["win.max_restore"] = ("最大化 / 还原", "最大化 / 還原", "Maximize / Restore"),
        ["win.close_tip"] = ("关闭主面板（连接活跃时驻留系统托盘）", "關閉主面板（連線活躍時駐留系統匣）", "Close window (stays in system tray while active)"),
        ["btn.copy"] = ("复制", "複製", "Copy"),
        ["btn.cancel"] = ("取消", "取消", "Cancel"),
        ["btn.close"] = ("关闭", "關閉", "Close"),
        ["btn.later"] = ("稍后", "稍後", "Later"),
        ["btn.connect"] = ("连接", "連線", "Connect"),
        ["btn.disconnect"] = ("断开", "中斷", "Disconnect"),
        ["btn.cancel_connect"] = ("取消连接", "取消連線", "Cancel"),
        ["btn.edit"] = ("编辑", "編輯", "Edit"),
        ["btn.open"] = ("打开", "開啟", "Open"),
        ["btn.clear"] = ("清空", "清除", "Clear"),
        ["status.ready"] = ("就绪", "就緒", "Ready"),
        ["status.copy_logs"] = ("复制诊断日志", "複製診斷日誌", "Copy Logs"),

        // Tray Menu
        ["tray.open_main"] = ("打开 OpenUU 主面板", "開啟 OpenUU 主面板", "Open OpenUU"),
        ["tray.toggle_host"] = ("开启 / 关闭本机被控", "開啟 / 關閉本機被控", "Start / Stop Host"),
        ["tray.relaunch_admin"] = ("以管理员权限重启 (支持操控管理员窗口)", "以系統管理員權限重啟 (支援操控管理員視窗)", "Restart as Administrator (Elevated Windows)"),
        ["tray.disconnect_all"] = ("断开所有远控连接", "中斷所有遠控連線", "Disconnect All Sessions"),
        ["tray.quit"] = ("退出 OpenUU", "結束 OpenUU", "Quit OpenUU"),
        ["tray.tooltip"] = ("OpenUU - 免费开源远程控制", "OpenUU - 免費開源遠端控制", "OpenUU - Free Open-Source Remote Control"),
        ["tray.minimized_log"] = ("OpenUU 已最小化到系统托盘继续运行", "OpenUU 已最小化到系統匣繼續執行", "OpenUU minimized to system tray"),

        // Page 1: Remote Control Home
        ["home.allow_host_title"] = ("🖥  允许控制本机", "🖥  允許控制本機", "🖥  Allow Control"),
        ["home.admin_badge"] = ("🛡 管理员", "🛡 管理員", "🛡 Admin"),
        ["home.elevate_btn"] = ("🛡 提权运行", "🛡 提權執行", "🛡 Elevate"),
        ["home.elevate_tip"] = ("当前为普通用户权限，Windows 会拦截对管理员窗口（如提权终端/Electron/任务管理器）的鼠标点击；点击一键以管理员重启并自动恢复被控", "目前為一般使用者權限，Windows 會攔截對管理員視窗的滑鼠點擊；點擊一鍵以管理員重啟並自動恢復被控", "Running as standard user; Windows blocks input to elevated windows. Click to restart as Administrator."),
        ["home.host_start_btn"] = ("⚡ 点击开启被控", "⚡ 點擊開啟被控", "⚡ Start Host"),
        ["home.host_running_btn"] = ("● 被控运行中 · 点击关闭", "● 被控執行中 · 點擊關閉", "● Active · Stop"),
        ["home.my_code_label"] = ("本机设备代码", "本機裝置代碼", "This Device Code"),
        ["home.my_pin_label"] = ("本机访问密码（验证码）", "本機存取密碼（驗證碼）", "Access Password (PIN)"),
        ["home.pin_eye_tip"] = ("点击显示/隐藏本机访问密码", "點擊顯示/隱藏本機存取密碼", "Show / hide access password"),
        ["home.regen_pin_btn"] = ("刷新密码 ▾", "重新整理密碼 ▾", "Refresh PIN ▾"),
        ["home.regen_6"] = ("刷新 6 位数字验证码", "重新整理 6 位數字驗證碼", "Generate 6-Digit PIN"),
        ["home.regen_8"] = ("生成 8 位高强度密码（跨网推荐）", "產生 8 位高強度密碼（跨網推薦）", "Generate 8-Char Strong Password"),
        ["home.copy_invite"] = ("复制邀请", "複製邀請", "Copy Invite"),
        ["home.copy_code_pin"] = ("复制代码与密码", "複製代碼與密碼", "Copy Code & PIN"),
        ["home.direct_ticket"] = ("🔗 直连串", "🔗 直連線串", "🔗 Direct Link"),
        ["home.direct_ticket_tip"] = ("未部署寻址服务器时，复制 openuu:// 连接串发给对方即可跨网穿透连接", "未部署尋址伺服器時，複製 openuu:// 連線串傳給對方即可跨網穿透連線", "Copy an openuu:// link to connect directly without a signaling server"),
        ["home.host_idle_hint"] = ("开启后支持异地与局域网设备连入（输错5次自动封禁防爆破）", "開啟後支援異地與區域網路裝置連入（輸錯 5 次自動封鎖防暴力破解）", "Allows LAN & WAN connections once enabled (locks after 5 wrong attempts)"),
        ["home.remote_ctrl_title"] = ("🚀  远程控制伙伴设备", "🚀  遠端控制夥伴裝置", "🚀  Remote Control"),
        ["home.pick_from_book"] = ("从设备簿选择 ▾", "從裝置簿選擇 ▾", "Saved Devices ▾"),
        ["home.partner_target_label"] = ("伙伴设备代码 / 跨网连接串 / IP或域名", "夥伴裝置代碼 / 跨網連線串 / IP或網域", "Device Code / openuu:// Link / IP"),
        ["home.partner_target_ph"] = ("输入 9 位设备码 / openuu:// / IP", "輸入 9 位裝置碼 / openuu:// / IP", "9-digit code / openuu:// / IP"),
        ["home.partner_target_tip"] = ("例如：601 550 599 或 openuu://… 或 192.168.1.10", "例如：601 550 599 或 openuu://… 或 192.168.1.10", "e.g. 601 550 599, openuu://..., or 192.168.1.10"),
        ["home.partner_pin_label"] = ("访问密码（已保存或已信任免填）", "存取密碼（已儲存或已信任免填）", "Access Password (optional if trusted)"),
        ["home.partner_pin_ph"] = ("可留空免密连接", "可留空免密連線", "Leave blank if trusted"),
        ["home.partner_pin_eye_tip"] = ("点击显示/隐藏访问密码", "點擊顯示/隱藏存取密碼", "Show / hide password"),
        ["home.direct_port_label"] = ("直连端口", "直連連接埠", "Direct Port"),
        ["home.connect_pick_apps"] = ("连接并挑应用", "連線並選應用", "Connect & Apps"),
        ["home.connecting_dots"] = ("⏳ 正在建立连接...", "⏳ 正在建立連線...", "⏳ Connecting..."),
        ["home.connect_desktop"] = ("🖥 直开远程桌面", "🖥 直開遠端桌面", "🖥 Remote Desktop"),
        ["home.connect_desktop_tip"] = ("连上后立即弹出对方整台电脑桌面窗口", "連上後立即彈出對方整台電腦桌面視窗", "Open the remote full desktop immediately after connecting"),
        ["home.quick_footer_hint"] = ("连接成功后将自动收录至「设备列表」，支持多台 Mac / Windows 受控机同时在线操控。", "連線成功後將自動收錄至「裝置清單」，支援多台 Mac / Windows 受控機同時線上操控。", "Connected devices are saved to Devices automatically. Control multiple Macs/PCs concurrently."),
        ["home.connecting_header_sec"] = ("⏳ 正在建立连接 · {0}   (已等待 {1}s)", "⏳ 正在建立連線 · {0}   (已等待 {1}s)", "⏳ Connecting · {0}   ({1}s)"),
        ["home.connecting_header"] = ("⏳ 正在建立连接 · {0}", "⏳ 正在建立連線 · {0}", "⏳ Connecting · {0}"),
        ["home.lan_strip_title"] = ("⚡ 同局域网在线设备（<2ms 极速直连）", "⚡ 同區域網路線上裝置（<2ms 極速直連）", "⚡ LAN Devices Online (<2ms Direct)"),
        ["home.active_sessions_heading"] = ("当前并行操控中的设备 ({0})", "目前並行操控中的裝置 ({0})", "Active Remote Sessions ({0})"),
        ["home.manage_all_windows"] = ("进入设备列表管理全部窗口 ➔", "進入裝置清單管理全部視窗 ➔", "Manage All in Devices ➔"),
        ["home.recent_devices_title"] = ("★ 常用受控设备（免输一键连）", "★ 常用受控裝置（免輸一鍵連）", "★ Frequent Devices (1-Click Connect)"),
        ["home.manage_all"] = ("管理全部", "管理全部", "Manage All"),
        ["home.manage_all_count"] = ("管理全部 ({0})", "管理全部 ({0})", "Manage All ({0})"),
        ["home.quick_connect_btn"] = ("一键连", "一鍵連", "Connect"),
        ["home.desktop_short"] = ("桌面", "桌面", "Desktop"),
        ["home.open_win_count"] = ("已打开 {0} 个窗口", "已開啟 {0} 個視窗", "{0} window(s) open"),
        ["home.audio_muted"] = ("🔇 已静音", "🔇 已靜音", "🔇 Muted"),
        ["home.audio_on"] = ("🔊 远端声音", "🔊 遠端聲音", "🔊 Remote Audio"),
        ["home.audio_tip"] = ("开关本机接收远端电脑的声音", "開關本機接收遠端電腦的聲音", "Toggle receiving audio from the remote computer"),
        ["home.mute_host_chk"] = ("被控端静音", "被控端靜音", "Mute Host"),
        ["home.mute_host_tip"] = ("开启后远控播放声音时被控端电脑扬声器自动静音，断开后自动恢复", "開啟後遠控播放聲音時被控端電腦揚聲器自動靜音，中斷後自動恢復", "Automatically mute the remote computer's speakers while streaming audio"),
        ["session.video_quality"] = ("会话画质", "工作階段畫質", "Session Video Quality"),
        ["session.chroma444_tip"] = ("保留 4:4:4 彩色文字细节（VP9 真彩，需要两端支持）", "保留 4:4:4 彩色文字細節（VP9 真彩，需要兩端支援）", "Preserve 4:4:4 color text detail (VP9 true color; both ends must support it)"),
        ["quality.auto"] = ("自动", "自動", "Auto"),
        ["quality.standard"] = ("标清", "標清", "SD"),
        ["quality.hd"] = ("高清", "高清", "HD"),
        ["quality.super_hd"] = ("超清", "超清", "Full HD"),
        ["quality.blu_ray"] = ("蓝光", "藍光", "Blu-ray"),
        ["quality.original"] = ("原画", "原畫", "Original"),
        ["home.refresh_apps"] = ("刷新应用", "重新整理應用", "Refresh Apps"),
        ["home.full_desktop"] = ("整屏桌面", "全螢幕桌面", "Full Desktop"),
        ["home.connecting_step_sec"] = ("⏳ {0}  （已等待 {1}s）", "⏳ {0}  （已等待 {1}s）", "⏳ {0}  ({1}s)"),
        ["home.syncing_apps"] = ("🔄 已建立安全加密连接，正在同步远端可共享应用列表...", "🔄 已建立安全加密連線，正在同步遠端可共享應用清單...", "🔄 Encrypted connection established. Loading shareable apps..."),

        // Page 2: Device List
        ["dev.search_ph"] = ("🔍 搜索备注名 / 设备码 / IP...", "🔍 搜尋備註名 / 裝置碼 / IP...", "🔍 Search alias / code / IP..."),
        ["dev.search_tip"] = ("搜索备注名 / 设备码 / IP...", "搜尋備註名 / 裝置碼 / IP...", "Search by alias, device code, or IP..."),
        ["dev.refresh_online"] = ("↻ 刷新在线状态", "↻ 重新整理線上狀態", "↻ Refresh Online Status"),
        ["dev.empty_title"] = ("尚未添加受控设备", "尚未新增受控裝置", "No Saved Devices Yet"),
        ["dev.empty_nomatch"] = ("没有匹配的设备", "沒有符合的裝置", "No Matching Devices"),
        ["dev.empty_desc"] = ("将家里、公司或服务器的 Mac / Windows 电脑添加到设备列表，保存备注名与密码后即可随时一键并发操控。", "將家裡、公司或伺服器的 Mac / Windows 電腦新增到裝置清單，儲存備註名與密碼後即可隨時一鍵並發操控。", "Add your home, office, or server computers here with saved names and passwords for 1-click concurrent control."),
        ["dev.add_first"] = ("＋ 添加第一台受控设备", "＋ 新增第一台受控裝置", "+ Add First Device"),
        ["dev.drawer_title"] = ("并行操控工作台:", "並行操控工作台:", "Active Workspace:"),
        ["dev.drawer_refresh"] = ("刷新应用列表", "重新整理應用清單", "Refresh Apps"),
        ["dev.unstar_tip"] = ("取消星标置顶", "取消星標置頂", "Unpin favorite"),
        ["dev.star_tip"] = ("星标置顶", "星標置頂", "Pin as favorite"),
        ["dev.remove_tip"] = ("从设备列表移除", "從裝置清單移除", "Remove device"),
        ["dev.status_controlling"] = ("● 操控中 · {0}", "● 操控中 · {0}", "● Controlling · {0}"),
        ["dev.status_connected"] = ("已连接", "已連線", "Connected"),
        ["dev.status_connecting"] = ("正在建立连接...", "正在建立連線...", "Connecting..."),
        ["dev.saved_pw_tag"] = (" · 已记住密码", " · 已記住密碼", " · Saved PIN"),
        ["dev.pick_apps_count"] = ("挑应用 ({0})", "選應用 ({0})", "Apps ({0})"),
        ["dev.remote_desktop"] = ("远程桌面", "遠端桌面", "Desktop"),
        ["dev.one_click_conn"] = ("⚡ 一键连接", "⚡ 一鍵連線", "⚡ Connect"),
        ["dev.drawer_conn_sec"] = ("⏳ 正在连接 {0}：{1} （已等待 {2}s）", "⏳ 正在連線 {0}：{1} （已等待 {2}s）", "⏳ Connecting to {0}: {1} ({2}s)"),
        ["dev.drawer_conn"] = ("⏳ 正在连接 {0}：{1}", "⏳ 正在連線 {0}：{1}", "⏳ Connecting to {0}: {1}"),
        ["dev.drawer_syncing"] = ("正在同步 {0} 上的可共享应用列表...", "正在同步 {0} 上的可共享應用清單...", "Loading shareable apps on {0}..."),
        ["dev.app_win_count"] = ("{0} 个窗口", "{0} 個視窗", "{0} win"),

        // Device Book Store
        ["online.lan"] = ("局域网在线", "區域網路線上", "LAN Online"),
        ["online.wan"] = ("远程在线", "遠端線上", "Remote Online"),
        ["online.offline"] = ("离线/待机", "離線/待機", "Offline"),
        ["tier.lan"] = ("局域网直连", "區域網路直連", "LAN Direct"),
        ["tier.p2p"] = ("P2P 直连", "P2P 直連", "P2P Direct"),
        ["tier.relay"] = ("中继保底", "中繼備援", "Relay"),
        ["book.ticket_with_code"] = ("{0} (直连串)", "{0} (直連線串)", "{0} (Direct Link)"),
        ["book.ticket_only"] = ("跨网直连串 (openuu://…)", "跨網直連線串 (openuu://…)", "Direct Link (openuu://...)"),
        ["book.default_pc"] = ("远程电脑", "遠端電腦", "Remote PC"),
        ["book.default_device"] = ("远程设备 ({0})", "遠端裝置 ({0})", "Remote Device ({0})"),

        // Page 3: Security & Quality
        ["sec.capture_title"] = ("画面流畅度与被控窗口捕获", "畫面流暢度與被控視窗擷取", "Smoothness & Window Capture"),
        ["sec.max_fps_label"] = ("最高帧率档位:", "最高幀率檔位:", "Max Frame Rate:"),
        ["sec.fps30"] = ("30 FPS (省流最稳)", "30 FPS (省流最穩)", "30 FPS (Saver)"),
        ["sec.fps45"] = ("45 FPS (均衡推荐)", "45 FPS (均衡推薦)", "45 FPS (Balanced)"),
        ["sec.fps60"] = ("60 FPS (局域网丝滑)", "60 FPS (區域網路絲滑)", "60 FPS (Ultra)"),
        ["sec.fps_unlimited"] = ("无上限", "無上限", "Unlimited"),
        ["sec.host_quality"] = ("被控端最高画质", "被控端最高畫質", "Maximum host quality"),
        ["sec.host_bitrate"] = ("被控端码率上限", "被控端位元率上限", "Host bitrate cap"),
        ["sec.host_bitrate_hint"] = ("0–120 Mbps（0 为自动）", "0–120 Mbps（0 為自動）", "0–120 Mbps (0 = Auto)"),
        ["sec.dyn_res"] = ("动态分辨率加速（高速滚动/跨网中继时智能调节采样，静止恢复超清锐利文字）", "動態解析度加速（高速捲動/跨網中繼時智慧調節取樣，靜止恢復超清銳利文字）", "Dynamic resolution boost (adapts while scrolling/relayed; restores crisp text at rest)"),
        ["sec.debug_hud"] = ("显示单行画面监控浮窗（FPS、码率、间隔、编码、缩放与解码耗时）", "顯示單行畫面監控浮窗（FPS、碼率、間隔、編碼、縮放與解碼耗時）", "Show a single-line video HUD (FPS, bitrate, gap, codec, scale, and decode time)"),
        ["sec.hud_position"] = ("监控浮窗位置", "監控浮窗位置", "HUD position"),
        ["hud.pos.top_left"] = ("左上", "左上", "Top left"),
        ["hud.pos.top_center"] = ("中上", "中上", "Top center"),
        ["hud.pos.top_right"] = ("右上", "右上", "Top right"),
        ["hud.pos.bottom_left"] = ("左下", "左下", "Bottom left"),
        ["hud.pos.bottom_center"] = ("中下", "中下", "Bottom center"),
        ["hud.pos.bottom_right"] = ("右下", "右下", "Bottom right"),
        ["sec.synergy_title"] = ("多机键鼠、远端音频与剪贴板无缝协同", "多機鍵鼠、遠端音訊與剪貼簿無縫協同", "Input, Remote Audio & Clipboard Synergy"),
        ["sec.remote_audio"] = ("远端音频实时传输（将当前远控应用或整屏桌面声音实时传至控制端）", "遠端音訊即時傳輸（將目前遠控應用或全螢幕桌面聲音即時傳至控制端）", "Stream remote audio (forward app or full desktop audio to controller)"),
        ["sec.mute_host_audio"] = ("远控传声时被控端电脑自动静音（断开远控后自动恢复本机外放）", "遠控傳聲時被控端電腦自動靜音（中斷遠控後自動恢復本機外放）", "Auto-mute host speakers while streaming audio (restored on disconnect)"),
        ["sec.clipboard_sync"] = ("跨多机双向剪贴板同步（复制文字 / 图片 / 文件自动同步至所有已连设备）", "跨多機雙向剪貼簿同步（複製文字 / 圖片 / 檔案自動同步至所有已連裝置）", "Bidirectional clipboard sync (auto-sync text, images & files across hosts)"),
        ["sec.notif_sync"] = ("远端消息通知横幅与本地任务栏独立图标未读红点同步", "遠端訊息通知橫幅與本機工作列獨立圖示未讀紅點同步", "Sync remote notification banners and taskbar unread badge counts"),
        ["sec.map_ctrl_cmd"] = ("操控 Mac 时智能将 Ctrl 快捷键映射为 Mac Command (⌘) 键（复制/粘贴/撤销/全选与 Windows 习惯一致）", "操控 Mac 時智慧將 Ctrl 快速鍵對應為 Mac Command (⌘) 鍵（複製/貼上/復原/全選與 Windows 習慣一致）", "Map Ctrl shortcuts to Mac Command (⌘) when controlling macOS"),
        ["sec.silent_click"] = ("静默点击模式（点击后归位本机光标）", "靜默點擊模式（點擊後歸位本機游標）", "Silent click mode (restore host cursor after click)"),
        ["sec.hover_cursor"] = ("同步远端光标形状", "同步遠端游標形狀", "Sync remote cursor shape"),
        ["sec.prevent_sleep"] = ("被控期间阻止休眠息屏", "被控期間阻止休眠熄屏", "Prevent sleep while hosting"),
        ["sec.env_title"] = ("本机作为 Windows 被控端环境状态", "本機作為 Windows 被控端環境狀態", "Windows Host Environment Status"),
        ["sec.env_dwm"] = ("✅  DWM 独立窗口合成捕获 (PW_RENDERFULLCONTENT) + DXGI 高速桌面复制：已就绪（无需额外弹窗授权）", "✅  DWM 獨立視窗合成擷取 (PW_RENDERFULLCONTENT) + DXGI 高速桌面複製：已就緒（無需額外彈窗授權）", "✅  DWM per-window capture + DXGI Desktop Duplication: Ready"),
        ["sec.env_mf"] = ("✅  Media Foundation 低延迟 H.264 / HEVC 编解码管线：已就绪", "✅  Media Foundation 低延遲 H.264 / HEVC 編解碼管線：已就緒", "✅  Media Foundation low-latency H.264 / HEVC pipeline: Ready"),
        ["sec.env_uipi_std"] = ("ℹ  管理员窗口控制权限 (UIPI)：当前以普通用户运行（可正常操控微信/浏览器/常规软件；如需操控管理员窗口可提权重启）", "ℹ  管理員視窗控制權限 (UIPI)：目前以一般使用者執行（可正常操控一般軟體；如需操控管理員視窗可提權重啟）", "ℹ  Elevated window input (UIPI): Running as standard user (restart as Admin to control elevated apps)"),
        ["sec.env_uipi_admin"] = ("✅  管理员窗口控制权限 (UIPI)：已处于管理员权限（可操控本机所有管理员窗口与系统工具）", "✅  管理員視窗控制權限 (UIPI)：已處於系統管理員權限（可操控本機所有管理員視窗與系統工具）", "✅  Elevated window input (UIPI): Running as Administrator (full control over all windows)"),
        ["sec.relaunch_admin_btn"] = ("以管理员重启", "以管理員重啟", "Restart as Admin"),
        ["sec.trusted_heading"] = ("已信任免密证书设备白名单 ({0})", "已信任免密憑證裝置白名單 ({0})", "Trusted Certificate Whitelist ({0})"),
        ["sec.revoke_trust"] = ("撤销免密授权", "撤銷免密授權", "Revoke Trust"),
        ["sec.update_title"] = ("版本维护与自动更新", "版本維護與自動更新", "Version & Auto-Update"),
        ["sec.update_policy_label"] = ("自动检查策略：", "自動檢查策略：", "Auto-Check Policy:"),
        ["sec.update_channel_label"] = ("更新通道：", "更新通道：", "Update Channel:"),

        // Page 4: Network & Logs
        ["net.wan_title"] = ("跨网连接与服务域名配置（局域网 mDNS ➔ 原生公网 IPv6 ➔ STUN 打洞 ➔ 专属中继 ➔ 全球节点保底）", "跨網連線與服務網域設定（區域網路 mDNS ➔ 原生公網 IPv6 ➔ STUN 打洞 ➔ 專屬中繼 ➔ 全球節點備援）", "WAN Routing & Server Configuration (LAN mDNS ➔ IPv6 ➔ STUN P2P ➔ Relay ➔ Global Fallback)"),
        ["net.coord_label"] = ("设备码寻址 (Coord):", "裝置碼尋址 (Coord):", "Signaling (Coord):"),
        ["net.relay_label"] = ("打洞与中继 (Relay):", "打洞與中繼 (Relay):", "Traversal (Relay):"),
        ["net.token_label"] = ("中继鉴权 Token:", "中繼驗證 Token:", "Relay Auth Token:"),
        ["net.token_ph"] = ("可选鉴权令牌", "選填驗證權杖", "Optional auth token"),
        ["net.public_fallback"] = ("保留全球公共节点作为终极兜底", "保留全球公共節點作為終極備援", "Allow global public relay fallback"),
        ["net.allow_insecure"] = ("允许自签 TLS 证书", "允許自簽 TLS 憑證", "Allow self-signed TLS"),
        ["net.use_public"] = ("使用公共服务域名", "使用公共服務網域", "Use Public Servers"),
        ["net.save_btn"] = ("保存网络配置", "儲存網路設定", "Save Network Config"),
        ["net.selfhost_title"] = ("🖧  自建专属机房 · AI 自动部署提示词", "🖧  自建專屬機房 · AI 自動部署提示詞", "🖧  Self-Host Relay · AI Deployment Prompt"),
        ["net.prompt_copied_badge"] = ("  ✓ 已复制提示词", "  ✓ 已複製提示詞", "  ✓ Prompt Copied"),
        ["net.copy_prompt_btn"] = ("仅复制提示词", "僅複製提示詞", "Copy Prompt"),
        ["net.copy_open_gh_btn"] = ("复制提示词并打开 GitHub", "複製提示詞並開啟 GitHub", "Copy & Open GitHub"),
        ["net.log_copied_gh"] = ("[自建机房] 已复制 AI 部署提示词并打开 GitHub 仓库页面", "[自建機房] 已複製 AI 部署提示詞並開啟 GitHub 倉庫頁面", "[Self-Host] Copied AI deploy prompt and opened GitHub"),
        ["net.log_copied_only"] = ("[自建机房] 已复制 AI 部署提示词，可直接发送给 AI 助手自动部署", "[自建機房] 已複製 AI 部署提示詞，可直接傳送給 AI 助手自動部署", "[Self-Host] Copied AI deploy prompt to clipboard"),
        ["net.logs_title"] = ("实时分级诊断日志", "即時分級診斷日誌", "Real-Time Diagnostic Logs"),
        ["net.copy_report"] = ("复制诊断报告", "複製診斷報告", "Copy Report"),
        ["net.open_log_dir"] = ("打开日志目录", "開啟日誌目錄", "Open Log Folder"),
        ["net.selfhost_prompt"] = (
            """
            请帮我部署一套私有的 OpenUU 跨网寻址（Coord）与打洞中继（Relay）服务器。
            开源仓库地址：https://github.com/x6nux-oss/OpenUU （请先拉取或阅读仓库下的 deploy/ 目录与 README.md）。

            部署要求：
            1. 云服务器方案请参考 `deploy/docker-compose.yml`、`deploy/Dockerfile.coord` 与 `deploy/Caddyfile`；零暴露公网 IP 方案请参考 `deploy/cloudflare-worker` 与 `deploy/cloudflare-relay-worker`（Cloudflare Workers + D1 + Tunnel）。
            2. 先向我确认服务器 SSH 信息与解析好的 Coord / Relay 二级域名（或是否采用纯 IP 自签证书 / Cloudflare 方案）。
            3. 自动完成容器构建启动、HTTPS 证书签发、端口放行（TCP 80/443，UDP 443/3478/7842）及中继鉴权 Bearer Token 配置，并验证 `/health` 接口返回正常。
            4. 部署完成后，直接输出需要填入 OpenUU「网络与日志」页面的三项配置：设备码寻址 (Coord URL)、打洞与中继 (Relay URL)、中继鉴权 Token。
            """,
            """
            請幫我部署一套私有的 OpenUU 跨網尋址（Coord）與打洞中繼（Relay）伺服器。
            開源倉庫網址：https://github.com/x6nux-oss/OpenUU （請先拉取或閱讀倉庫下的 deploy/ 目錄與 README.md）。

            部署需求：
            1. 雲端伺服器方案請參考 `deploy/docker-compose.yml`、`deploy/Dockerfile.coord` 與 `deploy/Caddyfile`；零暴露公網 IP 方案請參考 `deploy/cloudflare-worker` 與 `deploy/cloudflare-relay-worker`（Cloudflare Workers + D1 + Tunnel）。
            2. 先向我確認伺服器 SSH 資訊與解析好的 Coord / Relay 子網域（或是否採用純 IP 自簽憑證 / Cloudflare 方案）。
            3. 自動完成容器建置啟動、HTTPS 憑證簽發、連接埠放行（TCP 80/443，UDP 443/3478/7842）及中繼驗證 Bearer Token 設定，並驗證 `/health` 介面回傳正常。
            4. 部署完成後，直接輸出需要填入 OpenUU「網路與日誌」頁面的三項設定：裝置碼尋址 (Coord URL)、打洞與中繼 (Relay URL)、中繼驗證 Token。
            """,
            """
            Please help me deploy a private OpenUU WAN Signaling (Coord) and Traversal Relay server.
            Repository: https://github.com/x6nux-oss/OpenUU (please review the deploy/ directory and README.md first).

            Requirements:
            1. For VPS deployment, follow `deploy/docker-compose.yml`, `deploy/Dockerfile.coord`, and `deploy/Caddyfile`; for zero-exposed-IP deployment, follow `deploy/cloudflare-worker` and `deploy/cloudflare-relay-worker` (Cloudflare Workers + D1 + Tunnel).
            2. Confirm my server SSH details and DNS records for the Coord / Relay subdomains (or IP self-signed / Cloudflare mode) before making changes.
            3. Build and start the services, issue HTTPS certificates, open required ports (TCP 80/443, UDP 443/3478/7842), configure the relay Bearer Token, and verify `/health` responds normally.
            4. When done, output the three values to paste into OpenUU's "Network & Logs" tab: Signaling (Coord URL), Traversal (Relay URL), and Relay Auth Token.
            """
        ),

        // Log Levels
        ["log.debug"] = ("全部 (DEBUG+)", "全部 (DEBUG+)", "All (DEBUG+)"),
        ["log.info"] = ("常规 (INFO+)", "一般 (INFO+)", "Info (INFO+)"),
        ["log.warn"] = ("警告 (WARN+)", "警告 (WARN+)", "Warn (WARN+)"),
        ["log.error"] = ("仅错误 (ERROR)", "僅錯誤 (ERROR)", "Errors Only"),

        // Updater & Update Dialog
        ["upd.channel.stable"] = ("稳定版（推荐）", "穩定版（推薦）", "Stable (Recommended)"),
        ["upd.channel.beta"] = ("测试版（Beta，含实验性功能）", "測試版（Beta，含實驗性功能）", "Beta (Experimental)"),
        ["upd.channel.dev"] = ("开发版（Dev，自动构建）", "開發版（Dev，自動建置）", "Dev (Automatic Builds)"),
        ["upd.sheet.beta_badge"] = ("测试版 Beta", "測試版 Beta", "Beta"),
        ["upd.policy.launch_daily"] = ("打开时与每天自动检查（推荐）", "開啟時與每天自動檢查（推薦）", "On Launch & Daily (Recommended)"),
        ["upd.policy.daily"] = ("每天自动检查一次", "每天自動檢查一次", "Once Daily"),
        ["upd.policy.manual"] = ("仅手动检查", "僅手動檢查", "Manual Only"),
        ["upd.current_ver_full"] = ("当前客户端版本：{0}", "目前用戶端版本：{0}", "Current Version: {0}"),
        ["upd.status_not_checked"] = ("  ·  尚未检查更新", "  ·  尚未檢查更新", "  ·  Not checked yet"),
        ["upd.status.current"] = ("当前版本 {0}", "目前版本 {0}", "Current {0}"),
        ["upd.status.last_checked"] = ("上次检查：{0}", "上次檢查：{0}", "Last checked: {0}"),
        ["upd.status.checking"] = ("正在检查新版本...", "正在檢查新版本...", "Checking for updates..."),
        ["upd.status.found"] = ("发现新版本 {0}（当前 {1}）", "發現新版本 {0}（目前 {1}）", "Update {0} available (current {1})"),
        ["upd.status.latest"] = ("当前已是最新版本 ({0})", "目前已是最新版本 ({0})", "Up to date ({0})"),
        ["upd.status.failed"] = ("检查更新失败：{0}", "檢查更新失敗：{0}", "Update check failed: {0}"),
        ["upd.err.unreachable"] = ("无法连接更新服务器", "無法連線更新伺服器", "Cannot reach update server"),
        ["upd.dl.connecting"] = ("正在连接下载节点...", "正在連線下載節點...", "Connecting to download server..."),
        ["upd.dl.progress"] = ("正在下载更新包：{0:F1} / {1:F1} MB ({2:F0}%)", "正在下載更新套件：{0:F1} / {1:F1} MB ({2:F0}%)", "Downloading update: {0:F1} / {1:F1} MB ({2:F0}%)"),
        ["upd.dl.progress_unknown"] = ("正在下载更新包：{0:F1} MB...", "正在下載更新套件：{0:F1} MB...", "Downloading update: {0:F1} MB..."),
        ["upd.dl.verifying"] = ("正在校验安装包完整性 (SHA-256)...", "正在驗證安裝套件完整性 (SHA-256)...", "Verifying package integrity (SHA-256)..."),
        ["upd.dl.sha_mismatch"] = ("安装包 SHA-256 校验不一致，已中止覆盖更新。", "安裝套件 SHA-256 驗證不一致，已中止覆蓋更新。", "Package SHA-256 mismatch. Update aborted."),
        ["upd.dl.silent_upgrade"] = ("正在静默升级新版本 ({0}) 并自动重启...", "正在靜默升級新版本 ({0}) 並自動重啟...", "Installing update ({0}) and restarting..."),
        ["upd.dl.extracting"] = ("正在解压新版本文件...", "正在解壓縮新版本檔案...", "Extracting update files..."),
        ["upd.dl.replacing"] = ("正在替换新版本 ({0}) 并自动重启...", "正在替換新版本 ({0}) 並自動重啟...", "Applying update ({0}) and restarting..."),
        ["upd.dl.failed"] = ("自动更新失败：{0}（可点击「浏览器下载」手动解压覆盖）", "自動更新失敗：{0}（可點擊「瀏覽器下載」手動安裝）", "Auto-update failed: {0} (use \"Browser Download\" to update manually)"),
        ["upd.log.skipped"] = ("[更新] 已忽略版本 v{0}", "[更新] 已忽略版本 v{0}", "[Update] Skipped v{0}"),
        ["upd.log.found"] = ("[更新] 发现新版本 {0}", "[更新] 發現新版本 {0}", "[Update] Found new version {0}"),
        ["upd.log.check_fail"] = ("[更新] 检查更新失败: {0}", "[更新] 檢查更新失敗: {0}", "[Update] Check failed: {0}"),
        ["upd.log.auto_err"] = ("[更新] 自动更新异常: {0}", "[更新] 自動更新異常: {0}", "[Update] Auto-update error: {0}"),
        ["upd.btn.view_upgrade"] = ("查看更新内容 / 一键更新", "檢視更新內容 / 一鍵更新", "Release Notes / Update"),
        ["upd.btn.view_notes"] = ("查看版本说明", "檢視版本說明", "View Release Notes"),
        ["upd.btn.checking"] = ("正在检查...", "正在檢查...", "Checking..."),
        ["upd.btn.check_now"] = ("立即检查更新", "立即檢查更新", "Check for Updates"),
        ["upd.dlg.title"] = ("OpenUU 版本更新", "OpenUU 版本更新", "OpenUU Software Update"),
        ["upd.dlg.notes_title"] = ("更新内容说明", "更新內容說明", "Release Notes"),
        ["upd.dlg.cancel_dl"] = ("取消下载", "取消下載", "Cancel"),
        ["upd.dlg.skip"] = ("忽略此版本", "忽略此版本", "Skip Version"),
        ["upd.dlg.browser"] = ("浏览器下载", "瀏覽器下載", "Browser Download"),
        ["upd.dlg.one_click"] = ("⬇ 一键下载并重启更新", "⬇ 一鍵下載並重啟更新", "⬇ Download & Restart"),
        ["upd.dlg.installing"] = ("正在更新...", "正在更新...", "Updating..."),
        ["upd.dlg.recheck"] = ("🔄 重新检查更新", "🔄 重新檢查更新", "🔄 Check Again"),
        ["upd.dlg.found_heading"] = ("发现新版本 {0}", "發現新版本 {0}", "Update {0} Available"),
        ["upd.dlg.meta_ver"] = ("当前版本：{0}", "目前版本：{0}", "Current: {0}"),
        ["upd.dlg.meta_date"] = ("发布日期：{0}", "發布日期：{0}", "Released: {0}"),
        ["upd.dlg.meta_size"] = ("安装包：{0}", "安裝套件：{0}", "Size: {0}"),
        ["upd.dlg.no_notes"] = ("暂无详细更新说明，可点击左下角前往 GitHub Releases 查看完整变更记录。", "尚無詳細更新說明，可點擊左下角前往 GitHub Releases 檢視完整變更記錄。", "No release notes provided. Visit GitHub Releases for full details."),

        // Anti-Fraud Warning Dialog
        ["fraud.title"] = ("防诈骗安全警示", "防詐騙安全警示", "Anti-Scam Security Warning"),
        ["fraud.subtitle"] = ("开启本机被控前，请务必仔细阅读以下反诈提醒", "開啟本機被控前，請務必仔細閱讀以下防詐提醒", "Please read carefully before allowing remote control of this PC"),
        ["fraud.banner"] = ("凡是陌生人要求您安装或使用本程序开启远程控制，100% 是电信网络诈骗！谨防受骗！", "凡是陌生人要求您安裝或使用本程式開啟遠端控制，100% 是電信網路詐騙！謹防受騙！", "If any stranger asks you to install or enable remote control, it is 100% a scam! Stay alert!"),
        ["fraud.p1_title"] = ("• 公检法等国家公权力机关绝不会让您使用本程序！", "• 檢警司法等公權力機關絕不會讓您使用本程式！", "• Law enforcement and government agencies will NEVER ask for remote access!"),
        ["fraud.p1_body"] = ("公安、检察院、法院、银保监、税务等任何机关绝不会“线上办案”，更不会以涉嫌违法、安全账户清查、征信修复等名义要求您开启屏幕共享或远程控制。", "警方、檢察官、法院、金管或稅務等任何機關絕不會「線上辦案」，更不會以涉案清查或安全帳戶為由要求您開啟螢幕共享或遠端控制。", "Police, courts, tax authorities, and banks will never handle cases remotely or ask for screen sharing to verify accounts or fix credit."),
        ["fraud.p2_title"] = ("• 陌生“客服 / 理赔 / 退订扣费”引导远控统统都是骗子！", "• 陌生「客服 / 理賠 / 取消扣款」引導遠控全都是詐騙！", "• Strangers claiming to be \"Support / Refunds / Cancel Subscription\" are scammers!"),
        ["fraud.p2_body"] = ("凡自称“关闭微信/抖音百万保障或保险自动扣费、电商快递理赔、机票退改签、网贷提额、刷单返利”并引导开启被控的，请立即挂断电话！", "凡自稱「取消保險自動扣款、網購退款理賠、機票改簽、解除分期」並引導開啟遠控的，請立即掛斷電話！", "Hang up immediately if anyone claims you must enable remote access to cancel auto-billing, process refunds, change flights, or resolve delivery issues."),
        ["fraud.p3_title"] = ("• 开启被控等同交出电脑画面与键鼠控制权", "• 開啟被控等同交出電腦畫面與鍵鼠控制權", "• Enabling Host grants full screen visibility and keyboard/mouse control"),
        ["fraud.p3_body"] = ("请仅对您本人设备或完全信任的亲友同事开启；远控期间切勿查看短信验证码，切勿输入银行卡、支付宝或微信支付密码！", "請僅對您本人裝置或完全信任的親友同事開啟；遠控期間切勿查看簡訊驗證碼，切勿輸入銀行卡或行動支付密碼！", "Only allow access to your own devices or people you completely trust. Never enter banking passwords or SMS verification codes while sharing."),
        ["fraud.hotline"] = ("📞 如遇他人诱导开启，请立即点击「取消开启」并拨打 96110 反诈专线核实。", "📞 如遇他人誘導開啟，請立即點擊「取消開啟」並撥打反詐騙專線核實。", "📞 If anyone pressured you into enabling this, click \"Cancel\" immediately and contact local anti-fraud support."),
        ["fraud.dont_show"] = ("下次不再出现此提示", "下次不再出現此提示", "Don't show this warning again"),
        ["fraud.cancel"] = ("取消开启", "取消開啟", "Cancel"),
        ["fraud.confirm_countdown"] = ("我知道了 ({0}s)", "我知道了 ({0}s)", "I Understand ({0}s)"),
        ["fraud.confirm"] = ("我知道了", "我知道了", "I Understand"),

        // Device Editor Dialog
        ["editor.win_title"] = ("管理受控端设备", "管理受控端裝置", "Manage Remote Device"),
        ["editor.add_heading"] = ("添加受控端设备", "新增受控端裝置", "Add Remote Device"),
        ["editor.edit_heading"] = ("编辑受控端设备", "編輯受控端裝置", "Edit Remote Device"),
        ["editor.subtitle"] = ("保存设备代码或连接串与密码后，支持随时一键免输并发操控", "儲存裝置代碼或連線串與密碼後，支援隨時一鍵免輸並發操控", "Save the code or link and password for instant 1-click concurrent control"),
        ["editor.alias_label"] = ("设备备注名称", "裝置備註名稱", "Device Alias"),
        ["editor.alias_ph"] = ("例如：家里主机 / 公司 Mac Studio / 工作室电脑", "例如：家裡主機 / 公司 Mac Studio / 工作室電腦", "e.g. Home PC / Office Mac Studio"),
        ["editor.target_label"] = ("设备代码 / openuu://直连串 / IP或域名", "裝置代碼 / openuu://直連線串 / IP或網域", "Device Code / openuu:// Link / IP"),
        ["editor.target_ph"] = ("输入 9 位设备码或 IP", "輸入 9 位裝置碼或 IP", "9-digit code or IP"),
        ["editor.port_label"] = ("端口", "連接埠", "Port"),
        ["editor.pw_label"] = ("保存访问密码（保存后一键免输连接）", "儲存存取密碼（儲存後一鍵免輸連線）", "Access Password (for 1-click connect)"),
        ["editor.pw_ph"] = ("可留空", "可留空", "Optional"),
        ["editor.group_label"] = ("所属分组", "所屬分組", "Group"),
        ["editor.notes_label"] = ("备注说明（可选）", "備註說明（選填）", "Notes (optional)"),
        ["editor.notes_ph"] = ("可选备注信息", "選填備註資訊", "Optional notes"),
        ["editor.favorite_chk"] = ("星标置顶到常用列表首位", "星標置頂到常用清單首位", "Pin to top of frequent devices"),
        ["editor.save_btn"] = ("保存设备", "儲存裝置", "Save Device"),

        // ProxyWindow & DragOut Transfer
        ["proxy.syncing"] = ("正在同步远端应用画面...", "正在同步遠端應用畫面...", "Syncing remote app display..."),
        ["proxy.hevc_missing_title"] = ("系统缺少 HEVC 解码器，正在尝试回退 H.264...", "系統缺少 HEVC 解碼器，正在嘗試回退 H.264...", "HEVC decoder unavailable — falling back to H.264..."),
        ["proxy.hevc_missing_hint"] = ("已请求远端切换为 H.264 编码。若画面仍未恢复，请将远端 OpenUU 升级至最新版本，或在 Microsoft Store 安装 HEVC 视频扩展。", "已請求遠端切換為 H.264 編碼。若畫面仍未恢復，請將遠端 OpenUU 升級至最新版本，或在 Microsoft Store 安裝 HEVC 視訊延伸模組。", "Requested H.264 from the remote host. If video still does not appear, update OpenUU on the remote host or install HEVC Video Extensions from Microsoft Store."),
        ["proxy.close_remote"] = ("✕ 关对端窗", "✕ 關對端窗", "✕ Close App"),
        ["proxy.close_remote_tip"] = ("关闭被控端上的这个软件窗口 (⌘W / Alt+F4)", "關閉被控端上的這個軟體視窗 (⌘W / Alt+F4)", "Close this window on the remote computer (⌘W / Alt+F4)"),
        ["proxy.default_title"] = ("远程窗口", "遠端視窗", "Remote Window"),
        ["proxy.audio_on_tip"] = ("远端声音已开启（点击静音）", "遠端聲音已開啟（點擊靜音）", "Remote audio on (click to mute)"),
        ["proxy.audio_muted_tip"] = ("远端声音已静音（点击开启声音）", "遠端聲音已靜音（點擊開啟聲音）", "Remote audio muted (click to unmute)"),
        ["proxy.hud_tip"] = ("画面监控：单击开关，右键选择位置", "畫面監控：單擊開關，右鍵選擇位置", "Video HUD: click to toggle, right-click for position"),
        ["proxy.toolbar_display"] = ("显示", "顯示", "Display"),
        ["proxy.toolbar_hud"] = ("监控浮窗", "監控浮窗", "Video HUD"),
        ["proxy.toolbar_pin"] = ("固定工具栏", "固定工具列", "Pin toolbar"),
        ["proxy.toolbar_refresh"] = ("刷新画面", "重新整理畫面", "Refresh video"),
        ["proxy.fullscreen"] = ("全屏", "全螢幕", "Fullscreen"),
        ["proxy.restore"] = ("还原", "還原", "Restore"),
        ["proxy.fit"] = ("适应", "適應", "Fit"),
        ["proxy.fullscreen_tip"] = ("全屏 / 还原 (F11)", "全螢幕 / 還原 (F11)", "Fullscreen / restore (F11)"),
        ["proxy.fit_tip"] = ("在窗口内等比适应远端画面", "在視窗內等比適應遠端畫面", "Scale the remote image to fit this window"),
        ["proxy.close_stream"] = ("✕ 关投屏", "✕ 關投屏", "✕ Hide"),
        ["proxy.exit_desktop"] = ("✕ 退出远程", "✕ 結束遠端", "✕ Exit Remote"),
        ["proxy.close_stream_tip"] = ("仅关闭本机投屏窗口（不关闭被控端软件）", "僅關閉本機投屏視窗（不關閉被控端軟體）", "Close local mirror window only (keeps remote app running)"),
        ["proxy.waiting_stream"] = ("等待视频流...", "等待視訊串流...", "Waiting for video stream..."),
        ["proxy.drop_default"] = ("松手发送文件到远端窗口", "放開傳送檔案到遠端視窗", "Drop files to send to remote window"),
        ["proxy.drop_multi"] = ("松手发送 {0} 个文件到{1}", "放開傳送 {0} 個檔案到{1}", "Drop {0} files to send to {1}"),
        ["proxy.drop_single"] = ("松手发送文件到{0}", "放開傳送檔案到{0}", "Drop file to send to {0}"),
        ["proxy.drop_target_fallback"] = ("远端窗口", "遠端視窗", "remote window"),
        ["proxy.unread_desc"] = ("{0} ({1} 条未读)", "{0} ({1} 則未讀)", "{0} ({1} unread)"),
        ["proxy.hud_no_new_frames"] = ("暂无新帧", "暫無新畫格", "No new frames"),
        ["proxy.hud_waiting_picture"] = ("收帧中，等待画面", "收幀中，等待畫面", "Receiving frames, waiting for picture"),
        ["proxy.hud_live_fps"] = ("收{0}/采{1} FPS", "收{0}/採{1} FPS", "Rx {0}/Tx {1} FPS"),
        ["proxy.hud_idle_gap"] = ("间隔 -", "間隔 -", "Gap -"),
        ["proxy.hud_live_gap"] = ("最大间隔 {0}ms", "最大間隔 {0}ms", "Max gap {0}ms"),
        ["proxy.hud_single_line"] = ("{0} · {1} · {3} {4}×{5} {6:F2}× · 解码 {7:F1} ms · 间隔 {2}", "{0} · {1} · {3} {4}×{5} {6:F2}× · 解碼 {7:F1} ms · 間隔 {2}", "{0} · {1} · {3} {4}×{5} {6:F2}× · Dec {7:F1} ms · Gap {2}"),
        ["proxy.hud_line2"] = ("{0}: {1}×{2} ({3:F2}×) | 解码 {4:F2}ms", "{0}: {1}×{2} ({3:F2}×) | 解碼 {4:F2}ms", "{0}: {1}×{2} ({3:F2}×) | Dec {4:F2}ms"),
        ["proxy.hud_line3"] = ("逻辑: {0}×{1} pt | 帧: {2}KB({3})", "邏輯: {0}×{1} pt | 影格: {2}KB({3})", "Logical: {0}×{1} pt | Frame: {2}KB({3})"),
        ["proxy.log_click"] = ("发送点击 ({0:F0}, {1:F0}) win={2}", "傳送點擊 ({0:F0}, {1:F0}) win={2}", "Click ({0:F0}, {1:F0}) win={2}"),
        ["proxy.log_skip_file"] = ("跳过超大或无效文件: {0}", "略過過大或無效檔案: {0}", "Skipped oversized or invalid file: {0}"),
        ["proxy.log_sending_files"] = ("正在发送 {0} 个文件到远端窗口...", "正在傳送 {0} 個檔案到遠端視窗...", "Sending {0} file(s) to remote window..."),
        ["proxy.log_dragout"] = ("已接管拖出 {0} 个文件，可松手放到本机桌面/资源管理器", "已接管拖出 {0} 個檔案，可放開放到本機桌面/檔案總管", "Dragging {0} remote file(s) — drop onto Desktop or Explorer"),
        ["drag.receiving_placeholder"] = ("占位接收中", "佔位接收中", "Receiving"),
        ["drag.sending_out"] = ("正在传出", "正在傳出", "Transferring"),
        ["drag.completed"] = ("✓ 传输完成，已就绪 ({0})", "✓ 傳輸完成，已就緒 ({0})", "✓ Completed ({0})"),
        ["drag.failed"] = ("✕ 文件传输中断，已清理临时占位文件", "✕ 檔案傳輸中斷，已清理暫存佔位檔", "✕ Transfer interrupted; temporary file cleaned up"),
        ["drag.cancelled"] = ("已取消传输", "已取消傳輸", "Transfer cancelled"),
        ["drag.cancel_tip"] = ("取消传输", "取消傳輸", "Cancel transfer"),

        // AppState, Sessions, Host & Shared Logs
        ["app.log_admin_restored"] = ("[被控端] 已以管理员权限自动恢复本机被控监听", "[被控端] 已以管理員權限自動恢復本機被控監聽", "[Host] Automatically restored host listener as Administrator"),
        ["host.coord_off"] = ("未开启被控监听", "未開啟被控監聽", "Host listener off"),
        ["host.log_prefix"] = ("[被控端] {0}", "[被控端] {0}", "[Host] {0}"),
        ["input.log_prefix"] = ("[输入] {0}", "[輸入] {0}", "[Input] {0}"),
        ["clip.log_prefix"] = ("[剪贴板] {0}", "[剪貼簿] {0}", "[Clipboard] {0}"),
        ["clip.log_sync_files"] = ("[剪贴板] 正在向已连接设备同步 {0} 个文件...", "[剪貼簿] 正在向已連線裝置同步 {0} 個檔案...", "[Clipboard] Syncing {0} file(s) to connected peers..."),
        ["clip.applied_files"] = ("已同步对端文件到剪贴板，可直接 Ctrl+V 粘贴: {0}", "已同步對端檔案到剪貼簿，可直接 Ctrl+V 貼上: {0}", "Synced remote files to clipboard (Ctrl+V to paste): {0}"),
        ["clip.applied_text"] = ("已同步对端文本剪贴板 ({0} 字)", "已同步對端文字剪貼簿 ({0} 字)", "Synced remote clipboard text ({0} chars)"),
        ["clip.applied_img"] = ("已同步对端图片剪贴板 ({0} KB)", "已同步對端圖片剪貼簿 ({0} KB)", "Synced remote clipboard image ({0} KB)"),
        ["state.err_empty_target"] = ("请输入伙伴 9 位设备代码、openuu:// 连接串或 IP/域名", "請輸入夥伴 9 位裝置代碼、openuu:// 連線串或 IP/網域", "Enter a 9-digit device code, openuu:// link, or IP/host"),
        ["state.disconnected_all"] = ("已断开所有远程控制连接", "已中斷所有遠端控制連線", "Disconnected all remote sessions"),
        ["state.deleted_device"] = ("已从设备列表删除: {0}", "已從裝置清單刪除: {0}", "Removed device: {0}"),
        ["state.wan_saved_restart"] = ("[网络] 已保存跨网配置（重启被控服务后将向新服务器注册本机设备码）", "[網路] 已儲存跨網設定（重啟被控服務後將向新伺服器註冊本機裝置碼）", "[Network] WAN config saved (restart Host to re-register device code)"),
        ["state.wan_saved"] = ("[网络] 已保存跨网打洞与中继配置", "[網路] 已儲存跨網打洞與中繼設定", "[Network] WAN signaling & relay config saved"),
        ["state.host_start_fail"] = ("启动本机被控服务失败（请检查端口是否占用）", "啟動本機被控服務失敗（請檢查連接埠是否佔用）", "Failed to start Host service (check if port is in use)"),
        ["state.host_stopped"] = ("[被控端] 已停止本机被控监听", "[被控端] 已停止本機被控監聽", "[Host] Host listener stopped"),
        ["state.host_streams_stopped"] = ("[被控端] 已停止所有正在共享的画面", "[被控端] 已停止所有正在共享的畫面", "[Host] Stopped all active screen streams"),
        ["state.trust_revoked"] = ("已撤销信任授权: {0}", "已撤銷信任授權: {0}", "Revoked trust for: {0}"),
        ["state.host_applist_fail"] = ("[被控端] 获取应用列表失败: {0}", "[被控端] 取得應用清單失敗: {0}", "[Host] Failed to list apps: {0}"),
        ["state.host_pasted_drops"] = ("[被控端] 已接收并粘贴 {0} 个拖入文件", "[被控端] 已接收並貼上 {0} 個拖入檔案", "[Host] Received and pasted {0} dropped file(s)"),
        ["state.copied_code"] = ("已复制本机设备代码: {0}", "已複製本機裝置代碼: {0}", "Copied device code: {0}"),
        ["state.invite_text"] = ("【OpenUU 远程协助】\n设备代码：{0}\n访问密码：{1}", "【OpenUU 遠端協助】\n裝置代碼：{0}\n存取密碼：{1}", "[OpenUU Remote Support]\nDevice Code: {0}\nAccess PIN: {1}"),
        ["state.copied_invite"] = ("已复制本机设备代码与访问密码，可直接发送给伙伴", "已複製本機裝置代碼與存取密碼，可直接傳送給夥伴", "Copied device code and access password"),
        ["state.ticket_need_host"] = ("请先开启「允许控制本机」并等待 2 秒生成跨网连接串", "請先開啟「允許控制本機」並等待 2 秒產生跨網連線串", "Enable \"Allow Remote Control\" first and wait 2 seconds for the direct link"),
        ["state.copied_ticket"] = ("已复制 openuu:// 免寻址跨网连接串", "已複製 openuu:// 免尋址跨網連線串", "Copied openuu:// direct link"),
        ["state.copied_logs"] = ("[日志] 已复制诊断日志到剪贴板", "[日誌] 已複製診斷日誌到剪貼簿", "[Logs] Copied diagnostic logs to clipboard"),
        ["state.cleared_logs"] = ("[日志] 已清空诊断日志", "[日誌] 已清空診斷日誌", "[Logs] Diagnostic logs cleared"),
        ["state.admin_cancelled"] = ("已取消管理员提权重启", "已取消系統管理員提權重啟", "Administrator elevation cancelled"),
        ["state.host_start_cancelled"] = ("已取消开启本机被控", "已取消開啟本機被控", "Host activation cancelled"),

        // RemotePeerSession & Host Capture / Input / Notifications
        ["sess.disconnected"] = ("未连接", "未連線", "Not Connected"),
        ["sess.connecting_to"] = ("正在发起连接 {0}...", "正在發起連線 {0}...", "Connecting to {0}..."),
        ["sess.handshaking"] = ("正在握手...", "正在交握...", "Handshaking..."),
        ["sess.log_disconnected"] = ("[{0}] 已断开远程连接", "[{0}] 已中斷遠端連線", "[{0}] Disconnected"),
        ["sess.log_opening_app"] = ("[{0}] 正在打开远程应用: {1}...", "[{0}] 正在開啟遠端應用: {1}...", "[{0}] Opening remote app: {1}..."),
        ["sess.full_desktop_alias"] = ("整台桌面 ({0})", "整台桌面 ({0})", "Full Desktop ({0})"),
        ["host.input_pasted"] = ("已粘贴拖入文件: {0}", "已貼上拖入檔案: {0}", "Pasted dropped files: {0}"),
        ["host.input_no_win"] = ("收到远程输入，但目标窗口不存在 (win={0})", "收到遠端輸入，但目標視窗不存在 (win={0})", "Remote input dropped: target window not found (win={0})"),
        ["host.input_text"] = ("已输入文本: {0}", "已輸入文字: {0}", "Committed text: {0}"),
        ["host.uipi_admin_win"] = ("管理员窗口", "管理員視窗", "Elevated Window"),
        ["host.uipi_warn"] = ("权限受限：目标窗口「{0}」正以管理员权限运行，请在被控端点击「🛡 提权运行」", "權限受限：目標視窗「{0}」正以系統管理員權限執行，請在被控端點擊「🛡 提權執行」", "UIPI blocked: \"{0}\" is running as Administrator. Click \"🛡 Elevate\" on the host."),
        ["host.cap_start_desktop"] = ("开始传输整台电脑桌面 ({0}×{1})", "開始傳輸整台電腦桌面 ({0}×{1})", "Streaming full desktop ({0}×{1})"),
        ["host.cap_stop_desktop"] = ("已停止整台电脑桌面传输", "已停止整台電腦桌面傳輸", "Stopped full desktop stream"),
        ["host.cap_start_win"] = ("开始传输窗口: {0} - {1}", "開始傳輸視窗: {0} - {1}", "Streaming window: {0} - {1}"),
        ["host.cap_desktop_title"] = ("远程桌面 - {0}", "遠端桌面 - {0}", "Remote Desktop - {0}"),
        ["host.cat_menu"] = ("菜单", "選單", "Menu"),
        ["host.cat_full_desktop"] = ("整台电脑桌面 ({0})", "整台電腦桌面 ({0})", "Full Desktop ({0})"),
        ["host.cat_wechat"] = ("微信", "微信", "WeChat"),
        ["host.notif_unread"] = ("收到新消息（当前未读: {0}）", "收到新訊息（目前未讀: {0}）", "New message (unread: {0})"),
        ["client.notif_default"] = ("收到新消息", "收到新訊息", "New message"),
        ["video.hevc_missing"] = ("系统缺少 HEVC 解码器扩展，建议在 Microsoft Store 安装 HEVC 视频扩展或使用 H.264 链路", "系統缺少 HEVC 解碼器擴充功能，建議從 Microsoft Store 安裝 HEVC 視訊延伸模組或改用 H.264", "HEVC Video Extensions missing; install from Microsoft Store or switch to H.264"),
        ["video.vp9_missing"] = ("VP9 解码器不可用，已回退到 H.264/HEVC", "VP9 解碼器無法使用，已回退至 H.264/HEVC", "VP9 decoder unavailable; falling back to H.264/HEVC"),

        // Windows Background Service Mode (SYSTEM / Lock Screen / UAC / Auto-Start)
        ["home.service_badge"] = ("🛡 系统服务", "🛡 系統服務", "🛡 Service"),
        ["home.service_badge_tip"] = ("OpenUU 正以后台系统服务 (SYSTEM) 运行：支持开机未登录直连、锁屏输入密码解锁与 UAC 安全桌面控制", "OpenUU 正以後台系統服務 (SYSTEM) 執行：支援開機未登入直連、鎖定畫面輸入密碼解鎖與 UAC 安全桌面控制", "OpenUU is running as a SYSTEM background service: supports unattended boot, lock-screen unlock, and UAC prompts."),
        ["sec.env_svc_running"] = ("✅  后台系统服务 (SYSTEM)：已运行（支持开机自启、锁屏界面输入密码解锁与 UAC 弹窗操作）", "✅  後台系統服務 (SYSTEM)：執行中（支援開機自啟、鎖定畫面輸入密碼解鎖與 UAC 彈窗操作）", "✅  Background System Service (SYSTEM): Running (supports boot auto-start, lock-screen unlock & UAC)"),
        ["sec.env_svc_connecting"] = ("⏳  后台系统服务 (SYSTEM)：正在连接会话被控进程，请稍候...", "⏳  後台系統服務 (SYSTEM)：正在連線工作階段被控處理程序，請稍候...", "⏳  Background System Service (SYSTEM): Connecting to session host worker..."),
        ["sec.env_svc_stopped"] = ("⚠  后台系统服务 (SYSTEM)：已安装但未运行（启动后可支持锁屏输入密码解锁与开机自启）", "⚠  後台系統服務 (SYSTEM)：已安裝但未執行（啟動後可支援鎖定畫面解鎖與開機自啟）", "⚠  Background System Service (SYSTEM): Installed but stopped (start to enable lock-screen unlock & boot auto-start)"),
        ["sec.env_svc_not_installed"] = ("ℹ  后台系统服务 (SYSTEM)：未安装（锁屏点击进入密码框及 UAC 安全桌面会被系统拦截；建议安装服务）", "ℹ  後台系統服務 (SYSTEM)：未安裝（鎖定畫面點擊進入密碼框及 UAC 安全桌面會被系統攔截；建議安裝服務）", "ℹ  Background System Service (SYSTEM): Not installed (lock-screen password UI & UAC are blocked by Windows; install recommended)"),
        ["sec.svc_install_btn"] = ("安装系统服务", "安裝系統服務", "Install Service"),
        ["sec.svc_start_btn"] = ("启动服务", "啟動服務", "Start Service"),
        ["sec.svc_restart_btn"] = ("重启服务", "重啟服務", "Restart Service"),
        ["sec.svc_uninstall_btn"] = ("卸载服务", "解除安裝服務", "Uninstall Service"),
        ["sec.service_autostart"] = ("开机自动启动被控服务（重启后无需登录桌面即可远程连接与解锁）", "開機自動啟動被控服務（重啟後無需登入桌面即可遠端連線與解鎖）", "Auto-start Host at boot (connect & unlock remotely before Windows login)"),
        ["sec.launch_at_startup"] = ("开机自动启动 OpenUU（系统服务模式支持未登录自动运行）", "開機自動啟動 OpenUU（系統服務模式支援未登入自動執行）", "Launch OpenUU automatically at startup (pre-login ready in Service Mode)"),
        ["sec.auto_start_host"] = ("启动后自动开启被控远程（允许其他设备直接连接本机）", "啟動後自動開啟被控遠端（允許其他裝置直接連線本機）", "Automatically start Host Mode on launch (ready for remote connections)"),
        ["app.log_host_auto_started"] = ("[被控端] 启动后已自动开启被控远程监听", "[被控端] 啟動後已自動開啟被控遠端監聽", "[Host] Automatically started Host Mode on launch"),
        ["svc.log_autostart_on"] = ("[启动] 已开启开机自动启动", "[啟動] 已開啟開機自動啟動", "[Startup] Launch at startup enabled"),
        ["svc.log_autostart_off"] = ("[启动] 已关闭开机自动启动", "[啟動] 已關閉開機自動啟動", "[Startup] Launch at startup disabled"),
        ["svc.log_autostart_fail"] = ("[启动] 设置开机自启失败: {0}", "[啟動] 設定開機自啟失敗: {0}", "[Startup] Failed to update launch at startup: {0}"),
        ["host.secure_desktop_blocked"] = ("当前处于 Windows 锁屏/UAC 安全桌面，非系统服务模式无法访问；请在「安全与画质」安装后台系统服务", "目前處於 Windows 鎖定畫面/UAC 安全桌面，非系統服務模式無法存取；請在「安全與畫質」安裝後台系統服務", "Windows Secure Desktop (Lock Screen/UAC) blocked access; install OpenUU Background Service in Settings."),
        ["host.input_locked_single_win"] = ("Windows 当前处于锁屏/安全桌面，后台单窗口无法点击，请先切到「整台电脑桌面」解锁", "Windows 目前處於鎖定畫面/安全桌面，後台單視窗無法點擊，請先切到「整台電腦桌面」解鎖", "Windows is locked on Secure Desktop; switch to Full Desktop to unlock before interacting with single windows."),
        ["svc.log_installing"] = ("[服务] 正在迁移设备配置并安装 OpenUU 后台系统服务...", "[服務] 正在移轉裝置設定並安裝 OpenUU 後台系統服務...", "[Service] Migrating config and installing OpenUU Windows Service..."),
        ["svc.log_installed"] = ("[服务] 已安装并启动后台系统服务（现已支持锁屏解锁、UAC 与开机自启）", "[服務] 已安裝並啟動後台系統服務（現已支援鎖定畫面解鎖、UAC 與開機自啟）", "[Service] OpenUU Windows Service installed and running (lock screen, UAC & boot auto-start enabled)"),
        ["svc.log_install_fail"] = ("[服务] 安装系统服务失败: {0}", "[服務] 安裝系統服務失敗: {0}", "[Service] Failed to install service: {0}"),
        ["svc.log_starting"] = ("[服务] 正在启动 OpenUU 后台系统服务...", "[服務] 正在啟動 OpenUU 後台系統服務...", "[Service] Starting OpenUU Windows Service..."),
        ["svc.log_started"] = ("[服务] 后台系统服务已启动", "[服務] 後台系統服務已啟動", "[Service] OpenUU Windows Service started"),
        ["svc.log_start_fail"] = ("[服务] 启动系统服务失败: {0}", "[服務] 啟動系統服務失敗: {0}", "[Service] Failed to start service: {0}"),
        ["svc.log_restarting"] = ("[服务] 正在重启 OpenUU 后台系统服务...", "[服務] 正在重啟 OpenUU 後台系統服務...", "[Service] Restarting OpenUU Windows Service..."),
        ["svc.log_restarted"] = ("[服务] 后台系统服务已重启", "[服務] 後台系統服務已重啟", "[Service] OpenUU Windows Service restarted"),
        ["svc.log_uninstalling"] = ("[服务] 正在停止并卸载 OpenUU 后台系统服务...", "[服務] 正在停止並解除安裝 OpenUU 後台系統服務...", "[Service] Stopping and uninstalling OpenUU Windows Service..."),
        ["svc.log_uninstalled"] = ("[服务] 已卸载后台系统服务（已切回普通模式）", "[服務] 已解除安裝後台系統服務（已切回一般模式）", "[Service] OpenUU Windows Service uninstalled (switched back to standalone mode)"),
        ["svc.log_uninstall_fail"] = ("[服务] 卸载系统服务失败: {0}", "[服務] 解除安裝系統服務失敗: {0}", "[Service] Failed to uninstall service: {0}")
    };
}
