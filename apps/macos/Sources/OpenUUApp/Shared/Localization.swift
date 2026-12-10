import Combine
import Foundation

// MARK: - Language Models

enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case de = "de"
    case es = "es"
    case fr = "fr"
    case ptBR = "pt-BR"
    case ru = "ru"

    var id: String { rawValue }

    /// Native/localized label shown in the language selector.
    /// Specific languages always keep their autonym so users can always find their own language.
    var displayName: String {
        switch self {
        case .system: return L10n.t("lang.follow_system")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .de: return "Deutsch"
        case .es: return "Español"
        case .fr: return "Français"
        case .ptBR: return "Português (Brasil)"
        case .ru: return "Русский"
        }
    }
}

enum ResolvedLanguage: String, Sendable {
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case de = "de"
    case es = "es"
    case fr = "fr"
    case ptBR = "pt-BR"
    case ru = "ru"

    static func fromSystem() -> ResolvedLanguage {
        for raw in Locale.preferredLanguages {
            let norm = raw.lowercased().replacingOccurrences(of: "_", with: "-")
            if norm.hasPrefix("zh") {
                if norm.contains("hant") || norm.contains("-tw") || norm.contains("-hk") || norm.contains("-mo") {
                    return .zhHant
                }
                return .zhHans
            }
            if norm.hasPrefix("ja") { return .ja }
            if norm.hasPrefix("ko") { return .ko }
            if norm.hasPrefix("de") { return .de }
            if norm.hasPrefix("es") { return .es }
            if norm.hasPrefix("fr") { return .fr }
            if norm.hasPrefix("pt") { return .ptBR }
            if norm.hasPrefix("ru") { return .ru }
            if norm.hasPrefix("en") { return .en }
        }
        return .en
    }

    static func resolve(_ selection: AppLanguage) -> ResolvedLanguage {
        switch selection {
        case .system: return fromSystem()
        case .zhHans: return .zhHans
        case .zhHant: return .zhHant
        case .en: return .en
        case .ja: return .ja
        case .ko: return .ko
        case .de: return .de
        case .es: return .es
        case .fr: return .fr
        case .ptBR: return .ptBR
        case .ru: return .ru
        }
    }
}

extension Notification.Name {
    static let openuuLanguageDidChange = Notification.Name("ren.onekb.openuu.languageDidChange")
}

// MARK: - Thread-safe Runtime State

private final class L10nLockStore: @unchecked Sendable {
    static let shared = L10nLockStore()
    static let prefKey = "openuu.shared.appLanguage"

    private let lock = NSLock()
    private var _selection: AppLanguage
    private var _resolved: ResolvedLanguage

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.prefKey)
            ?? UserDefaults(suiteName: "ren.onekb.openuu")?.string(forKey: Self.prefKey)
            ?? AppLanguage.system.rawValue
        let sel = AppLanguage(rawValue: raw) ?? .system
        self._selection = sel
        self._resolved = ResolvedLanguage.resolve(sel)
    }

    var selection: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return _selection
    }

    var resolved: ResolvedLanguage {
        lock.lock()
        defer { lock.unlock() }
        return _resolved
    }

    func setSelection(_ sel: AppLanguage, persist: Bool) {
        lock.lock()
        _selection = sel
        _resolved = ResolvedLanguage.resolve(sel)
        lock.unlock()
        if persist {
            UserDefaults.standard.set(sel.rawValue, forKey: Self.prefKey)
        }
    }
}

@MainActor
final class AppLanguageManager: ObservableObject {
    static let shared = AppLanguageManager()

    @Published var selection: AppLanguage {
        didSet {
            guard selection != oldValue else { return }
            L10nLockStore.shared.setSelection(selection, persist: persistChanges)
            NotificationCenter.default.post(name: .openuuLanguageDidChange, object: selection)
        }
    }

    private var persistChanges: Bool = true

    private init() {
        self.selection = L10nLockStore.shared.selection
    }

    /// Used by out-of-process `--dock-proxy` helper processes to mirror the parent app's language.
    func applyExternalLanguage(_ rawValue: String) {
        let sel = AppLanguage(rawValue: rawValue) ?? .system
        persistChanges = false
        L10nLockStore.shared.setSelection(sel, persist: false)
        if selection != sel {
            selection = sel
        } else {
            NotificationCenter.default.post(name: .openuuLanguageDidChange, object: sel)
        }
    }
}

// MARK: - L10n Lookup & Core Message Translator

enum L10n {
    static var current: ResolvedLanguage {
        L10nLockStore.shared.resolved
    }

    static var selection: AppLanguage {
        L10nLockStore.shared.selection
    }

    private static func extraTable(for lang: ResolvedLanguage) -> [String: String]? {
        switch lang {
        case .ja: return l10nStrings_ja
        case .ko: return l10nStrings_ko
        case .de: return l10nStrings_de
        case .es: return l10nStrings_es
        case .fr: return l10nStrings_fr
        case .ptBR: return l10nStrings_ptBR
        case .ru: return l10nStrings_ru
        case .zhHans, .zhHant, .en: return nil
        }
    }

    static func t(_ key: String) -> String {
        let lang = current
        if let extra = extraTable(for: lang), let val = extra[key] {
            return val
        }
        if let entry = strings[key] {
            switch lang {
            case .zhHans: return entry.zhHans
            case .zhHant: return entry.zhHant
            default: return entry.en
            }
        }
        return key
    }

    static func f(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), locale: Locale(identifier: current.rawValue), arguments: args)
    }

    /// Maps canonical stored group tags ("常用", "办公", "家里", "服务器") to localized display labels,
    /// while preserving custom user-entered group tags verbatim.
    static func displayGroupTag(_ raw: String) -> String {
        switch raw {
        case "常用": return t("group.frequent")
        case "办公": return t("group.work")
        case "家里": return t("group.home")
        case "服务器": return t("group.server")
        default: return raw
        }
    }

    /// Maps a user-entered/displayed group tag back to canonical storage tag if it matches a built-in group.
    static func canonicalGroupTag(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "常用" }
        switch trimmed {
        case "常用", "Frequent", "よく使う", "자주 사용", "Häufig", "Frecuentes", "Fréquents", "Frequentes", "Частые":
            return "常用"
        case "办公", "辦公", "Work", "仕事", "업무", "Büro", "Trabajo", "Bureau", "Trabalho", "Работа":
            return "办公"
        case "家里", "家裡", "Home", "自宅", "집", "Zuhause", "Casa", "Maison", "Дом":
            return "家里"
        case "服务器", "伺服器", "Server", "サーバー", "서버", "Servidor", "Serveur", "Сервер":
            return "服务器"
        default:
            return trimmed
        }
    }

    private static let coreExactKeyMap: [String: String] = [
        "未启动": "core.exact.not_started",
        "已停止": "core.exact.stopped",
        "正在连接跨网打洞/中继网络...": "core.exact.connecting_wan",
        "跨网就绪（寻址服务 + 中继在线）": "core.exact.wan_ready",
        "寻址服务已注册（直连 IPv6/UDP 就绪）": "core.exact.coord_ready",
        "跨网中继已就绪（未配寻址服，可复制连接串跨网直连）": "core.exact.relay_only",
        "局域网 / IPv6 直连就绪": "core.exact.lan_ready",
        "局域网直连未响应，正在自动切换跨网穿透通道...": "core.exact.lan_timeout",
        "正在解析跨网连接串并提取候选路由...": "core.exact.parse_ticket",
        "寻址服务未命中，正在使用本地缓存地址尝试重连...": "core.exact.coord_miss",
        "未配置 9 位设备码寻址服务地址：请在「网络与日志」点击「使用公共服务域名」，或直接粘贴被控端复制的 openuu:// 跨网连接串": "core.exact.no_coord_desktop",
        "正在准备对端公钥直连与加密中继路由...": "core.exact.prep_routes",
        "正在初始化本机打洞组件并探测本地 NAT 公网映射...": "core.exact.init_nat",
        "连接超时：双方中继或直连 UDP 不可达": "core.exact.timeout_udp",
        "原连接串可能已变更，正在向寻址服务查询最新地址...": "core.exact.ticket_stale",
        "已获取最新在线地址，正在初始化第 2 次穿透重连...": "core.exact.retry_2nd",
        "检测到本机网络通道可能已失效，正在重建打洞组件并自动重试...": "core.exact.rebuild_net",
        "重试连接超时（22s）：请检查双方网络/代理或自建中继连通性": "core.exact.retry_timeout",
    ]

    private static func translateCoreExtra(_ raw: String, extra: [String: String]) -> String? {
        func trFrag(_ s: String) -> String {
            s.replacingOccurrences(of: "设备代码不存在或访问密码错误", with: extra["core.frag.invalid_code_pin"] ?? "Invalid device code or access password")
             .replacingOccurrences(of: "尝试次数过多，请稍后再试", with: extra["core.frag.rate_limited"] ?? "Too many attempts, please try again later")
             .replacingOccurrences(of: "（无中继地址，候选直连IP=", with: extra["core.frag.no_relay_ips"] ?? " (no relay, direct IP candidates=")
             .replacingOccurrences(of: "（目标中继=", with: extra["core.frag.target_relay"] ?? " (relay=")
             .replacingOccurrences(of: "，候选直连IP=", with: extra["core.frag.direct_ips"] ?? ", direct IP candidates=")
             .replacingOccurrences(of: "）", with: ")")
             .replacingOccurrences(of: "局域网直连", with: extra["core.frag.lan_direct"] ?? "LAN Direct")
             .replacingOccurrences(of: "P2P 直连", with: extra["core.frag.p2p_direct"] ?? "P2P Direct")
             .replacingOccurrences(of: "中继保底", with: extra["core.frag.relay"] ?? "Relay")
             .replacingOccurrences(of: "加密中继", with: extra["core.frag.encrypted_relay"] ?? "Encrypted Relay")
        }
        func fmt(_ key: String, _ arg: String) -> String? {
            guard let tpl = extra[key] else { return nil }
            return tpl.replacingOccurrences(of: "%@", with: arg)
        }
        if let k = coreExactKeyMap[raw], let v = extra[k] { return v }
        if raw.hasPrefix("error: ") {
            let inner = translateCoreMessage(String(raw.dropFirst("error: ".count)))
            return fmt("core.tpl.error", inner)
        }
        if raw.hasPrefix("正在解析目标地址 "), raw.hasSuffix("...") {
            return fmt("core.tpl.resolving_addr", String(raw.dropFirst("正在解析目标地址 ".count).dropLast(3)))
        }
        if raw.hasPrefix("正在解析历史直连地址 "), raw.hasSuffix("...") {
            return fmt("core.tpl.resolving_cached", String(raw.dropFirst("正在解析历史直连地址 ".count).dropLast(3)))
        }
        if raw.hasPrefix("正在向 "), raw.hasSuffix(" 发起 QUIC 加密握手与身份验证...") {
            return fmt("core.tpl.quic_handshake", String(raw.dropFirst("正在向 ".count).dropLast(" 发起 QUIC 加密握手与身份验证...".count)))
        }
        if raw.hasPrefix("正在查询设备代码 "), raw.hasSuffix(" 的在线地址与中继路由...") {
            return fmt("core.tpl.lookup_code", String(raw.dropFirst("正在查询设备代码 ".count).dropLast(" 的在线地址与中继路由...".count)))
        }
        if raw.hasPrefix("已获取目标节点路由") {
            return fmt("core.tpl.resolved_route", trFrag(String(raw.dropFirst("已获取目标节点路由".count))))
        }
        if raw.hasPrefix("正在通过 "), raw.hasSuffix(" 尝试穿透连接目标设备...") {
            return fmt("core.tpl.traversal_via", trFrag(String(raw.dropFirst("正在通过 ".count).dropLast(" 尝试穿透连接目标设备...".count))))
        }
        if raw.hasPrefix("正在通过 "), raw.hasSuffix(" 重试连接目标设备...") {
            return fmt("core.tpl.retry_via", trFrag(String(raw.dropFirst("正在通过 ".count).dropLast(" 重试连接目标设备...".count))))
        }
        if raw.hasPrefix("正在尝试局域网直连 "), raw.hasSuffix("...") {
            return fmt("core.tpl.try_lan", String(raw.dropFirst("正在尝试局域网直连 ".count).dropLast(3)))
        }
        if raw.hasPrefix("已建立跨网安全通道（"), raw.hasSuffix("），正在验证设备访问权限...") {
            return fmt("core.tpl.wan_tunnel", trFrag(String(raw.dropFirst("已建立跨网安全通道（".count).dropLast("），正在验证设备访问权限...".count))))
        }
        if raw.hasPrefix("寻址服务返回异常 (") {
            return fmt("core.tpl.coord_err", trFrag(String(raw.dropFirst("寻址服务返回异常 ".count))))
        }
        if raw.hasPrefix("寻址服务请求失败: ") {
            return fmt("core.tpl.coord_req_fail", String(raw.dropFirst("寻址服务请求失败: ".count)))
        }
        if raw.hasPrefix("寻址服务暂不可达（") {
            return fmt("core.tpl.coord_unreachable", String(raw.dropFirst("寻址服务暂不可达（".count)).trimmingCharacters(in: CharacterSet(charactersIn: "）")))
        }
        if raw.hasPrefix("访问密码或身份认证失败: ") {
            return fmt("core.tpl.auth_fail", String(raw.dropFirst("访问密码或身份认证失败: ".count)))
        }
        if raw.hasPrefix("建立穿透通道失败: ") {
            return fmt("core.tpl.tunnel_fail", String(raw.dropFirst("建立穿透通道失败: ".count)))
        }
        if raw.hasPrefix("直连失败 (") {
            return fmt("core.tpl.direct_fail", String(raw.dropFirst("直连失败 ".count)))
        }
        if raw.hasPrefix("无法连接目标地址 ") {
            return fmt("core.tpl.cannot_connect", String(raw.dropFirst("无法连接目标地址 ".count)))
        }
        if raw.hasPrefix("无法解析地址 ") {
            return fmt("core.tpl.cannot_resolve", String(raw.dropFirst("无法解析地址 ".count)))
        }
        if raw.hasPrefix("跨网连接串无效: ") {
            return fmt("core.tpl.invalid_ticket", String(raw.dropFirst("跨网连接串无效: ".count)))
        }
        if raw.hasPrefix("寻址服务注册失败: ") {
            return fmt("core.tpl.coord_reg_fail", String(raw.dropFirst("寻址服务注册失败: ".count)))
        }
        let replaced = trFrag(raw)
        if replaced != raw { return replaced }
        return nil
    }

    /// Translates status & error messages emitted by Rust `openuu-core` / `openuu-coord` into the active UI language.
    /// Safe to call repeatedly on already-localized or raw strings.
    static func translateCoreMessage(_ raw: String) -> String {
        let lang = current
        if lang == .zhHans || raw.isEmpty { return raw }

        if let extra = extraTable(for: lang), let translated = translateCoreExtra(raw, extra: extra) {
            return translated
        }

        // Exact matches first
        if let exact = coreExactMap[raw] {
            return lang == .zhHant ? exact.zhHant : exact.en
        }

        // Handle "error: <inner>" wrapper
        if raw.hasPrefix("error: ") {
            let inner = String(raw.dropFirst("error: ".count))
            let translatedInner = translateCoreMessage(inner)
            return lang == .en ? "Error: \(translatedInner)" : "錯誤：\(translatedInner)"
        }

        // Prefix & pattern matches
        if raw.hasPrefix("跨网组件启动失败: ") {
            let detail = String(raw.dropFirst("跨网组件启动失败: ".count))
            return lang == .zhHant ? "跨網元件啟動失敗: \(detail)" : "WAN component failed to start: \(detail)"
        }
        if raw.hasPrefix("寻址注册拒绝: ") {
            let detail = translateCoreMessage(String(raw.dropFirst("寻址注册拒绝: ".count)))
            return lang == .zhHant ? "尋址註冊拒絕: \(detail)" : "Signaling registration rejected: \(detail)"
        }
        if raw.hasPrefix("中继在线（寻址服务暂不可达，可用连接串直连: "), raw.hasSuffix("）") {
            let detail = String(raw.dropFirst("中继在线（寻址服务暂不可达，可用连接串直连: ".count).dropLast())
            return lang == .zhHant
                ? "中繼線上（尋址服務暫不可達，可用連線串直連: \(detail)）"
                : "Relay online (signaling unreachable; direct ticket available: \(detail))"
        }
        if raw.hasPrefix("寻址服务连接失败: ") {
            let detail = String(raw.dropFirst("寻址服务连接失败: ".count))
            return lang == .zhHant ? "尋址服務連線失敗: \(detail)" : "Failed to connect to signaling server: \(detail)"
        }
        if raw.hasPrefix("正在解析目标地址 "), raw.hasSuffix("...") {
            let addr = String(raw.dropFirst("正在解析目标地址 ".count).dropLast(3))
            return lang == .zhHant ? "正在解析目標位址 \(addr)..." : "Resolving target address \(addr)..."
        }
        if raw.hasPrefix("正在解析历史直连地址 "), raw.hasSuffix("...") {
            let addr = String(raw.dropFirst("正在解析历史直连地址 ".count).dropLast(3))
            return lang == .zhHant ? "正在解析歷史直連位址 \(addr)..." : "Resolving cached direct address \(addr)..."
        }
        if raw.hasPrefix("正在向 "), raw.hasSuffix(" 发起 QUIC 加密握手与身份验证...") {
            let addr = String(raw.dropFirst("正在向 ".count).dropLast(" 发起 QUIC 加密握手与身份验证...".count))
            return lang == .zhHant
                ? "正在向 \(addr) 發起 QUIC 加密交握與身分驗證..."
                : "Initiating QUIC encrypted handshake with \(addr)..."
        }
        if raw.hasPrefix("发现同局域网设备 "), raw.hasSuffix("，正在建立局域网高速直连...") {
            let inner = String(raw.dropFirst("发现同局域网设备 ".count).dropLast("，正在建立局域网高速直连...".count))
            return lang == .zhHant
                ? "發現同區域網路裝置 \(inner)，正在建立區域網路高速直連..."
                : "Found LAN device \(inner), establishing high-speed LAN connection..."
        }
        if raw.hasPrefix("正在连接寻址服务验证设备码 "), raw.hasSuffix("...") {
            let code = String(raw.dropFirst("正在连接寻址服务验证设备码 ".count).dropLast(3))
            return lang == .zhHant
                ? "正在連線尋址服務驗證裝置碼 \(code)..."
                : "Verifying device code \(code) with signaling server..."
        }
        if raw.hasPrefix("正在通过已信任设备密钥获取 "), raw.hasSuffix(" 最新在线地址...") {
            let code = String(raw.dropFirst("正在通过已信任设备密钥获取 ".count).dropLast(" 最新在线地址...".count))
            return lang == .zhHant
                ? "正在透過已信任裝置金鑰取得 \(code) 最新線上位址..."
                : "Fetching latest online address for \(code) via trusted key..."
        }
        if raw.hasPrefix("正在查询已信任设备 "), raw.hasSuffix(" 的最新在线地址...") {
            let name = String(raw.dropFirst("正在查询已信任设备 ".count).dropLast(" 的最新在线地址...".count))
            return lang == .zhHant
                ? "正在查詢已信任裝置 \(name) 的最新線上位址..."
                : "Querying latest online address for trusted device \(name)..."
        }
        if raw.hasPrefix("检测到同网段内网地址 "), raw.hasSuffix("，正在并发竞速内网直连与跨网穿透...") {
            let addr = String(raw.dropFirst("检测到同网段内网地址 ".count).dropLast("，正在并发竞速内网直连与跨网穿透...".count))
            return lang == .zhHant
                ? "偵測到同網段內網位址 \(addr)，正在並行競速內網直連與跨網穿透..."
                : "Detected same-subnet address \(addr), racing LAN direct & WAN traversal..."
        }
        if raw.hasPrefix("正在并发发起 IPv6 / UDP 打洞（"), raw.hasSuffix(" 个候选地址）与中继保底握手...") {
            let cnt = String(raw.dropFirst("正在并发发起 IPv6 / UDP 打洞（".count).dropLast(" 个候选地址）与中继保底握手...".count))
            return lang == .zhHant
                ? "正在並行發起 IPv6 / UDP 打洞（\(cnt) 個候選位址）與中繼備援交握..."
                : "Racing IPv6 / UDP hole-punching (\(cnt) candidates) with relay fallback..."
        }
        if raw.hasPrefix("正在并发发起 P2P 打洞（"), raw.hasSuffix(" 个候选地址）与加密中继握手...") {
            let cnt = String(raw.dropFirst("正在并发发起 P2P 打洞（".count).dropLast(" 个候选地址）与加密中继握手...".count))
            return lang == .zhHant
                ? "正在並行發起 P2P 打洞（\(cnt) 個候選位址）與加密中繼交握..."
                : "Racing P2P hole-punching (\(cnt) candidates) with encrypted relay..."
        }
        if raw.hasPrefix("正在向 "), raw.hasSuffix(" 个候选直连地址发起 UDP / IPv6 穿透...") {
            let cnt = String(raw.dropFirst("正在向 ".count).dropLast(" 个候选直连地址发起 UDP / IPv6 穿透...".count))
            return lang == .zhHant
                ? "正在向 \(cnt) 個候選直連位址發起 UDP / IPv6 穿透..."
                : "Starting UDP / IPv6 traversal across \(cnt) direct candidates..."
        }
        if raw.hasPrefix("网络隧道已打通（"), raw.hasSuffix("），正在校验访问密码与设备身份...") {
            var mode = String(raw.dropFirst("网络隧道已打通（".count).dropLast("），正在校验访问密码与设备身份...".count))
            mode = translateLinkModeFragment(mode, lang: lang)
            return lang == .zhHant
                ? "網路通道已打通（\(mode)），正在驗證存取密碼與裝置身分..."
                : "Tunnel established (\(mode)), verifying password & device identity..."
        }
        if raw.hasPrefix("connected to host: ") {
            let rest = translateLinkModeFragment(String(raw.dropFirst("connected to host: ".count)), lang: lang)
            return lang == .zhHant ? "已連線至主機: \(rest)" : "Connected to host: \(rest)"
        }
        if raw.hasPrefix("请求更新接口失败: ") {
            let detail = String(raw.dropFirst("请求更新接口失败: ".count))
            return lang == .zhHant ? "請求更新介面失敗: \(detail)" : "Update API request failed: \(detail)"
        }
        if raw.hasPrefix("更新接口返回 HTTP ") {
            let code = String(raw.dropFirst("更新接口返回 HTTP ".count))
            return lang == .zhHant ? "更新介面回傳 HTTP \(code)" : "Update server returned HTTP \(code)"
        }
        if raw.hasPrefix("解析版本信息失败: ") {
            let detail = String(raw.dropFirst("解析版本信息失败: ".count))
            return lang == .zhHant ? "解析版本資訊失敗: \(detail)" : "Failed to parse version info: \(detail)"
        }
        if raw.hasPrefix("HTTP 客户端初始化失败: ") {
            let detail = String(raw.dropFirst("HTTP 客户端初始化失败: ".count))
            return lang == .zhHant ? "HTTP 用戶端初始化失敗: \(detail)" : "HTTP client init failed: \(detail)"
        }
        if raw.hasPrefix("查询寻址服务失败: ") {
            let detail = String(raw.dropFirst("查询寻址服务失败: ".count))
            return lang == .zhHant ? "查詢尋址服務失敗: \(detail)" : "Signaling lookup failed: \(detail)"
        }
        if raw.hasPrefix("批量查询寻址服务失败: ") {
            let detail = String(raw.dropFirst("批量查询寻址服务失败: ".count))
            return lang == .zhHant ? "批次查詢尋址服務失敗: \(detail)" : "Batch signaling lookup failed: \(detail)"
        }
        if raw.hasPrefix("寻址服务返回 HTTP ") {
            let code = String(raw.dropFirst("寻址服务返回 HTTP ".count))
            return lang == .zhHant ? "尋址服務回傳 HTTP \(code)" : "Signaling server returned HTTP \(code)"
        }
        if raw.hasPrefix("解析寻址响应失败: ") {
            let detail = String(raw.dropFirst("解析寻址响应失败: ".count))
            return lang == .zhHant ? "解析尋址回應失敗: \(detail)" : "Failed to parse signaling response: \(detail)"
        }
        if raw.hasPrefix("解析批量寻址响应失败: ") {
            let detail = String(raw.dropFirst("解析批量寻址响应失败: ".count))
            return lang == .zhHant ? "解析批次尋址回應失敗: \(detail)" : "Failed to parse batch signaling response: \(detail)"
        }

        // Common embedded phrases (e.g., error suffixes from openuu-core)
        var out = raw
        if lang == .zhHant {
            out = out
                .replacingOccurrences(of: "设备代码不存在或访问密码错误", with: "裝置代碼不存在或存取密碼錯誤")
                .replacingOccurrences(of: "尝试次数过多，请稍后再试", with: "嘗試次數過多，請稍後再試")
                .replacingOccurrences(of: "无中继地址，候选直连IP=", with: "無中繼位址，候選直連 IP=")
                .replacingOccurrences(of: "目标中继=", with: "目標中繼=")
                .replacingOccurrences(of: "，候选直连IP=", with: "，候選直連 IP=")
                .replacingOccurrences(of: "局域网直连", with: "區域網路直連")
                .replacingOccurrences(of: "P2P 直连", with: "P2P 直連")
                .replacingOccurrences(of: "中继保底", with: "中繼備援")
                .replacingOccurrences(of: "加密中继", with: "加密中繼")
        } else {
            out = out
                .replacingOccurrences(of: "设备代码不存在或访问密码错误", with: "Invalid device code or access password")
                .replacingOccurrences(of: "尝试次数过多，请稍后再试", with: "Too many attempts, please try again later")
                .replacingOccurrences(of: "（无中继地址，候选直连IP=", with: " (no relay, direct IP candidates=")
                .replacingOccurrences(of: "（目标中继=", with: " (relay=")
                .replacingOccurrences(of: "，候选直连IP=", with: ", direct IP candidates=")
                .replacingOccurrences(of: "）", with: ")")
                .replacingOccurrences(of: "局域网直连", with: "LAN Direct")
                .replacingOccurrences(of: "P2P 直连", with: "P2P Direct")
                .replacingOccurrences(of: "中继保底", with: "Relay")
                .replacingOccurrences(of: "加密中继", with: "Encrypted Relay")
        }
        return out
    }

    private static func translateLinkModeFragment(_ text: String, lang: ResolvedLanguage) -> String {
        switch lang {
        case .zhHans:
            return text
        case .zhHant:
            return text
                .replacingOccurrences(of: "局域网直连", with: "區域網路直連")
                .replacingOccurrences(of: "P2P 直连", with: "P2P 直連")
                .replacingOccurrences(of: "中继保底", with: "中繼備援")
                .replacingOccurrences(of: "加密中继", with: "加密中繼")
        default:
            if let extra = extraTable(for: lang) {
                return text
                    .replacingOccurrences(of: "局域网直连", with: extra["core.frag.lan_direct"] ?? "LAN Direct")
                    .replacingOccurrences(of: "P2P 直连", with: extra["core.frag.p2p_direct"] ?? "P2P Direct")
                    .replacingOccurrences(of: "中继保底", with: extra["core.frag.relay"] ?? "Relay")
                    .replacingOccurrences(of: "加密中继", with: extra["core.frag.encrypted_relay"] ?? "Encrypted Relay")
            }
            return text
                .replacingOccurrences(of: "局域网直连", with: "LAN Direct")
                .replacingOccurrences(of: "P2P 直连", with: "P2P Direct")
                .replacingOccurrences(of: "中继保底", with: "Relay")
                .replacingOccurrences(of: "加密中继", with: "Encrypted Relay")
        }
    }

    private struct CorePair {
        let zhHant: String
        let en: String
    }

    private static let coreExactMap: [String: CorePair] = [
        "未启动": CorePair(zhHant: "未啟動", en: "Not started"),
        "已停止": CorePair(zhHant: "已停止", en: "Stopped"),
        "正在连接跨网打洞/中继网络...": CorePair(zhHant: "正在連線跨網打洞/中繼網路...", en: "Connecting to WAN traversal/relay network..."),
        "跨网就绪（寻址服务 + 中继在线）": CorePair(zhHant: "跨網就緒（尋址服務 + 中繼線上）", en: "WAN Ready (Signaling + Relay Online)"),
        "寻址服务已注册（直连 IPv6/UDP 就绪）": CorePair(zhHant: "尋址服務已註冊（直連 IPv6/UDP 就緒）", en: "Signaling Registered (Direct IPv6/UDP Ready)"),
        "跨网中继已就绪（未配寻址服，可复制连接串跨网直连）": CorePair(zhHant: "跨網中繼已就緒（未設定尋址服，可複製連線串跨網直連）", en: "WAN Relay Ready (No signaling server; copy direct link to connect)"),
        "局域网 / IPv6 直连就绪": CorePair(zhHant: "區域網路 / IPv6 直連就緒", en: "LAN / IPv6 Direct Ready"),
        "局域网直连未响应，正在自动切换跨网穿透通道...": CorePair(zhHant: "區域網路直連未回應，正在自動切換跨網穿透通道...", en: "LAN direct timed out, switching to WAN traversal..."),
        "正在解析跨网连接串并提取候选路由...": CorePair(zhHant: "正在解析跨網連線串並擷取候選路由...", en: "Parsing direct ticket and extracting candidate routes..."),
        "寻址服务未命中，正在使用本地缓存地址尝试重连...": CorePair(zhHant: "尋址服務未命中，正在使用本機快取位址嘗試重連...", en: "Signaling lookup missed, retrying with cached address..."),
        "未配置 9 位设备码寻址服务地址：请在「网络与日志」点击「使用公共服务域名」，或直接粘贴被控端复制的 openuu:// 跨网连接串": CorePair(
            zhHant: "尚未設定 9 位裝置碼尋址服務位址：請在「網路與日誌」點擊「使用公共服務網域」，或直接貼上被控端複製的 openuu:// 跨網連線串",
            en: "Signaling server (Coord URL) not configured: click \"Use Public Servers\" in Network & Logs, or paste an openuu:// direct link from the host."
        ),
        "正在准备对端公钥直连与加密中继路由...": CorePair(zhHant: "正在準備對端公鑰直連與加密中繼路由...", en: "Preparing peer public-key direct & encrypted relay routes..."),
        "正在初始化本机打洞组件并探测本地 NAT 公网映射...": CorePair(zhHant: "正在初始化本機打洞元件並探測本機 NAT 公網映射...", en: "Initializing NAT traversal and probing public endpoint..."),
        "连接超时：双方中继或直连 UDP 不可达": CorePair(zhHant: "連線逾時：雙方中繼或直連 UDP 無法連線", en: "Connection timed out: relay or direct UDP unreachable"),
        "原连接串可能已变更，正在向寻址服务查询最新地址...": CorePair(zhHant: "原連線串可能已變更，正在向尋址服務查詢最新位址...", en: "Direct ticket may be stale, querying signaling server for latest address..."),
        "已获取最新在线地址，正在初始化第 2 次穿透重连...": CorePair(zhHant: "已取得最新線上位址，正在初始化第 2 次穿透重連...", en: "Fetched latest online address, starting 2nd traversal attempt..."),
        "检测到本机网络通道可能已失效，正在重建打洞组件并自动重试...": CorePair(zhHant: "偵測到本機網路通道可能已失效，正在重建打洞元件並自動重試...", en: "Local network path may be stale, rebuilding traversal engine and retrying..."),
        "重试连接超时（22s）：请检查双方网络/代理或自建中继连通性": CorePair(zhHant: "重試連線逾時（22s）：請檢查雙方網路/代理或自建中繼連通性", en: "Retry timed out (22s): check network, proxy, or custom relay connectivity"),
        "正在通过加密中继节点寻呼远端主机...": CorePair(zhHant: "正在透過加密中繼節點呼叫遠端主機...", en: "Reaching remote host via encrypted relay..."),
        "正在穿透双端路由器 NAT 防火墙，协商最优低延迟路径...": CorePair(zhHant: "正在穿透雙端路由器 NAT 防火牆，協商最佳低延遲路徑...", en: "Traversing NAT firewalls and negotiating lowest-latency path..."),
        "直连打洞响应较慢，正在并行等待加密中继通道兜底握手（已用时 6s）...": CorePair(zhHant: "直連打洞回應較慢，正在並行等待加密中繼通道備援交握（已耗時 6s）...", en: "Direct traversal is slow, waiting for encrypted relay fallback (6s)..."),
        "跨网链路延迟较高，仍在持续重试握手中（已用时 11s）...": CorePair(zhHant: "跨網鏈路延遲較高，仍在持續重試交握中（已耗時 11s）...", en: "High WAN latency, continuing handshake retries (11s)..."),
        "仍在等待远端主机响应（16s / 22s 超时保护，请确认被控端在线）...": CorePair(zhHant: "仍在等待遠端主機回應（16s / 22s 逾時保護，請確認被控端在線）...", en: "Still waiting for remote host response (16s / 22s timeout; ensure host is online)..."),
        "未获取到有效的正式发布版本信息": CorePair(zhHant: "未取得有效的正式發布版本資訊", en: "No valid official release information found"),
        "设备代码不存在或访问密码错误": CorePair(zhHant: "裝置代碼不存在或存取密碼錯誤", en: "Invalid device code or access password"),
        "尝试次数过多，请稍后再试": CorePair(zhHant: "嘗試次數過多，請稍後再試", en: "Too many attempts, please try again later"),
        "未配置设备码寻址服务器地址 (coord_url)": CorePair(zhHant: "未設定裝置碼尋址伺服器位址 (coord_url)", en: "Signaling server address (coord_url) is not configured"),
    ]

    // MARK: - Localized String Table

    private struct Entry {
        let zhHans: String
        let zhHant: String
        let en: String
    }

    private static let strings: [String: Entry] = [
        // Language selector
        "lang.section_title": Entry(zhHans: "界面语言", zhHant: "介面語言", en: "Language"),
        "lang.label": Entry(zhHans: "显示语言:", zhHant: "顯示語言:", en: "Display Language:"),
        "lang.follow_system": Entry(zhHans: "跟随系统", zhHant: "跟隨系統", en: "Follow System"),

        // Brand & App Menu
        "brand.tagline": Entry(zhHans: "工作伴侣，永久免费。", zhHant: "工作夥伴，永久免費。", en: "Your work companion. Free forever."),
        "menu.open_main_panel": Entry(zhHans: "打开 OpenUU 主面板", zhHant: "開啟 OpenUU 主面板", en: "Open OpenUU Main Panel"),
        "menu.hide_app": Entry(zhHans: "隐藏 %@", zhHant: "隱藏 %@", en: "Hide %@"),
        "menu.hide_others": Entry(zhHans: "隐藏其他", zhHant: "隱藏其他", en: "Hide Others"),
        "menu.show_all": Entry(zhHans: "全部显示", zhHant: "全部顯示", en: "Show All"),
        "menu.quit_remote_app": Entry(zhHans: "退出远程 %@", zhHant: "結束遠端 %@", en: "Quit Remote %@"),
        "menu.window": Entry(zhHans: "窗口", zhHant: "視窗", en: "Window"),
        "menu.minimize": Entry(zhHans: "最小化", zhHant: "最小化", en: "Minimize"),
        "menu.zoom": Entry(zhHans: "缩放", zhHant: "縮放", en: "Zoom"),

        // Sidebar Tabs & Subtitles
        "tab.remote_home": Entry(zhHans: "远程控制", zhHant: "遠端控制", en: "Remote Control"),
        "tab.device_list": Entry(zhHans: "设备列表", zhHant: "裝置清單", en: "Devices"),
        "tab.security_quality": Entry(zhHans: "安全与画质", zhHant: "安全與畫質", en: "Security & Quality"),
        "tab.network_logs": Entry(zhHans: "网络与日志", zhHant: "網路與日誌", en: "Network & Logs"),
        "tab.remote_home.sub": Entry(
            zhHans: "局域网与异地自动直连 · 支持单应用无缝窗口与整屏远程桌面",
            zhHant: "區域網路與異地自動直連 · 支援單應用程式無縫視窗與全螢幕遠端桌面",
            en: "Auto LAN & WAN direct connect · Seamless single-app windows & full desktop"
        ),
        "tab.device_list.sub": Entry(
            zhHans: "集中维护所有受控端设备与密码，支持同时连接并操控多台远端 Mac",
            zhHant: "集中管理所有受控端裝置與密碼，支援同時連線並操控多台遠端電腦",
            en: "Manage all remote devices and saved passwords · Control multiple hosts simultaneously"
        ),
        "tab.security_quality.sub": Entry(
            zhHans: "配置界面语言、编码帧率、虚拟副屏隔离、跨多机剪贴板同步及系统权限",
            zhHant: "設定介面語言、編碼幀率、虛擬副螢幕隔離、跨多機剪貼簿同步與系統權限",
            en: "Configure language, frame rate, virtual display isolation, clipboard sync & permissions"
        ),
        "tab.network_logs.sub": Entry(
            zhHans: "配置跨网寻址与中继服务域名，查看实时分级诊断日志",
            zhHant: "設定跨網尋址與中繼服務網域，檢視即時分級診斷日誌",
            en: "Configure signaling & relay servers and inspect live diagnostic logs"
        ),

        // Sidebar Status & Header
        "sidebar.new_version_pill": Entry(zhHans: "新版本 %@ · 点击更新", zhHant: "新版本 %@ · 點擊更新", en: "New %@ · Update"),
        "sidebar.host_running": Entry(zhHans: "本机被控：已开启", zhHant: "本機被控：已開啟", en: "Host Mode: On"),
        "sidebar.host_stopped": Entry(zhHans: "本机被控：未开启", zhHant: "本機被控：未開啟", en: "Host Mode: Off"),
        "sidebar.concurrent_summary": Entry(zhHans: "并发远控：%d 台 · %d 窗", zhHant: "並行遠控：%d 台 · %d 窗", en: "Active: %d host(s) · %d win"),
        "sidebar.disconnect_all": Entry(zhHans: "全部断开远控", zhHant: "全部中斷遠控", en: "Disconnect All"),
        "btn.add_device": Entry(zhHans: "添加受控设备", zhHant: "新增受控裝置", en: "Add Device"),
        "btn.copy_diag_logs": Entry(zhHans: "复制诊断日志", zhHant: "複製診斷日誌", en: "Copy Logs"),
        "btn.turn_on": Entry(zhHans: "开启", zhHant: "開啟", en: "Start"),
        "btn.turn_off": Entry(zhHans: "关闭", zhHant: "關閉", en: "Stop"),
        "btn.close": Entry(zhHans: "关闭", zhHant: "關閉", en: "Close"),
        "btn.cancel": Entry(zhHans: "取消", zhHant: "取消", en: "Cancel"),
        "btn.edit": Entry(zhHans: "编辑", zhHant: "編輯", en: "Edit"),
        "btn.open": Entry(zhHans: "打开", zhHant: "開啟", en: "Open"),
        "btn.connect": Entry(zhHans: "连接", zhHant: "連線", en: "Connect"),
        "btn.disconnect": Entry(zhHans: "断开", zhHant: "中斷連線", en: "Disconnect"),
        "btn.cancel_connect": Entry(zhHans: "取消连接", zhHant: "取消連線", en: "Cancel"),
        "btn.clear": Entry(zhHans: "清空", zhHant: "清除", en: "Clear"),
        "btn.copy": Entry(zhHans: "复制", zhHant: "複製", en: "Copy"),
        "btn.copied": Entry(zhHans: "已复制", zhHant: "已複製", en: "Copied"),

        // Remote Home - Local Host Card
        "host.card_title": Entry(zhHans: "允许控制本机", zhHant: "允許控制本機", en: "Allow Remote Control"),
        "host.pill_running": Entry(zhHans: "被控运行中 · 点击关闭", zhHant: "被控執行中 · 點擊關閉", en: "Host Active · Click to Stop"),
        "host.pill_start": Entry(zhHans: "点击开启被控", zhHant: "點擊開啟被控", en: "Start Host"),
        "host.device_code_label": Entry(zhHans: "本机设备代码", zhHant: "本機裝置代碼", en: "This Device Code"),
        "host.copy_code_help": Entry(zhHans: "复制本机 9 位设备代码", zhHant: "複製本機 9 位裝置代碼", en: "Copy 9-digit device code"),
        "host.pin_label": Entry(zhHans: "本机访问密码（验证码）", zhHant: "本機存取密碼（驗證碼）", en: "Access Password (PIN)"),
        "host.pin_placeholder": Entry(zhHans: "密码", zhHant: "密碼", en: "Password"),
        "host.toggle_pin_help": Entry(zhHans: "显示/隐藏密码", zhHant: "顯示/隱藏密碼", en: "Show / hide password"),
        "host.pin_refresh_6": Entry(zhHans: "刷新 6 位数字验证码", zhHant: "重新產生 6 位數字驗證碼", en: "Generate 6-digit PIN"),
        "host.pin_refresh_8": Entry(zhHans: "生成 8 位高强度密码（跨网推荐）", zhHant: "產生 8 位高強度密碼（跨網推薦）", en: "Generate 8-char Strong Password (WAN)"),
        "host.pin_change_help": Entry(zhHans: "更换本机访问密码", zhHant: "更換本機存取密碼", en: "Change access password"),
        "host.copy_code_pin": Entry(zhHans: "复制代码与密码", zhHant: "複製代碼與密碼", en: "Copy Code & PIN"),
        "host.ticket_btn": Entry(zhHans: "直连串", zhHant: "直連線串", en: "Direct Link"),
        "host.ticket_help": Entry(
            zhHans: "未部署寻址服务器时，复制 openuu:// 连接串发给对方即可跨网穿透连接",
            zhHant: "未部署尋址伺服器時，複製 openuu:// 連線串傳給對方即可跨網穿透連線",
            en: "Copy an openuu:// direct link for serverless WAN traversal"
        ),
        "host.stop_help": Entry(zhHans: "停止本机被控服务", zhHant: "停止本機被控服務", en: "Stop host service"),
        "host.copy_invite": Entry(zhHans: "复制邀请", zhHant: "複製邀請", en: "Copy Invite"),
        "host.copy_invite_help": Entry(
            zhHans: "复制本机设备代码与访问密码发送给伙伴",
            zhHant: "複製本機裝置代碼與存取密碼傳送給夥伴",
            en: "Copy device code and password to share"
        ),
        "host.missing_perm_banner": Entry(
            zhHans: "%@ · 点击引导前往系统设置开启",
            zhHant: "%@ · 點擊引導前往系統設定開啟",
            en: "%@ · Click to open System Settings"
        ),
        "host.idle_hint": Entry(
            zhHans: "开启后支持异地与局域网设备连入（输错5次自动封禁防爆破）",
            zhHant: "開啟後支援異地與區域網路裝置連入（輸錯 5 次自動封鎖防暴力破解）",
            en: "Accepts LAN & WAN connections once started (auto-blocks after 5 wrong PINs)"
        ),
        "host.not_listening": Entry(zhHans: "未开启被控监听", zhHant: "未開啟被控監聽", en: "Host service not running"),

        // Remote Home - Quick Connect Card
        "client.card_title": Entry(zhHans: "远程控制伙伴设备", zhHant: "遠端控制夥伴裝置", en: "Control Remote Device"),
        "client.pick_from_book": Entry(zhHans: "从设备簿选择", zhHant: "從裝置簿選擇", en: "Saved Devices"),
        "client.target_label": Entry(zhHans: "伙伴设备代码 / 跨网连接串 / IP或域名", zhHant: "夥伴裝置代碼 / 跨網連線串 / IP 或網域", en: "Device Code / Direct Link / IP or Host"),
        "client.target_placeholder": Entry(zhHans: "例如：601 550 599 或 openuu://… 或 192.168.1.10", zhHant: "例如：601 550 599 或 openuu://… 或 192.168.1.10", en: "e.g. 601 550 599, openuu://…, or 192.168.1.10"),
        "client.pw_label": Entry(zhHans: "访问密码（已保存或已信任免填）", zhHant: "存取密碼（已儲存或已信任免填）", en: "Access Password (optional if saved/trusted)"),
        "client.pw_placeholder": Entry(zhHans: "首次连接请输入对方密码", zhHant: "首次連線請輸入對方密碼", en: "Enter remote password for first connection"),
        "client.pw_hide_help": Entry(zhHans: "隐藏访问密码", zhHant: "隱藏存取密碼", en: "Hide password"),
        "client.pw_show_help": Entry(zhHans: "点击显示访问密码", zhHant: "點擊顯示存取密碼", en: "Show password"),
        "client.port_label": Entry(zhHans: "直连端口", zhHant: "直連連接埠", en: "Direct Port"),
        "client.connecting": Entry(zhHans: "正在建立连接...", zhHant: "正在建立連線...", en: "Connecting..."),
        "client.connect_pick_apps": Entry(zhHans: "连接并挑应用", zhHant: "連線並選應用程式", en: "Connect & Pick App"),
        "client.open_desktop": Entry(zhHans: "直开远程桌面", zhHant: "直開遠端桌面", en: "Open Full Desktop"),
        "client.open_desktop_help": Entry(zhHans: "连上后立即弹出对方整台 Mac 桌面窗口", zhHant: "連線後立即彈出對方整台電腦桌面視窗", en: "Open the full remote desktop window immediately after connecting"),
        "client.auto_save_hint": Entry(
            zhHans: "连接成功后将自动收录至「设备列表」，支持多台受控机同时在线操控。",
            zhHant: "連線成功後將自動收錄至「裝置清單」，支援多台受控機同時線上操控。",
            en: "Connected hosts are automatically saved to Devices for concurrent multi-host control."
        ),

        // Remote Home - Sections & Active Session
        "home.lan_devices": Entry(zhHans: "同局域网在线设备（<2ms 极速直连）", zhHant: "同區域網路線上裝置（<2ms 極速直連）", en: "LAN Devices Online (<2ms Direct)"),
        "home.active_sessions": Entry(zhHans: "当前并行操控中的设备 (%d)", zhHant: "目前並行操控中的裝置 (%d)", en: "Active Remote Sessions (%d)"),
        "home.manage_all_windows": Entry(zhHans: "进入设备列表管理全部窗口 ➔", zhHant: "前往裝置清單管理全部視窗 ➔", en: "Manage All in Devices ➔"),
        "home.favorite_devices": Entry(zhHans: "常用受控设备（免输一键连）", zhHant: "常用受控裝置（免輸一鍵連）", en: "Frequent Devices (1-Click Connect)"),
        "home.manage_all_count": Entry(zhHans: "管理全部 (%d)", zhHant: "管理全部 (%d)", en: "Manage All (%d)"),
        "home.quick_connect": Entry(zhHans: "一键连", zhHant: "一鍵連", en: "Connect"),
        "home.desktop_short": Entry(zhHans: "桌面", zhHant: "桌面", en: "Desktop"),
        "home.connecting_to": Entry(zhHans: "正在建立连接 · %@", zhHant: "正在建立連線 · %@", en: "Connecting · %@"),
        "home.waited_sec": Entry(zhHans: "已等待 %ds", zhHant: "已等待 %ds", en: "Elapsed %ds"),
        "home.elapsed_sec": Entry(zhHans: "已用时 %ds", zhHant: "已耗時 %ds", en: "Elapsed %ds"),
        "session.open_windows_count": Entry(zhHans: "已打开 %d 个窗口", zhHant: "已開啟 %d 個視窗", en: "%d window(s) open"),
        "session.audio_muted": Entry(zhHans: "已静音", zhHant: "已靜音", en: "Muted"),
        "session.remote_audio": Entry(zhHans: "远端声音", zhHant: "遠端聲音", en: "Remote Audio"),
        "session.audio_toggle_help": Entry(zhHans: "开关本机接收远端电脑的声音", zhHant: "開關本機接收遠端電腦的聲音", en: "Toggle receiving remote host audio"),
        "session.mute_host_speakers": Entry(zhHans: "被控端静音", zhHant: "被控端靜音", en: "Mute Host"),
        "session.mute_host_help": Entry(
            zhHans: "开启后远控播放声音时被控端电脑扬声器自动静音，断开后自动恢复",
            zhHant: "開啟後遠控播放聲音時被控端電腦喇叭自動靜音，斷線後自動恢復",
            en: "Automatically mute the remote host speakers while streaming audio; restores on disconnect"
        ),
        "session.refresh_apps": Entry(zhHans: "刷新应用", zhHant: "重新整理應用程式", en: "Refresh"),
        "session.full_desktop": Entry(zhHans: "整屏桌面", zhHant: "全螢幕桌面", en: "Full Desktop"),
        "session.syncing_apps": Entry(
            zhHans: "已建立安全加密连接，正在同步远端可共享应用列表...",
            zhHant: "已建立安全加密連線，正在同步遠端可共享應用程式清單...",
            en: "Encrypted connection established. Syncing remote application list..."
        ),

        // Device List & Drawer
        "filter.all": Entry(zhHans: "全部", zhHant: "全部", en: "All"),
        "filter.starred": Entry(zhHans: "星标", zhHant: "星標", en: "Starred"),
        "filter.connected": Entry(zhHans: "已连接", zhHant: "已連線", en: "Connected"),
        "group.frequent": Entry(zhHans: "常用", zhHant: "常用", en: "Frequent"),
        "group.work": Entry(zhHans: "办公", zhHant: "辦公", en: "Work"),
        "group.home": Entry(zhHans: "家里", zhHant: "家裡", en: "Home"),
        "group.server": Entry(zhHans: "服务器", zhHant: "伺服器", en: "Server"),
        "devices.search_placeholder": Entry(zhHans: "搜索备注名 / 设备码 / IP...", zhHant: "搜尋備註名 / 裝置碼 / IP...", en: "Search alias / code / IP..."),
        "devices.refresh_status": Entry(zhHans: "刷新在线状态", zhHant: "重新整理線上狀態", en: "Refresh Status"),
        "devices.empty_title": Entry(zhHans: "尚未添加受控设备", zhHant: "尚未新增受控裝置", en: "No Devices Yet"),
        "devices.no_match_title": Entry(zhHans: "没有匹配的设备", zhHant: "沒有符合條件的裝置", en: "No Matching Devices"),
        "devices.empty_subtitle": Entry(
            zhHans: "将家里、公司或服务器的电脑添加到设备列表，保存备注名与密码后即可随时一键并发操控。",
            zhHant: "將家裡、公司或伺服器的電腦新增到裝置清單，儲存備註名與密碼後即可隨時一鍵並行操控。",
            en: "Add your home, office, or server machines with saved passwords for 1-click multi-host control."
        ),
        "devices.add_first": Entry(zhHans: "添加第一台受控设备", zhHant: "新增第一台受控裝置", en: "Add Your First Device"),
        "devices.menu_edit": Entry(zhHans: "编辑备注与保存密码", zhHant: "編輯備註與儲存密碼", en: "Edit Alias & Password"),
        "devices.menu_copy_addr": Entry(zhHans: "复制设备地址/代码", zhHant: "複製裝置位址/代碼", en: "Copy Address / Code"),
        "devices.menu_delete": Entry(zhHans: "从设备列表删除", zhHant: "從裝置清單刪除", en: "Remove Device"),
        "devices.controlling_badge": Entry(zhHans: "操控中 · %@", zhHant: "操控中 · %@", en: "Active · %@"),
        "devices.connected": Entry(zhHans: "已连接", zhHant: "已連線", en: "Connected"),
        "devices.saved_pw_tag": Entry(zhHans: "· 已记住密码", zhHant: "· 已記住密碼", en: "· Password saved"),
        "devices.pick_apps_count": Entry(zhHans: "挑应用 (%d)", zhHant: "選應用程式 (%d)", en: "Apps (%d)"),
        "devices.remote_desktop": Entry(zhHans: "远程桌面", zhHant: "遠端桌面", en: "Desktop"),
        "devices.one_click_connect": Entry(zhHans: "一键连接", zhHant: "一鍵連線", en: "Connect"),
        "drawer.resize_help": Entry(
            zhHans: "上下拖拽自由调节并行操控工作台高度（双击恢复默认高度）",
            zhHant: "上下拖曳自由調整並行操控工作台高度（雙擊恢復預設高度）",
            en: "Drag vertically to resize workbench (double-click to reset)"
        ),
        "drawer.title": Entry(zhHans: "并行操控工作台:", zhHant: "並行操控工作台:", en: "Multi-Host Dock:"),
        "drawer.drag_help": Entry(zhHans: "上下拖拽调节工作台高度", zhHant: "上下拖曳調整工作台高度", en: "Drag to resize dock height"),
        "drawer.refresh_apps": Entry(zhHans: "刷新应用列表", zhHant: "重新整理應用程式清單", en: "Refresh Apps"),
        "drawer.expand_help": Entry(zhHans: "展开并行操控工作台", zhHant: "展開並行操控工作台", en: "Expand Multi-Host Dock"),
        "drawer.collapse_help": Entry(zhHans: "收起并行操控工作台", zhHant: "收合並行操控工作台", en: "Collapse Multi-Host Dock"),
        "drawer.connecting": Entry(zhHans: "正在连接 %@：%@", zhHant: "正在連線 %@：%@", en: "Connecting to %@: %@"),
        "drawer.loading_apps": Entry(
            zhHans: "正在加载 %@ 上的可共享应用列表（请确保被控端已授权屏幕录制权限）...",
            zhHant: "正在載入 %@ 上的可共享應用程式清單（請確保被控端已授權螢幕錄製權限）...",
            en: "Loading shareable apps on %@ (ensure Screen Recording is granted on host)..."
        ),
        "drawer.window_count": Entry(zhHans: "%d 个窗口", zhHant: "%d 個視窗", en: "%d window(s)"),

        // Device Editor Sheet
        "editor.add_title": Entry(zhHans: "添加受控端设备", zhHant: "新增受控端裝置", en: "Add Remote Device"),
        "editor.edit_title": Entry(zhHans: "编辑受控端设备", zhHant: "編輯受控端裝置", en: "Edit Remote Device"),
        "editor.alias_label": Entry(zhHans: "设备备注名称", zhHant: "裝置備註名稱", en: "Device Alias"),
        "editor.alias_placeholder": Entry(zhHans: "例如：家里 Mac mini / 公司 MacBook Pro / 工作室主机", zhHant: "例如：家裡 Mac mini / 公司 MacBook Pro / 工作室主機", en: "e.g. Home Mac mini / Office MacBook Pro"),
        "editor.target_label": Entry(zhHans: "设备代码 / openuu://直连串 / IP或域名", zhHant: "裝置代碼 / openuu://直連線串 / IP 或網域", en: "Device Code / openuu:// Link / IP or Host"),
        "editor.target_placeholder": Entry(zhHans: "例如：601 550 599 或 192.168.1.20", zhHant: "例如：601 550 599 或 192.168.1.20", en: "e.g. 601 550 599 or 192.168.1.20"),
        "editor.port_label": Entry(zhHans: "端口", zhHant: "連接埠", en: "Port"),
        "editor.pw_label": Entry(zhHans: "保存访问密码（保存后一键免输连接）", zhHant: "儲存存取密碼（儲存後一鍵免輸連線）", en: "Saved Password (for 1-click connect)"),
        "editor.pw_placeholder": Entry(zhHans: "输入被控端访问密码 / PIN", zhHant: "輸入被控端存取密碼 / PIN", en: "Enter host password / PIN"),
        "editor.group_label": Entry(zhHans: "所属分组", zhHant: "所屬分組", en: "Group"),
        "editor.notes_label": Entry(zhHans: "备注说明（可选）", zhHant: "備註說明（選填）", en: "Notes (optional)"),
        "editor.notes_placeholder": Entry(zhHans: "例如：主力微信挂机 / 编译服务器", zhHant: "例如：主力工作機 / 編譯伺服器", en: "e.g. Main workstation / Build server"),
        "editor.favorite_toggle": Entry(zhHans: "星标置顶到常用列表首位", zhHant: "星標置頂至常用清單首位", en: "Pin to top of Frequent list"),
        "editor.save_btn": Entry(zhHans: "保存设备", zhHant: "儲存裝置", en: "Save Device"),

        // Anti-Fraud Sheet
        "antifraud.title": Entry(zhHans: "防诈骗安全警示", zhHant: "防詐騙安全警示", en: "Anti-Fraud Security Warning"),
        "antifraud.subtitle": Entry(
            zhHans: "开启被控后远端可查看屏幕并操作本机，请务必仔细阅读以下反诈提醒",
            zhHant: "開啟被控後遠端可檢視螢幕並操作本機，請務必仔細閱讀以下防詐提醒",
            en: "Enabling Host Mode lets remote devices view and control your Mac. Please read carefully."
        ),
        "antifraud.banner": Entry(
            zhHans: "凡是陌生人要求你下载或使用本程序开启被控的，100% 是电信网络诈骗！",
            zhHant: "凡是陌生人要求您下載或使用本程式開啟被控的，100% 是電信網路詐騙！",
            en: "If a stranger asks you to install this app or enable remote control, it is 100% a scam!"
        ),
        "antifraud.p1_title": Entry(zhHans: "公检法等公权力机关绝不会要求远控", zhHant: "警方、檢察院、法院等政府機關絕不會要求遠端控制", en: "Authorities will NEVER ask for remote access"),
        "antifraud.p1_detail": Entry(
            zhHans: "公安、检察院、法院、税务、金融监管等任何国家机关，绝不会以“配合调查”“安全账户清查”“征信修复”等名义要求你使用远程控制软件。",
            zhHant: "警方、檢察院、法院、稅務、金融監管等任何政府機關，絕不會以「配合調查」「安全帳戶清查」「信用修復」等名義要求您使用遠端控制軟體。",
            en: "Police, courts, tax offices, or regulators will never ask you to enable screen sharing or remote control for investigations, account verification, or credit fixes."
        ),
        "antifraud.p2_title": Entry(zhHans: "假冒客服指导操作均为骗局", zhHant: "假冒客服引導操作全都是騙局", en: "Fake customer support remote guidance is a scam"),
        "antifraud.p2_detail": Entry(
            zhHans: "凡是以“关闭百万保障 / 免密扣费”“机票退改签理赔”“平台客服协助退款”为由让你开启被控的，均是为了偷看验证码并转走资金。",
            zhHant: "凡是以「取消扣款 / 保險續費」「機票退改簽理賠」「平台客服協助退款」為由要求您開啟被控的，皆為竊取驗證碼並轉走資金的詐騙。",
            en: "Anyone claiming to help cancel subscriptions, process refunds, or handle flight/delivery claims by requesting remote control is trying to steal verification codes and funds."
        ),
        "antifraud.p3_title": Entry(zhHans: "谨防受骗，切勿向陌生人透露设备代码与密码", zhHant: "謹防受騙，切勿向陌生人透露裝置代碼與密碼", en: "Never share your Device Code or PIN with strangers"),
        "antifraud.p3_detail": Entry(
            zhHans: "请仅对本人名下设备或完全信任的亲友开启被控！如遇可疑要求，请立即挂断电话并放弃开启。",
            zhHant: "請僅對本人名下裝置或完全信任的親友開啟被控！若遇可疑要求，請立即掛斷電話並放棄開啟。",
            en: "Only enable remote control for your own devices or people you fully trust. Hang up immediately if anything feels suspicious."
        ),
        "antifraud.dont_show": Entry(zhHans: "下次不再弹出此提示", zhHant: "下次不再彈出此提示", en: "Don't show this warning again"),
        "antifraud.abort": Entry(zhHans: "放弃开启", zhHant: "放棄開啟", en: "Cancel"),
        "antifraud.ack_countdown": Entry(zhHans: "我知道了（%ds）", zhHant: "我知道了（%ds）", en: "I Understand (%ds)"),
        "antifraud.ack": Entry(zhHans: "我知道了", zhHant: "我知道了", en: "I Understand"),

        // Permission Guide Sheet
        "perm_sheet.title": Entry(zhHans: "开启被控需要授予系统权限", zhHant: "開啟被控需要授予系統權限", en: "System Permissions Required"),
        "perm_sheet.subtitle": Entry(
            zhHans: "请前往 macOS「系统设置 ➔ 隐私与安全性」开启以下权限，全部就绪后将自动启动被控服务。",
            zhHant: "請前往 macOS「系統設定 ➔ 隱私權與安全性」開啟以下權限，全部就緒後將自動啟動被控服務。",
            en: "Enable the permissions below in macOS System Settings ➔ Privacy & Security. Host mode will start automatically once granted."
        ),
        "perm_sheet.screen_title": Entry(zhHans: "屏幕录制权限", zhHant: "螢幕錄製權限", en: "Screen Recording"),
        "perm_sheet.screen_sub": Entry(zhHans: "用于捕获你共享的单个应用窗口或整屏桌面画面", zhHant: "用於擷取您共享的單個應用程式視窗或全螢幕桌面畫面", en: "Required to capture shared app windows or full desktop"),
        "perm_sheet.ax_title": Entry(zhHans: "辅助功能权限", zhHant: "輔助使用權限", en: "Accessibility"),
        "perm_sheet.ax_sub": Entry(zhHans: "用于接收控制端的鼠标点击、滚轮、快捷键与中文输入法", zhHant: "用於接收控制端的滑鼠點擊、滾輪、快捷鍵與文字輸入", en: "Required to receive remote clicks, scrolling, shortcuts & text input"),
        "perm_sheet.open_settings": Entry(zhHans: "去系统设置开启", zhHant: "前往系統設定", en: "Open Settings"),
        "perm_sheet.tip": Entry(
            zhHans: "提示：首次勾选「屏幕录制」后，若系统提示退出并重开，重启 OpenUU 即可立即生效。",
            zhHant: "提示：首次勾選「螢幕錄製」後，若系統提示結束並重新開啟，重啟 OpenUU 即可立即生效。",
            en: "Tip: After granting Screen Recording for the first time, relaunch OpenUU if macOS prompts you to."
        ),
        "perm_sheet.relaunch": Entry(zhHans: "重启应用生效", zhHant: "重啟應用程式生效", en: "Relaunch App"),
        "perm_sheet.open_pending": Entry(zhHans: "打开待开启项设置", zhHant: "開啟待授權項目設定", en: "Open Missing Setting"),
        "perm_sheet.start_now": Entry(zhHans: "我已开启，立即启动被控", zhHant: "我已開啟，立即啟動被控", en: "I've Enabled Them — Start Host"),
        "perm_sheet.recheck": Entry(zhHans: "重新检测权限", zhHant: "重新偵測權限", en: "Re-check Permissions"),
        "perm_sheet.granted": Entry(zhHans: "已开启", zhHant: "已開啟", en: "Enabled"),
        "perm_sheet.not_granted": Entry(zhHans: "未开启", zhHant: "未開啟", en: "Not Enabled"),
        "perm.missing_both": Entry(zhHans: "缺少屏幕录制与辅助功能权限", zhHant: "缺少螢幕錄製與輔助使用權限", en: "Missing Screen Recording & Accessibility"),
        "perm.missing_screen": Entry(zhHans: "缺少屏幕录制权限", zhHant: "缺少螢幕錄製權限", en: "Missing Screen Recording permission"),
        "perm.missing_ax": Entry(zhHans: "缺少辅助功能权限", zhHant: "缺少輔助使用權限", en: "Missing Accessibility permission"),
        "perm.feedback_both": Entry(
            zhHans: "尚未检测到「屏幕录制」与「辅助功能」权限，请点击上方按钮前往系统设置勾选 OpenUU。",
            zhHant: "尚未偵測到「螢幕錄製」與「輔助使用」權限，請點擊上方按鈕前往系統設定勾選 OpenUU。",
            en: "Screen Recording and Accessibility permissions are not detected yet. Open System Settings above and enable OpenUU."
        ),
        "perm.feedback_screen": Entry(
            zhHans: "尚未检测到「屏幕录制」权限。若你已在系统设置中勾选 OpenUU，点击下方「重启应用生效」即可完成开启。",
            zhHant: "尚未偵測到「螢幕錄製」權限。若您已在系統設定中勾選 OpenUU，點擊下方「重啟應用程式生效」即可完成開啟。",
            en: "Screen Recording is not detected yet. If you already enabled OpenUU in System Settings, click Relaunch App below."
        ),
        "perm.feedback_ax": Entry(
            zhHans: "尚未检测到「辅助功能」权限，请在「系统设置 ➔ 隐私与安全性 ➔ 辅助功能」中打开 OpenUU 开关。",
            zhHant: "尚未偵測到「輔助使用」權限，請在「系統設定 ➔ 隱私權與安全性 ➔ 輔助使用」中開啟 OpenUU 開關。",
            en: "Accessibility is not detected yet. Enable OpenUU in System Settings ➔ Privacy & Security ➔ Accessibility."
        ),

        // Settings & Quality Tab
        "settings.video_group": Entry(zhHans: "画面流畅度与被控窗口隔离", zhHant: "畫面流暢度與被控視窗隔離", en: "Frame Rate & Host Window Isolation"),
        "session.chroma444": Entry(zhHans: "保留彩色文字细节，需要两端支持 VP9 4:4:4", zhHant: "保留彩色文字細節，需要兩端支援 VP9 4:4:4", en: "Preserve color detail in text when both Macs support VP9 4:4:4"),
        "session.video_enhancement": Entry(zhHans: "AI 画质增强", zhHant: "AI 畫質增強", en: "AI Upscaling"),
        "settings.video_quality": Entry(zhHans: "被控端最高画质", zhHant: "被控端最高畫質", en: "Maximum Host Video Quality"),
        "settings.video_quality.auto": Entry(zhHans: "自动", zhHant: "自動", en: "Auto"),
        "settings.video_quality.standard": Entry(zhHans: "标清", zhHant: "標清", en: "SD"),
        "settings.video_quality.hd": Entry(zhHans: "高清", zhHant: "高清", en: "HD"),
        "settings.video_quality.superHD": Entry(zhHans: "超清", zhHant: "超清", en: "Full HD"),
        "settings.video_quality.bluRay": Entry(zhHans: "蓝光", zhHant: "藍光", en: "Blu-ray"),
        "settings.video_quality.original": Entry(zhHans: "原画", zhHant: "原畫", en: "Original"),
        "session.video_quality": Entry(zhHans: "会话画质", zhHant: "工作階段畫質", en: "Session Video Quality"),
        "settings.video_bitrate": Entry(zhHans: "编码码率上限", zhHant: "編碼位元率上限", en: "Encoder Bitrate Limit"),
        "settings.video_bitrate_preset": Entry(zhHans: "预设 · %d Mbps", zhHant: "預設 · %d Mbps", en: "Preset · %d Mbps"),
        "settings.video_bitrate_hint": Entry(zhHans: "输入 1–120 Mbps，0 为自动。实际编码分辨率和码率仍受网络及缩采样设置限制。", zhHant: "輸入 1–120 Mbps，0 為自動。實際編碼解析度和位元率仍受網路及縮採樣設定限制。", en: "Enter 1–120 Mbps, or 0 for Auto. Network conditions and downsampling settings still constrain the encoded resolution and bitrate."),
        "settings.max_fps": Entry(zhHans: "最高帧率档位:", zhHant: "最高幀率檔位:", en: "Max Frame Rate:"),
        "settings.fps_30": Entry(zhHans: "30 FPS (省流最稳)", zhHant: "30 FPS (省流最穩)", en: "30 FPS (Stable)"),
        "settings.fps_45": Entry(zhHans: "45 FPS (均衡推荐)", zhHant: "45 FPS (均衡推薦)", en: "45 FPS (Balanced)"),
        "settings.fps_60": Entry(zhHans: "60 FPS (局域网丝滑)", zhHant: "60 FPS (區域網路絲滑)", en: "60 FPS (Smooth)"),
        "settings.fps_unlimited": Entry(zhHans: "无上限", zhHant: "無上限", en: "Unlimited"),
        "settings.capture_scheme": Entry(zhHans: "被控窗口方案:", zhHant: "被控視窗方案:", en: "Capture Mode:"),
        "settings.scheme_main": Entry(zhHans: "方案A：主屏模式（OBS防裁剪 + 出屏自动拉入）", zhHant: "方案A：主螢幕模式（防裁切 + 出螢幕自動拉回）", en: "Mode A: Main Display (Anti-clip + Auto-reclaim)"),
        "settings.scheme_virtual": Entry(zhHans: "方案C：虚拟副屏隔离（后台无感不打扰主屏）", zhHant: "方案C：虛擬副螢幕隔離（背景無感不干擾主螢幕）", en: "Mode C: Virtual Display Isolation (Background)"),
        "settings.return_main_display": Entry(zhHans: "一键移回主屏", zhHant: "一鍵移回主螢幕", en: "Move Windows Back"),
        "settings.virtual_resolution": Entry(zhHans: "虚拟副屏显示模式", zhHant: "虛擬副螢幕顯示模式", en: "Virtual Display Mode"),
        "settings.virtual_resolution_reset": Entry(zhHans: "恢复默认", zhHant: "恢復預設", en: "Restore Default"),
        "settings.virtual_resolution_hint": Entry(zhHans: "4K HiDPI 型号使用 macOS 原生缩放，固定 3840×2160 像素、1920×1080 逻辑桌面。切换档位自动生效，画面可能短暂刷新。", zhHant: "4K HiDPI 型號使用 macOS 原生縮放，固定 3840×2160 像素、1920×1080 邏輯桌面。切換檔位自動生效，畫面可能短暫更新。", en: "The 4K HiDPI model uses native macOS scaling: 3840×2160 pixels and a 1920×1080 logical desktop. Changes apply automatically and may briefly refresh the video."),
        "settings.hidpi_downsampling": Entry(zhHans: "HiDPI 超采样推流", zhHant: "HiDPI 超採樣串流", en: "HiDPI Supersampling"),
        "settings.hidpi_downsampling_hint": Entry(zhHans: "4K HiDPI 虚拟副屏和原画档保留原生像素分辨率，窗口显示与输入仍按逻辑尺寸映射。其他单窗口可将 2× 采集滤波至 1× 编码。输出仍受画质与网络限制，共享中切换即生效。", zhHant: "4K HiDPI 虛擬副螢幕和原畫檔保留原生像素解析度，視窗顯示與輸入仍按邏輯尺寸對應。其他單視窗可將 2× 擷取濾波至 1× 編碼。輸出仍受畫質與網路限制，共享中切換即生效。", en: "The 4K HiDPI virtual display and Original quality retain native pixel resolution; window sizing and input use logical coordinates. Other single windows can downsample 2× capture to 1× encoding. Quality and network limits still apply; changes take effect while sharing."),
        "settings.dyn_res": Entry(
            zhHans: "动态分辨率加速（高速滚动/播放视频时智能降采样，静止恢复 Retina 锐利文字）",
            zhHant: "動態解析度加速（高速捲動/播放影片時智慧降取樣，靜止恢復 Retina 銳利文字）",
            en: "Dynamic resolution boost (downscales during fast scrolling/video, restores sharp Retina text at rest)"
        ),
        "settings.debug_hud": Entry(
            zhHans: "显示画面监控浮窗",
            zhHant: "顯示畫面監控浮窗",
            en: "Show video stats"
        ),
        "settings.hud_position": Entry(zhHans: "监控位置", zhHant: "監控位置", en: "Stats position"),
        "settings.hud_position.topLeft": Entry(zhHans: "左上", zhHant: "左上", en: "Top left"),
        "settings.hud_position.topCenter": Entry(zhHans: "中上", zhHant: "中上", en: "Top center"),
        "settings.hud_position.topRight": Entry(zhHans: "右上", zhHant: "右上", en: "Top right"),
        "settings.hud_position.bottomLeft": Entry(zhHans: "左下", zhHant: "左下", en: "Bottom left"),
        "settings.hud_position.bottomCenter": Entry(zhHans: "中下", zhHant: "中下", en: "Bottom center"),
        "settings.hud_position.bottomRight": Entry(zhHans: "右下", zhHant: "右下", en: "Bottom right"),
        "settings.synergy_group": Entry(zhHans: "多机键鼠、远端音频与剪贴板无缝协同", zhHant: "多機鍵鼠、遠端音訊與剪貼簿無縫協同", en: "Input, Remote Audio & Clipboard Synergy"),
        "settings.remote_audio": Entry(
            zhHans: "远端音频实时传输（将当前远控应用或整屏桌面声音实时传至控制端）",
            zhHant: "遠端音訊即時傳輸（將目前遠控應用程式或全螢幕桌面聲音即時傳至控制端）",
            en: "Stream remote audio in real time (per-app or full desktop audio to controller)"
        ),
        "settings.mute_host": Entry(
            zhHans: "远控传声时被控端电脑自动静音（单窗口模式仅静音对应应用，断开后自动恢复外放）",
            zhHant: "遠控傳聲時被控端電腦自動靜音（單視窗模式僅靜音對應應用程式，斷線後自動恢復外放）",
            en: "Auto-mute host while streaming audio (mutes only the shared app in single-window mode; restores on disconnect)"
        ),
        "settings.clipboard_sync": Entry(
            zhHans: "跨多机双向剪贴板同步（复制文字 / 图片 / 文件自动同步至所有已连设备）",
            zhHant: "跨多機雙向剪貼簿同步（複製文字 / 圖片 / 檔案自動同步至所有已連線裝置）",
            en: "Two-way clipboard sync across hosts (text, images & files)"
        ),
        "settings.notif_sync": Entry(
            zhHans: "远端消息通知横幅与本地 Dock 图标未读红点同步",
            zhHant: "遠端訊息通知橫幅與本機 Dock 圖示未讀紅點同步",
            en: "Sync remote notification banners and local Dock unread badges"
        ),
        "settings.silent_click": Entry(zhHans: "静默点击模式（后台注入不抢物理鼠标）", zhHant: "靜默點擊模式（背景注入不搶實體滑鼠）", en: "Silent click (non-intrusive)"),
        "settings.hover_cursor": Entry(zhHans: "同步远端光标形状", zhHant: "同步遠端游標形狀", en: "Sync remote cursor"),
        "settings.prevent_sleep": Entry(zhHans: "共享期间阻止被控端息屏", zhHant: "共享期間防止被控端休眠", en: "Prevent display sleep"),
        "settings.startup_group": Entry(zhHans: "开机启动与自动被控", zhHant: "開機啟動與自動被控", en: "Startup & Auto-Host"),
        "settings.launch_at_login": Entry(zhHans: "开机自动启动 OpenUU（登录 macOS 后自动启动）", zhHant: "開機自動啟動 OpenUU（登入 macOS 後自動啟動）", en: "Launch OpenUU automatically at login"),
        "settings.launch_at_login_approval_hint": Entry(zhHans: "需要在「系统设置 → 通用 → 登录项」中允许 OpenUU 后开机自启才会生效", zhHant: "需要在「系統設定 → 一般 → 登入項目」中允許 OpenUU 後開機自啟才會生效", en: "Approval required in System Settings → General → Login Items for launch at login to take effect."),
        "settings.open_login_items_btn": Entry(zhHans: "打开登录项设置", zhHant: "開啟登入項目設定", en: "Open Login Items"),
        "settings.auto_start_host": Entry(zhHans: "启动后自动开启被控远程（允许其他设备直接连接本机）", zhHant: "啟動後自動開啟被控遠端（允許其他裝置直接連線本機）", en: "Automatically start Host Mode on launch (ready for remote connections)"),
        "log.launch_at_login_on": Entry(zhHans: "[启动] 已开启开机自动启动", zhHant: "[啟動] 已開啟開機自動啟動", en: "[Startup] Launch at login enabled"),
        "log.launch_at_login_off": Entry(zhHans: "[启动] 已关闭开机自动启动", zhHant: "[啟動] 已關閉開機自動啟動", en: "[Startup] Launch at login disabled"),
        "log.launch_at_login_approval": Entry(zhHans: "[启动] 已提交开机自启，请在「系统设置 → 登录项」中批准", zhHant: "[啟動] 已提交開機自啟，請在「系統設定 → 登入項目」中核准", en: "[Startup] Launch at login registered — approve in System Settings → Login Items"),
        "log.launch_at_login_failed": Entry(zhHans: "[启动] 设置开机自启失败: %@", zhHant: "[啟動] 設定開機自啟失敗: %@", en: "[Startup] Failed to update launch at login: %@"),
        "log.host_auto_started_on_launch": Entry(zhHans: "[被控端] 启动后已自动开启被控远程监听", zhHant: "[被控端] 啟動後已自動開啟被控遠端監聽", en: "[Host] Automatically started Host Mode on launch"),
        "log.host_autostart_need_perm": Entry(zhHans: "[被控端] 已开启启动自动被控，但缺少屏幕录制/辅助功能权限，请先授权", zhHant: "[被控端] 已開啟啟動自動被控，但缺少螢幕錄製/輔助使用權限，請先授權", en: "[Host] Auto-start Host skipped: Screen Recording or Accessibility permission missing"),
        "settings.perms_group": Entry(zhHans: "本机作为被控端所需系统权限", zhHant: "本機作為被控端所需系統權限", en: "Host System Permissions"),
        "settings.recheck_btn": Entry(zhHans: "重新检测", zhHant: "重新偵測", en: "Re-check"),
        "settings.perm_screen": Entry(zhHans: "屏幕录制权限（被控端捕获窗口画面必需）", zhHant: "螢幕錄製權限（被控端擷取視窗畫面必需）", en: "Screen Recording (required to capture windows)"),
        "settings.perm_direct": Entry(zhHans: "直接窗口访问（免系统弹窗自动枚举被控应用）", zhHant: "直接視窗存取（免系統彈窗自動列舉被控應用程式）", en: "Direct Window Access (enumerate apps without prompts)"),
        "settings.perm_ax": Entry(zhHans: "辅助功能权限（被控端接收远程键鼠点击与中文输入法直通必需）", zhHant: "輔助使用權限（被控端接收遠端鍵鼠點擊與輸入法直通必需）", en: "Accessibility (required for remote mouse, keyboard & IME)"),
        "settings.perm_status_row": Entry(zhHans: "%@：%@", zhHant: "%@：%@", en: "%@: %@"),
        "settings.perm_authorized": Entry(zhHans: "已授权", zhHant: "已授權", en: "Granted"),
        "settings.perm_unauthorized": Entry(zhHans: "未授权", zhHant: "未授權", en: "Not Granted"),
        "settings.grant_btn": Entry(zhHans: "去授权", zhHant: "前往授權", en: "Grant"),
        "settings.trusted_group": Entry(zhHans: "已信任免密证书设备白名单 (%d)", zhHant: "已信任免密憑證裝置白名單 (%d)", en: "Trusted Passwordless Devices (%d)"),
        "settings.revoke_trust": Entry(zhHans: "撤销免密授权", zhHant: "撤銷免密授權", en: "Revoke Trust"),
        "settings.update_group": Entry(zhHans: "版本维护与自动更新", zhHant: "版本維護與自動更新", en: "Software Updates"),
        "settings.current_version": Entry(zhHans: "当前客户端版本：%@", zhHant: "目前用戶端版本：%@", en: "Current Version: %@"),
        "settings.view_update_btn": Entry(zhHans: "查看更新内容 / 一键更新", zhHant: "檢視更新內容 / 一鍵更新", en: "View Update / Install"),
        "settings.view_notes_btn": Entry(zhHans: "查看版本说明", zhHant: "檢視版本說明", en: "Release Notes"),
        "settings.checking_btn": Entry(zhHans: "正在检查...", zhHant: "正在檢查...", en: "Checking..."),
        "settings.check_now_btn": Entry(zhHans: "立即检查更新", zhHant: "立即檢查更新", en: "Check for Updates"),
        "settings.auto_check_policy": Entry(zhHans: "自动检查策略:", zhHant: "自動檢查策略:", en: "Check Policy:"),

        // Network & Logs Tab
        "net.config_group": Entry(
            zhHans: "跨网连接与服务域名配置（局域网 mDNS ➔ 原生公网 IPv6 ➔ STUN 打洞 ➔ 专属中继 ➔ 全球节点保底）",
            zhHant: "跨網連線與服務網域設定（區域網路 mDNS ➔ 原生公網 IPv6 ➔ STUN 打洞 ➔ 專屬中繼 ➔ 全球節點備援）",
            en: "WAN & Server Configuration (LAN mDNS ➔ IPv6 ➔ STUN P2P ➔ Custom Relay ➔ Public Fallback)"
        ),
        "net.coord_label": Entry(zhHans: "设备码寻址 (Coord):", zhHant: "裝置碼尋址 (Coord):", en: "Signaling (Coord):"),
        "net.relay_label": Entry(zhHans: "打洞与中继 (Relay):", zhHant: "打洞與中繼 (Relay):", en: "Traversal & Relay:"),
        "net.token_label": Entry(zhHans: "中继鉴权 Token:", zhHant: "中繼驗證 Token:", en: "Relay Auth Token:"),
        "net.token_placeholder": Entry(zhHans: "中继服务 Bearer Token（无鉴权可留空）", zhHant: "中繼服務 Bearer Token（無驗證可留空）", en: "Relay Bearer Token (leave empty if open)"),
        "net.public_fallback": Entry(zhHans: "保留全球公共节点作为终极兜底", zhHant: "保留全球公共節點作為終極備援", en: "Allow public relay fallback"),
        "net.insecure_tls": Entry(zhHans: "允许自签 TLS 证书", zhHant: "允許自簽 TLS 憑證", en: "Allow self-signed TLS"),
        "net.use_public_btn": Entry(zhHans: "使用公共服务域名", zhHant: "使用公共服務網域", en: "Use Public Servers"),
        "net.save_btn": Entry(zhHans: "保存网络配置", zhHant: "儲存網路設定", en: "Save Network Config"),
        "net.selfhost_desc": Entry(
            zhHans: "想独享满速带宽？点击下方提示词区域即可自动复制并打开 GitHub 仓库，把提示词直接发给你的 AI 助手（Claude Code / Cursor / Antigravity 等）即可自动部署专属服务器：",
            zhHant: "想獨享滿速頻寬？點擊下方提示詞區域即可自動複製並開啟 GitHub 倉庫，將提示詞直接傳給您的 AI 助手（Claude Code / Cursor / Antigravity 等）即可自動部署專屬伺服器：",
            en: "Want dedicated full-speed bandwidth? Click below to copy the AI deployment prompt and open our GitHub repo, then paste it into your AI coding assistant (Claude Code / Cursor / Antigravity):"
        ),
        "net.selfhost_help": Entry(zhHans: "点击复制 AI 部署提示词并打开 GitHub 仓库 (%@)", zhHant: "點擊複製 AI 部署提示詞並開啟 GitHub 倉庫 (%@)", en: "Copy AI deploy prompt and open GitHub (%@)"),
        "net.selfhost_title": Entry(zhHans: "自建专属机房 · AI 自动部署提示词", zhHant: "自建專屬節點 · AI 自動部署提示詞", en: "Self-Host Server · AI Auto-Deploy Prompt"),
        "net.selfhost_copied": Entry(zhHans: "✓ 已复制提示词", zhHant: "✓ 已複製提示詞", en: "✓ Prompt Copied"),
        "net.copy_prompt_only": Entry(zhHans: "仅复制提示词", zhHant: "僅複製提示詞", en: "Copy Prompt"),
        "net.copy_prompt_github": Entry(zhHans: "复制提示词并打开 GitHub", zhHant: "複製提示詞並開啟 GitHub", en: "Copy & Open GitHub"),
        "net.logs_title": Entry(zhHans: "实时分级诊断日志", zhHant: "即時分級診斷日誌", en: "Live Diagnostic Logs"),
        "net.log_level_label": Entry(zhHans: "级别", zhHant: "層級", en: "Level"),
        "net.copy_report": Entry(zhHans: "复制诊断报告", zhHant: "複製診斷報告", en: "Copy Report"),
        "net.open_log_dir": Entry(zhHans: "打开日志目录", zhHant: "開啟日誌目錄", en: "Reveal Log Folder"),
        "net.selfhost_prompt": Entry(
            zhHans: """
            请帮我部署一套私有的 OpenUU 跨网寻址（Coord）与打洞中继（Relay）服务器。
            开源仓库地址：https://github.com/x6nux-oss/OpenUU （请先拉取或阅读仓库下的 deploy/ 目录与 README.md）。

            部署要求：
            1. 云服务器方案请参考 `deploy/docker-compose.yml`、`deploy/Dockerfile.coord` 与 `deploy/Caddyfile`；零暴露公网 IP 方案请参考 `deploy/cloudflare-worker` 与 `deploy/cloudflare-relay-worker`（Cloudflare Workers + D1 + Tunnel）。
            2. 先向我确认服务器 SSH 信息与解析好的 Coord / Relay 二级域名（或是否采用纯 IP 自签证书 / Cloudflare 方案）。
            3. 自动完成容器构建启动、HTTPS 证书签发、端口放行（TCP 80/443，UDP 443/3478/7842）及中继鉴权 Bearer Token 配置，并验证 `/health` 接口返回正常。
            4. 部署完成后，直接输出需要填入 OpenUU「网络与日志」页面的三项配置：设备码寻址 (Coord URL)、打洞与中继 (Relay URL)、中继鉴权 Token。
            """,
            zhHant: """
            請幫我部署一套私有的 OpenUU 跨網尋址（Coord）與打洞中繼（Relay）伺服器。
            開源倉庫位址：https://github.com/x6nux-oss/OpenUU （請先拉取或閱讀倉庫下的 deploy/ 目錄與 README.md）。

            部署要求：
            1. 雲端伺服器方案請參考 `deploy/docker-compose.yml`、`deploy/Dockerfile.coord` 與 `deploy/Caddyfile`；零暴露公網 IP 方案請參考 `deploy/cloudflare-worker` 與 `deploy/cloudflare-relay-worker`（Cloudflare Workers + D1 + Tunnel）。
            2. 先向我確認伺服器 SSH 資訊與解析好的 Coord / Relay 二級網域（或是否採用純 IP 自簽憑證 / Cloudflare 方案）。
            3. 自動完成容器建置啟動、HTTPS 憑證簽發、連接埠放行（TCP 80/443，UDP 443/3478/7842）及中繼驗證 Bearer Token 設定，並驗證 `/health` 介面回傳正常。
            4. 部署完成後，直接輸出需要填入 OpenUU「網路與日誌」頁面的三項設定：裝置碼尋址 (Coord URL)、打洞與中繼 (Relay URL)、中繼驗證 Token。
            """,
            en: """
            Please help me deploy a private OpenUU Signaling (Coord) and Traversal/Relay server.
            Repository: https://github.com/x6nux-oss/OpenUU (please clone or inspect `deploy/` and `README.md` first).

            Requirements:
            1. For a VPS/cloud server, refer to `deploy/docker-compose.yml`, `deploy/Dockerfile.coord`, and `deploy/Caddyfile`. For a zero-exposed-IP setup, refer to `deploy/cloudflare-worker` and `deploy/cloudflare-relay-worker` (Cloudflare Workers + D1 + Tunnel).
            2. Confirm my server SSH details and Coord/Relay subdomains first (or whether to use an IP with self-signed TLS / Cloudflare).
            3. Build and start the containers, provision HTTPS certificates, open required firewall ports (TCP 80/443, UDP 443/3478/7842), configure the relay Bearer Token, and verify `/health` responds normally.
            4. Once deployed, print the 3 fields to paste into OpenUU's Network & Logs page: Signaling (Coord URL), Traversal & Relay (Relay URL), and Relay Auth Token.
            """
        ),

        // Log Levels & Network Tiers & Online States
        "log.level.debug": Entry(zhHans: "全部 (DEBUG+)", zhHant: "全部 (DEBUG+)", en: "All (DEBUG+)"),
        "log.level.info": Entry(zhHans: "常规 (INFO+)", zhHant: "一般 (INFO+)", en: "Info (INFO+)"),
        "log.level.warn": Entry(zhHans: "警告 (WARN+)", zhHant: "警告 (WARN+)", en: "Warn (WARN+)"),
        "log.level.error": Entry(zhHans: "仅错误 (ERROR)", zhHant: "僅錯誤 (ERROR)", en: "Errors (ERROR)"),
        "tier.lan": Entry(zhHans: "局域网直连", zhHant: "區域網路直連", en: "LAN Direct"),
        "tier.wan_direct": Entry(zhHans: "P2P 直连", zhHant: "P2P 直連", en: "P2P Direct"),
        "tier.wan_relay": Entry(zhHans: "中继保底", zhHant: "中繼備援", en: "Relay"),
        "online.lan": Entry(zhHans: "局域网在线", zhHant: "區域網路線上", en: "LAN Online"),
        "online.wan": Entry(zhHans: "远程在线", zhHant: "遠端線上", en: "Remote Online"),
        "online.offline": Entry(zhHans: "离线/待机", zhHant: "離線/待機", en: "Offline"),
        "device.ticket_with_code": Entry(zhHans: "%@ (直连串)", zhHant: "%@ (直連線串)", en: "%@ (Direct Link)"),
        "device.ticket_only": Entry(zhHans: "跨网直连串 (openuu://…)", zhHant: "跨網直連線串 (openuu://…)", en: "Direct Link (openuu://…)"),
        "device.default_mac_name": Entry(zhHans: "远程 Mac", zhHant: "遠端 Mac", en: "Remote Mac"),
        "device.remote_window": Entry(zhHans: "远程窗口", zhHant: "遠端視窗", en: "Remote Window"),
        "device.full_desktop_name": Entry(zhHans: "整台电脑桌面 (%@)", zhHant: "整台電腦桌面 (%@)", en: "Full Desktop (%@)"),
        "device.full_desktop_short": Entry(zhHans: "整台桌面 (%@)", zhHant: "全螢幕桌面 (%@)", en: "Full Desktop (%@)"),
        "device.full_desktop_a11y": Entry(zhHans: "整台电脑桌面", zhHant: "整台電腦桌面", en: "Full Desktop"),
        "device.remote_desktop_title": Entry(zhHans: "远程桌面 - %@", zhHant: "遠端桌面 - %@", en: "Remote Desktop - %@"),

        // App Updater
        "settings.update_channel": Entry(zhHans: "更新通道", zhHant: "更新通道", en: "Update Channel"),
        "upd.channel.stable": Entry(zhHans: "稳定版（推荐）", zhHant: "穩定版（推薦）", en: "Stable (Recommended)"),
        "upd.channel.beta": Entry(zhHans: "测试版（Beta，含实验性功能）", zhHant: "測試版（Beta，含實驗性功能）", en: "Beta (Experimental)"),
        "upd.channel.dev": Entry(zhHans: "开发版（Dev，自动构建）", zhHant: "開發版（Dev，自動建置）", en: "Dev (Automatic Builds)"),
        "upd.sheet.beta_badge": Entry(zhHans: "测试版 Beta", zhHant: "測試版 Beta", en: "Beta"),
        "upd.policy.launch_daily": Entry(zhHans: "打开时与每天自动检查（推荐）", zhHant: "啟動時與每日自動檢查（推薦）", en: "On launch & daily (Recommended)"),
        "upd.policy.daily": Entry(zhHans: "每天自动检查一次", zhHant: "每日自動檢查一次", en: "Daily"),
        "upd.policy.manual": Entry(zhHans: "仅手动检查", zhHant: "僅手動檢查", en: "Manual only"),
        "upd.status.not_checked": Entry(zhHans: "尚未检查更新", zhHant: "尚未檢查更新", en: "Not checked yet"),
        "upd.status.current_ver": Entry(zhHans: "当前版本 %@", zhHant: "目前版本 %@", en: "Current %@"),
        "upd.status.last_checked": Entry(zhHans: "上次检查：%@", zhHant: "上次檢查：%@", en: "Last checked: %@"),
        "upd.status.checking": Entry(zhHans: "正在检查新版本...", zhHant: "正在檢查新版本...", en: "Checking for updates..."),
        "upd.status.available": Entry(zhHans: "发现新版本 %@（当前 %@）", zhHant: "發現新版本 %@（目前 %@）", en: "Update available: %@ (current %@)"),
        "upd.status.up_to_date": Entry(zhHans: "当前已是最新版本 (%@)", zhHant: "目前已是最新版本 (%@)", en: "Up to date (%@)"),
        "upd.status.failed": Entry(zhHans: "检查更新失败：%@", zhHant: "檢查更新失敗：%@", en: "Update check failed: %@"),
        "upd.err.unreachable": Entry(zhHans: "无法连接更新服务器", zhHant: "無法連線更新伺服器", en: "Unable to reach update server"),
        "upd.err.bad_status": Entry(zhHans: "服务器返回异常状态", zhHant: "伺服器回傳異常狀態", en: "Server returned an error status"),
        "upd.err.no_asset": Entry(zhHans: "该版本没有可用于 macOS 的安装包", zhHant: "該版本沒有可用於 macOS 的安裝包", en: "This release has no macOS package"),
        "upd.err.sha_mismatch": Entry(zhHans: "安装包 SHA-256 校验不一致，已中止替换", zhHant: "安裝檔 SHA-256 驗證不一致，已中止替換", en: "Installer SHA-256 checksum mismatch; update aborted"),
        "upd.err.dmg_mount": Entry(zhHans: "挂载 DMG 失败: %@", zhHant: "掛載 DMG 失敗: %@", en: "Failed to mount DMG: %@"),
        "upd.err.app_missing": Entry(zhHans: "镜像内未找到 OpenUU.app", zhHant: "映像檔內未找到 OpenUU.app", en: "OpenUU.app not found in disk image"),
        "upd.err.http_download": Entry(zhHans: "下载返回 HTTP %d", zhHant: "下載回傳 HTTP %d", en: "Download returned HTTP %d"),
        "upd.phase.verifying_dmg": Entry(zhHans: "正在校验并静默挂载更新镜像...", zhHant: "正在驗證並背景掛載更新映像檔...", en: "Verifying and mounting update image..."),
        "upd.phase.failed_auto": Entry(
            zhHans: "自动更新失败：%@。你可点击右侧「浏览器下载」手动覆盖安装。",
            zhHant: "自動更新失敗：%@。您可點擊右側「瀏覽器下載」手動覆蓋安裝。",
            en: "Auto-update failed: %@. You can click \"Download in Browser\" to install manually."
        ),
        "upd.phase.mounted_open": Entry(zhHans: "已挂载更新镜像，正在打开安装目录...", zhHant: "已掛載更新映像檔，正在開啟安裝目錄...", en: "Update image mounted, opening installer..."),
        "upd.phase.replacing": Entry(zhHans: "正在替换 OpenUU (%@) 并自动重启...", zhHant: "正在替換 OpenUU (%@) 並自動重啟...", en: "Installing OpenUU (%@) and relaunching..."),
        "upd.sheet.found_title": Entry(zhHans: "发现新版本 %@", zhHant: "發現新版本 %@", en: "New Version Available: %@"),
        "upd.sheet.latest_title": Entry(zhHans: "当前已是最新版本", zhHant: "目前已是最新版本", en: "You're Up to Date"),
        "upd.sheet.current_badge": Entry(zhHans: "当前 %@", zhHant: "目前 %@", en: "Current %@"),
        "upd.sheet.release_date": Entry(zhHans: "发布日期：%@", zhHant: "發布日期：%@", en: "Released: %@"),
        "upd.sheet.package_size": Entry(zhHans: "安装包：%@", zhHant: "安裝檔：%@", en: "Size: %@"),
        "upd.sheet.notes_header": Entry(zhHans: "更新内容 (%@)", zhHant: "更新內容 (%@)", en: "Release Notes (%@)"),
        "upd.sheet.no_notes": Entry(
            zhHans: "暂无详细更新说明，可前往 GitHub Releases 页面查看完整提交记录。",
            zhHant: "暫無詳細更新說明，可前往 GitHub Releases 頁面檢視完整變更記錄。",
            en: "No detailed release notes available. Visit GitHub Releases for the full changelog."
        ),
        "upd.sheet.downloading_pct": Entry(zhHans: "正在下载更新包：%.1f / %.1f MB (%d%%)", zhHant: "正在下載更新檔：%.1f / %.1f MB (%d%%)", en: "Downloading: %.1f / %.1f MB (%d%%)"),
        "upd.sheet.downloading_mb": Entry(zhHans: "正在下载更新包：%.1f MB...", zhHant: "正在下載更新檔：%.1f MB...", en: "Downloading: %.1f MB..."),
        "upd.sheet.cancel_dl": Entry(zhHans: "取消下载", zhHant: "取消下載", en: "Cancel"),
        "upd.sheet.skip_ver": Entry(zhHans: "忽略此版本", zhHant: "略過此版本", en: "Skip Version"),
        "upd.sheet.open_github": Entry(zhHans: "前往 GitHub Releases", zhHant: "前往 GitHub Releases", en: "GitHub Releases"),
        "upd.sheet.later": Entry(zhHans: "稍后", zhHant: "稍後", en: "Later"),
        "upd.sheet.browser_dl": Entry(zhHans: "浏览器下载", zhHant: "瀏覽器下載", en: "Download in Browser"),
        "upd.sheet.one_click_install": Entry(zhHans: "一键下载并重启更新", zhHant: "一鍵下載並重啟更新", en: "Download & Install"),
        "upd.sheet.recheck": Entry(zhHans: "重新检查", zhHant: "重新檢查", en: "Check Again"),
        "upd.code_block_default": Entry(zhHans: "命令 / 代码", zhHant: "指令 / 程式碼", en: "Command / Code"),

        // Proxy Window Controls, HUD & File Transfer
        "proxy.close_remote": Entry(zhHans: " 关对端窗", zhHant: " 關對端窗", en: " Close App"),
        "proxy.close_remote_a11y": Entry(zhHans: "关闭对端软件窗口", zhHant: "關閉對端軟體視窗", en: "Close remote app window"),
        "proxy.close_remote_tip": Entry(zhHans: "关闭被控端上的这个软件窗口 (⌘W)", zhHant: "關閉被控端上的這個軟體視窗 (⌘W)", en: "Close this window on the remote host (⌘W)"),
        "proxy.audio_toggle_a11y": Entry(zhHans: "切换远端声音", zhHant: "切換遠端聲音", en: "Toggle remote audio"),
        "proxy.audio_unmute_a11y": Entry(zhHans: "取消静音远端声音", zhHant: "取消靜音遠端聲音", en: "Unmute remote audio"),
        "proxy.audio_mute_a11y": Entry(zhHans: "静音远端声音", zhHant: "靜音遠端聲音", en: "Mute remote audio"),
        "proxy.audio_on_tip": Entry(zhHans: "远端声音已开启（点击静音）", zhHant: "遠端聲音已開啟（點擊靜音）", en: "Remote audio on (click to mute)"),
        "proxy.audio_off_tip": Entry(zhHans: "远端声音已静音（点击开启声音）", zhHant: "遠端聲音已靜音（點擊開啟聲音）", en: "Remote audio muted (click to unmute)"),
        "proxy.close_stream": Entry(zhHans: " 关投屏", zhHant: " 關投屏", en: " Close"),
        "proxy.exit_remote": Entry(zhHans: " 退出远程", zhHant: " 結束遠端", en: " Exit"),
        "proxy.close_stream_a11y": Entry(zhHans: "仅关闭本机投屏窗口", zhHant: "僅關閉本機投屏視窗", en: "Close local viewer window only"),
        "proxy.close_stream_tip": Entry(zhHans: "仅关闭本机投屏窗口（不关闭被控端软件）", zhHant: "僅關閉本機投屏視窗（不關閉被控端軟體）", en: "Close local viewer only (keeps remote app running)"),
        "proxy.exit_remote_tip": Entry(zhHans: "退出整台电脑远程控制（不会关闭被控端任何软件）", zhHant: "結束整台電腦遠端控制（不會關閉被控端任何軟體）", en: "Exit full desktop viewer (keeps remote apps running)"),
        "proxy.hud_waiting": Entry(zhHans: "等待视频流...", zhHant: "等待視訊串流...", en: "Waiting for video stream..."),
        "proxy.hud_no_new_frames": Entry(zhHans: "暂无新帧", zhHant: "暫無新畫格", en: "No new frames"),
        "proxy.hud_waiting_picture": Entry(zhHans: "收帧中，等待画面", zhHant: "收幀中，等待畫面", en: "Receiving frames, waiting for picture"),
        "proxy.hud_decode_short": Entry(zhHans: "解码 %.1f ms", zhHant: "解碼 %.1f ms", en: "Dec %.1f ms"),
        "proxy.toolbar_display": Entry(zhHans: "显示设置", zhHant: "顯示設定", en: "Display settings"),
        "proxy.toolbar_fullscreen": Entry(zhHans: "全屏", zhHant: "全螢幕", en: "Enter full screen"),
        "proxy.toolbar_exit_fullscreen": Entry(zhHans: "退出全屏", zhHant: "離開全螢幕", en: "Exit full screen"),
        "proxy.toolbar_fit": Entry(zhHans: "适应窗口", zhHant: "符合視窗", en: "Fit to window"),
        "proxy.toolbar_pin": Entry(zhHans: "固定工具栏", zhHant: "固定工具列", en: "Pin toolbar"),
        "proxy.toolbar_refresh": Entry(zhHans: "刷新画面", zhHant: "重新整理畫面", en: "Refresh video"),
        "proxy.hud_gap_short": Entry(zhHans: "间隔 %d ms", zhHant: "間隔 %d ms", en: "Gap %d ms"),
        "proxy.hud_fps_active": Entry(zhHans: "收%d/采%d FPS", zhHant: "收%d/擷%d FPS", en: "Rx %d/Cap %d FPS"),
        "proxy.hud_gap_idle": Entry(zhHans: "间隔 -", zhHant: "間隔 -", en: "Gap -"),
        "proxy.hud_gap_active": Entry(zhHans: "最大间隔 %dms", zhHant: "最大間隔 %dms", en: "Max Gap %dms"),
        "proxy.hud_line2": Entry(zhHans: "%@: %d×%d (%.2f×) | 解码 %.2fms", zhHant: "%@: %d×%d (%.2f×) | 解碼 %.2fms", en: "%@: %d×%d (%.2f×) | Dec %.2fms"),
        "proxy.hud_line3": Entry(zhHans: "逻辑: %d×%d pt | 帧: %dKB(%@)", zhHant: "邏輯: %d×%d pt | 幀: %dKB(%@)", en: "Logical: %d×%d pt | Frame: %dKB(%@)"),
        "proxy.drop_default": Entry(zhHans: "松手发送文件到远端窗口", zhHant: "放開即可傳送檔案到遠端視窗", en: "Drop to send file to remote window"),
        "proxy.drop_target_fallback": Entry(zhHans: "远端窗口", zhHant: "遠端視窗", en: "remote window"),
        "proxy.drop_multi": Entry(zhHans: "松手发送 %d 个文件到%@", zhHant: "放開即可傳送 %d 個檔案到%@", en: "Drop to send %d files to %@"),
        "proxy.drop_single": Entry(zhHans: "松手发送文件到%@", zhHant: "放開即可傳送檔案到%@", en: "Drop to send file to %@"),
        "dragout.cancel_a11y": Entry(zhHans: "取消传输", zhHant: "取消傳輸", en: "Cancel transfer"),
        "dragout.receiving_placeholder": Entry(zhHans: "占位接收中", zhHant: "預留接收中", en: "Receiving"),
        "dragout.transferring": Entry(zhHans: "正在传出", zhHant: "正在傳出", en: "Transferring"),
        "dragout.completed": Entry(zhHans: "✓ 传输完成，已就绪 (%@)", zhHant: "✓ 傳輸完成，已就緒 (%@)", en: "✓ Transfer complete (%@)"),
        "dragout.failed": Entry(zhHans: "✕ 文件传输中断，已清理临时占位文件", zhHant: "✕ 檔案傳輸中斷，已清理暫存預留檔", en: "✕ Transfer interrupted; temporary file cleaned up"),
        "dragout.cancelled": Entry(zhHans: "已取消传输", zhHant: "已取消傳輸", en: "Transfer cancelled"),

        // Notifications & Status Logs
        "notif.new_message": Entry(zhHans: "收到新消息", zhHant: "收到新訊息", en: "New message received"),
        "notif.new_message_unread": Entry(zhHans: "收到新消息（当前未读: %@）", zhHant: "收到新訊息（目前未讀: %@）", en: "New message (%@ unread)"),
        "status.ready": Entry(zhHans: "就绪", zhHant: "就緒", en: "Ready"),
        "status.disconnected": Entry(zhHans: "未连接", zhHant: "未連線", en: "Disconnected"),
        "status.connecting_target": Entry(zhHans: "正在发起连接 %@...", zhHant: "正在發起連線 %@...", en: "Connecting to %@..."),
        "status.handshaking": Entry(zhHans: "正在握手...", zhHant: "正在交握...", en: "Handshaking..."),
        "log.host_prefix": Entry(zhHans: "[被控端] %@", zhHant: "[被控端] %@", en: "[Host] %@"),
        "log.clipboard_prefix": Entry(zhHans: "[剪贴板] %@", zhHant: "[剪貼簿] %@", en: "[Clipboard] %@"),
        "log.input_prefix": Entry(zhHans: "[输入] %@", zhHant: "[輸入] %@", en: "[Input] %@"),
        "log.clipboard_syncing_files": Entry(zhHans: "[剪贴板] 正在向已连接设备同步 %d 个文件...", zhHant: "[剪貼簿] 正在向已連線裝置同步 %d 個檔案...", en: "[Clipboard] Syncing %d file(s) to connected devices..."),
        "log.clipboard_synced_files": Entry(zhHans: "已同步对端文件到剪贴板，可直接 ⌘V 粘贴: %@", zhHant: "已同步對端檔案到剪貼簿，可直接 ⌘V 貼上: %@", en: "Synced remote file(s) to clipboard (press ⌘V to paste): %@"),
        "log.clipboard_synced_text": Entry(zhHans: "已同步对端文本剪贴板 (%d 字)", zhHant: "已同步對端文字剪貼簿 (%d 字)", en: "Synced remote clipboard text (%d chars)"),
        "log.clipboard_synced_image": Entry(zhHans: "已同步对端图片剪贴板 (%d KB)", zhHant: "已同步對端圖片剪貼簿 (%d KB)", en: "Synced remote clipboard image (%d KB)"),
        "log.host_dragout_files": Entry(zhHans: "[被控端] 检测到拖出 %d 个文件，正在传给控制端...", zhHant: "[被控端] 偵測到拖出 %d 個檔案，正在傳給控制端...", en: "[Host] Detected %d dragged file(s), sending to controller..."),
        "log.enter_target": Entry(zhHans: "请输入伙伴 9 位设备代码、openuu:// 连接串或 IP/域名", zhHant: "請輸入夥伴 9 位裝置代碼、openuu:// 連線串或 IP/網域", en: "Please enter a 9-digit device code, openuu:// link, or IP/host"),
        "log.disconnected_all": Entry(zhHans: "已断开所有远程控制连接", zhHant: "已中斷所有遠端控制連線", en: "Disconnected all remote sessions"),
        "log.deleted_device": Entry(zhHans: "已从设备列表删除: %@", zhHant: "已從裝置清單刪除: %@", en: "Removed device: %@"),
        "log.wan_saved_restart": Entry(
            zhHans: "[网络] 已保存跨网配置（重启被控服务后将向新服务器注册本机设备码）",
            zhHant: "[網路] 已儲存跨網設定（重啟被控服務後將向新伺服器註冊本機裝置碼）",
            en: "[Network] WAN settings saved (restart Host Mode to register on new server)"
        ),
        "log.wan_saved": Entry(zhHans: "[网络] 已保存跨网打洞与中继配置", zhHant: "[網路] 已儲存跨網打洞與中繼設定", en: "[Network] WAN traversal & relay settings saved"),
        "log.copied_code": Entry(zhHans: "已复制本机设备代码: %@", zhHant: "已複製本機裝置代碼: %@", en: "Copied device code: %@"),
        "invite.template": Entry(
            zhHans: "【OpenUU 远程协助】\n设备代码：%@\n访问密码：%@",
            zhHant: "【OpenUU 遠端協助】\n裝置代碼：%@\n存取密碼：%@",
            en: "[OpenUU Remote Access]\nDevice Code: %@\nAccess Password: %@"
        ),
        "log.copied_invite": Entry(zhHans: "已复制本机设备代码与访问密码，可直接发送给伙伴", zhHant: "已複製本機裝置代碼與存取密碼，可直接傳送給夥伴", en: "Copied device code & password to clipboard"),
        "log.ticket_need_host": Entry(zhHans: "请先开启「允许控制本机」并等待 2 秒生成跨网连接串", zhHant: "請先開啟「允許控制本機」並等待 2 秒產生跨網連線串", en: "Start Host Mode and wait 2 seconds to generate a direct link"),
        "log.copied_ticket": Entry(zhHans: "已复制 openuu:// 免寻址跨网连接串", zhHant: "已複製 openuu:// 免尋址跨網連線串", en: "Copied openuu:// direct link"),
        "log.host_cancelled": Entry(zhHans: "[被控端] 已取消开启本机被控", zhHant: "[被控端] 已取消開啟本機被控", en: "[Host] Cancelled starting Host Mode"),
        "log.host_need_perms": Entry(zhHans: "[被控端] %@，请先在系统设置中开启权限", zhHant: "[被控端] %@，請先在系統設定中開啟權限", en: "[Host] %@ — please enable in System Settings"),
        "log.host_auto_started": Entry(zhHans: "[被控端] 权限已就绪，已自动开启本机被控服务", zhHant: "[被控端] 權限已就緒，已自動開啟本機被控服務", en: "[Host] Permissions granted; Host Mode started automatically"),
        "log.host_start_failed": Entry(zhHans: "启动本机被控服务失败", zhHant: "啟動本機被控服務失敗", en: "Failed to start Host Mode"),
        "log.host_stopped": Entry(zhHans: "[被控端] 已停止本机被控监听", zhHant: "[被控端] 已停止本機被控監聽", en: "[Host] Stopped Host Mode"),
        "log.host_streams_stopped": Entry(zhHans: "[被控端] 已停止所有正在共享的画面", zhHant: "[被控端] 已停止所有正在共享的畫面", en: "[Host] Stopped all shared streams"),
        "log.revoked_trust": Entry(zhHans: "已撤销信任授权: %@", zhHant: "已撤銷信任授權: %@", en: "Revoked trust for: %@"),
        "log.virtual_display_on": Entry(zhHans: "[被控端] 已启用虚拟副屏隔离模式", zhHant: "[被控端] 已啟用虛擬副螢幕隔離模式", en: "[Host] Virtual Display Isolation enabled"),
        "log.virtual_display_fallback": Entry(zhHans: "[被控端] 无法启用所选虚拟副屏，已回退主屏模式", zhHant: "[被控端] 無法啟用所選虛擬副螢幕，已退回主螢幕模式", en: "[Host] Could not enable the selected virtual display. Using the main display."),
        "log.main_display_restored": Entry(zhHans: "[被控端] 已切换为主屏模式，窗口已归位", zhHant: "[被控端] 已切換為主螢幕模式，視窗已歸位", en: "[Host] Switched to Main Display mode; windows restored"),
        "log.virtual_display_destroyed": Entry(zhHans: "[被控端] 已销毁虚拟副屏并将所有共享窗口移回主屏", zhHant: "[被控端] 已銷毀虛擬副螢幕並將所有共享視窗移回主螢幕", en: "[Host] Destroyed virtual display and returned all windows to main screen"),
        "log.host_pasted_dropped": Entry(zhHans: "[被控端] 已接收并粘贴 %d 个拖入文件", zhHant: "[被控端] 已接收並貼上 %d 個拖入檔案", en: "[Host] Received and pasted %d dropped file(s)"),
        "log.host_list_apps_failed": Entry(zhHans: "[被控端] 获取应用列表失败（请检查屏幕录制权限）: %@", zhHant: "[被控端] 取得應用程式清單失敗（請檢查螢幕錄製權限）: %@", en: "[Host] Failed to list apps (check Screen Recording permission): %@"),
        "log.copied_diag": Entry(zhHans: "[日志] 已复制诊断日志到剪贴板", zhHant: "[日誌] 已複製診斷日誌到剪貼簿", en: "[Logs] Copied diagnostic logs to clipboard"),
        "log.cleared_diag": Entry(zhHans: "[日志] 已清空诊断日志", zhHant: "[日誌] 已清空診斷日誌", en: "[Logs] Cleared diagnostic logs"),
        "log.selfhost_copied_open": Entry(zhHans: "[自建机房] 已复制 AI 部署提示词并打开 GitHub 仓库页面", zhHant: "[自建節點] 已複製 AI 部署提示詞並開啟 GitHub 倉庫頁面", en: "[Self-Host] Copied AI deploy prompt and opened GitHub"),
        "log.selfhost_copied_only": Entry(zhHans: "[自建机房] 已复制 AI 部署提示词，可直接发送给 AI 助手自动部署", zhHant: "[自建節點] 已複製 AI 部署提示詞，可直接傳送給 AI 助手自動部署", en: "[Self-Host] Copied AI deploy prompt to clipboard"),
        "log.session_disconnected": Entry(zhHans: "[%@] 已断开远程连接", zhHant: "[%@] 已中斷遠端連線", en: "[%@] Disconnected"),
        "log.session_opening_app": Entry(zhHans: "[%@] 正在打开远程应用: %@...", zhHant: "[%@] 正在開啟遠端應用程式: %@...", en: "[%@] Opening remote app: %@..."),
        "log.upd_skipped": Entry(zhHans: "[更新] 已忽略版本 v%@", zhHant: "[更新] 已略過版本 v%@", en: "[Update] Skipped version v%@"),
        "log.upd_found": Entry(zhHans: "[更新] 发现新版本 %@", zhHant: "[更新] 發現新版本 %@", en: "[Update] Found new version %@"),
        "log.upd_failed": Entry(zhHans: "[更新] 检查更新失败: %@", zhHant: "[更新] 檢查更新失敗: %@", en: "[Update] Check failed: %@"),
        "log.upd_downloading": Entry(zhHans: "[更新] 开始下载更新包: %@", zhHant: "[更新] 開始下載更新檔: %@", en: "[Update] Downloading package: %@"),
        "log.upd_auto_err": Entry(zhHans: "[更新] 自动更新异常: %@", zhHant: "[更新] 自動更新異常: %@", en: "[Update] Auto-update error: %@"),
        "log.upd_verified_installing": Entry(zhHans: "[更新] 校验通过，正在写入 %@ 并自动重启...", zhHant: "[更新] 驗證通過，正在寫入 %@ 並自動重啟...", en: "[Update] Verified; installing %@ and relaunching..."),
        "log.host_no_main_display": Entry(zhHans: "未找到可共享的主显示器", zhHant: "未找到可共享的主顯示器", en: "No shareable main display found"),
        "log.host_desktop_started": Entry(zhHans: "开始传输整台电脑桌面 (%d×%d)", zhHant: "開始傳輸整台電腦桌面 (%d×%d)", en: "Streaming full desktop (%d×%d)"),
        "log.host_desktop_failed": Entry(zhHans: "启动整屏桌面传输失败: %@", zhHant: "啟動全螢幕桌面傳輸失敗: %@", en: "Failed to start full desktop stream: %@"),
        "log.host_desktop_stopped": Entry(zhHans: "已停止整台电脑桌面传输", zhHant: "已停止整台電腦桌面傳輸", en: "Stopped full desktop stream"),
        "log.host_window_started": Entry(zhHans: "开始传输窗口: %@ - %@", zhHant: "開始傳輸視窗: %@ - %@", en: "Streaming window: %@ - %@"),
        "log.proxy_skip_large_file": Entry(zhHans: "跳过超大文件 (>512MB): %@", zhHant: "略過超大檔案 (>512MB): %@", en: "Skipped oversized file (>512MB): %@"),
        "log.proxy_sending_files": Entry(zhHans: "正在发送 %d 个文件到远端窗口...", zhHant: "正在傳送 %d 個檔案到遠端視窗...", en: "Sending %d file(s) to remote window..."),
        "log.proxy_dragout_ready": Entry(zhHans: "已接管拖出 %d 个文件，可松手放到本机桌面/访达", zhHant: "已接管拖出 %d 個檔案，可放開至本機桌面/Finder", en: "Captured %d dragged file(s) — drop onto Desktop or Finder"),
        "log.input_pasted_files": Entry(zhHans: "已粘贴拖入文件: %@", zhHant: "已貼上拖入檔案: %@", en: "Pasted dropped file(s): %@"),
        "log.input_no_ax": Entry(zhHans: "拦截：未授予辅助功能权限，无法执行远程点击/输入", zhHant: "攔截：未授予輔助使用權限，無法執行遠端點擊/輸入", en: "Blocked: Accessibility permission required for remote input"),
        "log.input_window_missing": Entry(zhHans: "收到远程输入，但目标窗口不存在 (win=%u)", zhHant: "收到遠端輸入，但目標視窗不存在 (win=%u)", en: "Received remote input, but target window not found (win=%u)"),
        "log.input_injected_text": Entry(zhHans: "注入文本: %@", zhHant: "注入文字: %@", en: "Injected text: %@"),
        "log.input_closed_preview_esc": Entry(zhHans: "已通过 Esc 原生关闭微信预览窗口 win=%u", zhHant: "已透過 Esc 原生關閉微信預覽視窗 win=%u", en: "Closed WeChat preview via Esc (win=%u)"),
        "log.input_closed_win": Entry(zhHans: "已精准关闭远端窗口 win=%u", zhHant: "已精準關閉遠端視窗 win=%u", en: "Closed remote window (win=%u)"),
        "log.input_closed_cmdw": Entry(zhHans: "已通过 ⌘W 关闭远端焦点窗口 win=%u", zhHant: "已透過 ⌘W 關閉遠端焦點視窗 win=%u", en: "Closed focused remote window via ⌘W (win=%u)"),
        "log.input_closed_preview_safe": Entry(zhHans: "已通过 Esc 安全关闭远端预览窗口 win=%u", zhHant: "已透過 Esc 安全關閉遠端預覽視窗 win=%u", en: "Closed remote preview via Esc (win=%u)"),
        "log.input_injected_click": Entry(zhHans: "注入点击 (%.0f, %.0f) win=%u", zhHant: "注入點擊 (%.0f, %.0f) win=%u", en: "Injected click (%.0f, %.0f) win=%u"),
        "log.proxy_sent_click": Entry(zhHans: "发送点击 (%.0f, %.0f) win=%u", zhHant: "傳送點擊 (%.0f, %.0f) win=%u", en: "Sent click (%.0f, %.0f) win=%u"),
        "power.assertion_reason": Entry(zhHans: "OpenUU Host 正在共享远程窗口", zhHant: "OpenUU Host 正在共享遠端視窗", en: "OpenUU Host is sharing remote windows"),
    ]
}
