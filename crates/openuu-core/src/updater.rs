use std::cmp::Ordering;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::error::{OpenUUError, Result};

pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const GITHUB_LATEST_RELEASE_API: &str =
    "https://api.github.com/repos/x6nux-oss/OpenUU/releases/latest";
pub const GITHUB_RELEASES_LIST_API: &str =
    "https://api.github.com/repos/x6nux-oss/OpenUU/releases?per_page=30";
pub const GITHUB_RELEASES_PAGE: &str = "https://github.com/x6nux-oss/OpenUU/releases/latest";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpdateChannel {
    #[default]
    Stable,
    Beta,
    Dev,
}

impl UpdateChannel {
    pub fn from_str_lossy(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "beta" | "prerelease" | "pre" | "exp" | "experimental" => Self::Beta,
            "dev" => Self::Dev,
            _ => Self::Stable,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Beta => "beta",
            Self::Dev => "dev",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpdateCheckResult {
    pub ok: bool,
    pub has_update: bool,
    pub channel: String,
    pub is_prerelease: bool,
    pub current_version: String,
    pub latest_version: String,
    pub tag_name: String,
    pub release_title: String,
    pub release_notes: String,
    pub published_at: String,
    pub html_url: String,
    pub asset_name: String,
    pub download_url: String,
    pub asset_size_bytes: u64,
    pub asset_sha256: String,
    pub error: String,
}

#[derive(Debug, Clone, Deserialize)]
struct GithubReleasePayload {
    #[serde(default)]
    tag_name: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    body: String,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    published_at: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    assets: Vec<GithubReleaseAsset>,
}

#[derive(Debug, Clone, Deserialize)]
struct GithubReleaseAsset {
    #[serde(default)]
    name: String,
    #[serde(default)]
    size: u64,
    #[serde(default)]
    browser_download_url: String,
    #[serde(default)]
    digest: Option<String>,
}

/// Parses `"v0.7.0"`, `"0.8.0-exp.1"`, or `"0.7.1"` into `(major, minor, patch)`.
pub fn parse_semver(raw: &str) -> Option<(u32, u32, u32)> {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    let core = trimmed.split(['-', '+']).next()?.trim();
    let mut parts = core.split('.');
    let major: u32 = parts.next()?.parse().ok()?;
    let minor: u32 = parts.next().unwrap_or("0").parse().ok()?;
    let patch: u32 = parts.next().unwrap_or("0").parse().ok()?;
    Some((major, minor, patch))
}

fn parse_semver_full(raw: &str) -> Option<((u32, u32, u32), Vec<String>)> {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    let no_build = trimmed.split('+').next()?.trim();
    let (core, pre) = match no_build.split_once('-') {
        Some((c, p)) => (
            c.trim(),
            p.trim()
                .split('.')
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string())
                .collect::<Vec<_>>(),
        ),
        None => (no_build, Vec::new()),
    };
    let mut parts = core.split('.');
    let major: u32 = parts.next()?.parse().ok()?;
    let minor: u32 = parts.next().unwrap_or("0").parse().ok()?;
    let patch: u32 = parts.next().unwrap_or("0").parse().ok()?;
    Some(((major, minor, patch), pre))
}

/// SemVer 2.0.0 precedence comparison (including prerelease identifiers such as `-exp.1`, `-beta.2`).
pub fn compare_semver(a: &str, b: &str) -> Option<Ordering> {
    let (ac, ap) = parse_semver_full(a)?;
    let (bc, bp) = parse_semver_full(b)?;
    match ac.cmp(&bc) {
        Ordering::Equal => {}
        ord => return Some(ord),
    }
    match (ap.is_empty(), bp.is_empty()) {
        (true, true) => return Some(Ordering::Equal),
        (true, false) => return Some(Ordering::Greater),
        (false, true) => return Some(Ordering::Less),
        (false, false) => {}
    }
    let max_len = ap.len().max(bp.len());
    for i in 0..max_len {
        match (ap.get(i), bp.get(i)) {
            (None, Some(_)) => return Some(Ordering::Less),
            (Some(_), None) => return Some(Ordering::Greater),
            (Some(ai), Some(bi)) if ai != bi => {
                let ord = match (ai.parse::<u64>(), bi.parse::<u64>()) {
                    (Ok(an), Ok(bn)) => an.cmp(&bn),
                    (Ok(_), Err(_)) => Ordering::Less,
                    (Err(_), Ok(_)) => Ordering::Greater,
                    (Err(_), Err(_)) => ai.cmp(bi),
                };
                return Some(ord);
            }
            _ => {}
        }
    }
    Some(Ordering::Equal)
}

pub fn normalize_version_str(raw: &str) -> String {
    if let Some(((maj, min, pat), pre)) = parse_semver_full(raw) {
        if pre.is_empty() {
            format!("{maj}.{min}.{pat}")
        } else {
            format!("{maj}.{min}.{pat}-{}", pre.join("."))
        }
    } else {
        raw.trim().trim_start_matches(['v', 'V']).to_string()
    }
}

/// Returns `true` strictly when `latest` > `current` according to SemVer 2.0.0 precedence.
pub fn is_newer_version(current: &str, latest: &str) -> bool {
    compare_semver(latest, current) == Some(Ordering::Greater)
}

fn select_platform_asset<'a>(
    assets: &'a [GithubReleaseAsset],
    platform: &str,
    arch: &str,
) -> Option<&'a GithubReleaseAsset> {
    let plat = platform.trim().to_ascii_lowercase();
    let arch_lc = arch.trim().to_ascii_lowercase();
    let is_arm = arch_lc.contains("arm") || arch_lc.contains("aarch64");
    let is_x86 = arch_lc.contains("x86") || arch_lc.contains("amd64") || arch_lc.contains("x64");

    let valid: Vec<&GithubReleaseAsset> = assets
        .iter()
        .filter(|a| !a.name.is_empty() && !a.browser_download_url.is_empty())
        .collect();

    match plat.as_str() {
        "macos" | "darwin" => valid
            .iter()
            .copied()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.ends_with(".dmg")
                    && ((is_arm && (n.contains("arm64") || n.contains("aarch64")))
                        || (is_x86 && (n.contains("x64") || n.contains("x86_64"))))
            })
            .or_else(|| {
                valid
                    .iter()
                    .copied()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".dmg"))
            }),
        "windows" | "win32" | "win" => valid
            .iter()
            .copied()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.contains("windows") && (n.ends_with(".zip") || n.ends_with(".exe"))
            })
            .or_else(|| {
                valid.iter().copied().find(|a| {
                    let n = a.name.to_ascii_lowercase();
                    n.ends_with("-x64.zip") || n.ends_with(".msi")
                })
            }),
        "android" => valid
            .iter()
            .copied()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.ends_with(".apk")
                    && ((is_arm && n.contains("arm64")) || (is_x86 && n.contains("x86_64")))
            })
            .or_else(|| {
                valid
                    .iter()
                    .copied()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".apk"))
            }),
        "ios" | "ipados" => valid
            .iter()
            .copied()
            .find(|a| a.name.to_ascii_lowercase().ends_with(".ipa")),
        _ => None,
    }
}

fn select_best_release_for_channel(
    releases: Vec<GithubReleasePayload>,
    channel: UpdateChannel,
) -> Option<GithubReleasePayload> {
    let mut best: Option<GithubReleasePayload> = None;
    for item in releases {
        if item.draft || item.tag_name.trim().is_empty() {
            continue;
        }
        let tag = item.tag_name.trim().trim_start_matches(['v', 'V']);
        match channel {
            UpdateChannel::Stable | UpdateChannel::Beta if tag.starts_with("dev-") => continue,
            UpdateChannel::Dev
                if !item.prerelease || !tag.starts_with("dev-") || !is_dev_tag(tag) =>
            {
                continue;
            }
            UpdateChannel::Stable if item.prerelease => continue,
            _ => {}
        }
        let is_better = match &best {
            None => true,
            Some(cur) if channel == UpdateChannel::Dev => {
                item.tag_name.trim() > cur.tag_name.trim()
            }
            Some(cur) => compare_semver(&item.tag_name, &cur.tag_name) == Some(Ordering::Greater),
        };
        if is_better {
            best = Some(item);
        }
    }
    best
}

fn is_dev_tag(raw: &str) -> bool {
    let tag = raw.trim();
    tag.len() == 18 && tag.starts_with("dev-") && tag[4..].bytes().all(|b| b.is_ascii_digit())
}

fn parse_dev_tag(raw: &str) -> Option<&str> {
    let raw = raw.trim();
    raw.match_indices("dev-").find_map(|(start, _)| {
        let candidate = raw.get(start..start + 18)?;
        is_dev_tag(candidate).then_some(candidate)
    })
}

fn parse_release_payload(
    payload: GithubReleasePayload,
    channel: UpdateChannel,
    current_version: &str,
    platform: &str,
    arch: &str,
) -> Result<UpdateCheckResult> {
    if payload.draft || payload.tag_name.trim().is_empty() {
        return Err(OpenUUError::Wan("未获取到有效的发布版本信息".into()));
    }
    let cur_ver = if current_version.trim().is_empty() {
        CORE_VERSION
    } else {
        current_version.trim()
    };
    let cur_norm = if channel == UpdateChannel::Dev {
        cur_ver.to_string()
    } else {
        normalize_version_str(cur_ver)
    };
    let latest_tag = payload.tag_name.trim();
    let latest_norm = if channel == UpdateChannel::Dev {
        latest_tag.to_string()
    } else {
        normalize_version_str(latest_tag)
    };
    let has_update = if channel == UpdateChannel::Dev {
        match (parse_dev_tag(&cur_norm), parse_dev_tag(&payload.tag_name)) {
            (Some(current_tag), Some(latest_tag)) => latest_tag > current_tag,
            (None, Some(_)) => true,
            (_, None) => false,
        }
    } else if parse_dev_tag(cur_ver).is_some() {
        compare_semver(&latest_norm, &cur_norm).is_some_and(|order| order != Ordering::Less)
    } else {
        is_newer_version(&cur_norm, &latest_norm)
    };

    let matched = select_platform_asset(&payload.assets, platform, arch);
    let (asset_name, download_url, asset_size_bytes, asset_sha256) = if let Some(a) = matched {
        let sha = a
            .digest
            .as_deref()
            .unwrap_or("")
            .strip_prefix("sha256:")
            .unwrap_or("")
            .to_ascii_lowercase();
        (a.name.clone(), a.browser_download_url.clone(), a.size, sha)
    } else {
        (String::new(), String::new(), 0, String::new())
    };

    let html_url = if payload.html_url.trim().is_empty() {
        GITHUB_RELEASES_PAGE.to_string()
    } else {
        payload.html_url
    };
    let release_title = if payload.name.trim().is_empty() {
        format!("OpenUU {}", payload.tag_name)
    } else {
        payload.name
    };
    let is_prerelease = payload.prerelease || payload.tag_name.contains('-');

    Ok(UpdateCheckResult {
        ok: true,
        has_update: has_update && matched.is_some(),
        channel: channel.as_str().to_string(),
        is_prerelease,
        current_version: cur_norm,
        latest_version: latest_norm,
        tag_name: payload.tag_name,
        release_title,
        release_notes: payload.body.trim().to_string(),
        published_at: payload.published_at,
        html_url,
        asset_name,
        download_url,
        asset_size_bytes,
        asset_sha256,
        error: String::new(),
    })
}

async fn fetch_release_from_url(
    client: &reqwest::Client,
    url: &str,
) -> Result<GithubReleasePayload> {
    let resp = client
        .get(url)
        .header("Accept", "application/vnd.github+json")
        .header("User-Agent", format!("OpenUU/{CORE_VERSION}"))
        .send()
        .await
        .map_err(|e| OpenUUError::Wan(format!("请求更新接口失败: {e}")))?;

    if !resp.status().is_success() {
        return Err(OpenUUError::Wan(format!(
            "更新接口返回 HTTP {}",
            resp.status()
        )));
    }
    resp.json::<GithubReleasePayload>()
        .await
        .map_err(|e| OpenUUError::Wan(format!("解析版本信息失败: {e}")))
}

async fn fetch_releases_list_from_url(
    client: &reqwest::Client,
    url: &str,
) -> Result<Vec<GithubReleasePayload>> {
    let resp = client
        .get(url)
        .header("Accept", "application/vnd.github+json")
        .header("User-Agent", format!("OpenUU/{CORE_VERSION}"))
        .send()
        .await
        .map_err(|e| OpenUUError::Wan(format!("请求更新列表失败: {e}")))?;

    if !resp.status().is_success() {
        return Err(OpenUUError::Wan(format!(
            "更新接口返回 HTTP {}",
            resp.status()
        )));
    }
    resp.json::<Vec<GithubReleasePayload>>()
        .await
        .map_err(|e| OpenUUError::Wan(format!("解析版本列表失败: {e}")))
}

/// Checks for updates on the default Stable channel.
pub async fn check_latest_release(
    coord_url: &str,
    allow_insecure_tls: bool,
    current_version: &str,
    platform: &str,
    arch: &str,
) -> UpdateCheckResult {
    check_latest_release_for_channel(
        coord_url,
        allow_insecure_tls,
        current_version,
        platform,
        arch,
        UpdateChannel::Stable,
    )
    .await
}

/// Checks for updates on the selected channel directly from the GitHub Releases API.
pub async fn check_latest_release_for_channel(
    _coord_url: &str,
    allow_insecure_tls: bool,
    current_version: &str,
    platform: &str,
    arch: &str,
    channel: UpdateChannel,
) -> UpdateCheckResult {
    let cur_norm = if channel == UpdateChannel::Dev || parse_dev_tag(current_version).is_some() {
        if current_version.trim().is_empty() {
            CORE_VERSION.to_string()
        } else {
            current_version.trim().to_string()
        }
    } else {
        normalize_version_str(if current_version.trim().is_empty() {
            CORE_VERSION
        } else {
            current_version
        })
    };

    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(6))
        .connect_timeout(Duration::from_secs(4))
        .danger_accept_invalid_certs(allow_insecure_tls)
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return UpdateCheckResult::failure(
                &cur_norm,
                channel,
                format!("HTTP 客户端初始化失败: {e}"),
            );
        }
    };

    match channel {
        UpdateChannel::Stable => {
            match fetch_release_from_url(&client, GITHUB_LATEST_RELEASE_API).await {
                Ok(payload) => {
                    match parse_release_payload(payload, channel, &cur_norm, platform, arch) {
                        Ok(res) => res,
                        Err(e) => UpdateCheckResult::failure(&cur_norm, channel, format!("{e}")),
                    }
                }
                Err(e) => UpdateCheckResult::failure(&cur_norm, channel, format!("{e}")),
            }
        }
        UpdateChannel::Beta | UpdateChannel::Dev => {
            match fetch_releases_list_from_url(&client, GITHUB_RELEASES_LIST_API).await {
                Ok(mut list) => {
                    list.retain(|release| {
                        select_platform_asset(&release.assets, platform, arch).is_some()
                    });
                    match select_best_release_for_channel(list, channel) {
                        Some(payload) => {
                            match parse_release_payload(payload, channel, &cur_norm, platform, arch)
                            {
                                Ok(res) => res,
                                Err(e) => {
                                    UpdateCheckResult::failure(&cur_norm, channel, format!("{e}"))
                                }
                            }
                        }
                        None => UpdateCheckResult::failure(
                            &cur_norm,
                            channel,
                            if channel == UpdateChannel::Dev {
                                "未获取到有效的 Dev 发布信息".into()
                            } else {
                                "未获取到有效的测试版发布信息".into()
                            },
                        ),
                    }
                }
                Err(e) => UpdateCheckResult::failure(&cur_norm, channel, format!("{e}")),
            }
        }
    }
}

impl UpdateCheckResult {
    pub fn failure(current_version: &str, channel: UpdateChannel, error: String) -> Self {
        Self {
            ok: false,
            has_update: false,
            channel: channel.as_str().to_string(),
            is_prerelease: false,
            current_version: current_version.to_string(),
            latest_version: String::new(),
            tag_name: String::new(),
            release_title: String::new(),
            release_notes: String::new(),
            published_at: String::new(),
            html_url: GITHUB_RELEASES_PAGE.to_string(),
            asset_name: String::new(),
            download_url: String::new(),
            asset_size_bytes: 0,
            asset_sha256: String::new(),
            error,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_comparison_and_asset_matching() {
        assert_eq!(parse_semver("v0.7.0"), Some((0, 7, 0)));
        assert_eq!(parse_semver("0.7.0-windows"), Some((0, 7, 0)));
        assert!(is_newer_version("0.6.0", "v0.7.0"));
        assert!(is_newer_version("v0.7.0", "0.7.1"));
        assert!(is_newer_version("0.7.9", "1.0.0"));
        assert!(!is_newer_version("0.7.0", "v0.7.0"));
        assert!(!is_newer_version("0.8.0", "v0.7.0"));

        // SemVer 2.0.0 prerelease precedence for Stable vs Beta channels
        assert!(is_newer_version("0.7.16", "v0.8.0-exp.1"));
        assert!(is_newer_version("0.7.21", "v0.8.0-exp.1"));
        assert!(is_newer_version("0.8.0-exp.1", "v0.8.0-exp.2"));
        assert!(is_newer_version("0.8.0-exp.2", "v0.8.0-exp.10"));
        assert!(is_newer_version("0.8.0-exp.2", "v0.8.0"));
        assert!(!is_newer_version("0.8.0", "v0.8.0-exp.1"));
        assert!(!is_newer_version("0.8.0-exp.2", "v0.8.0-exp.1"));
        assert_eq!(
            parse_dev_tag("0.8.3+dev-20261207123045"),
            Some("dev-20261207123045")
        );
        assert_eq!(
            parse_dev_tag("vdev-20261207123045"),
            Some("dev-20261207123045")
        );
        assert_eq!(parse_dev_tag("dev-2026120712304"), None);

        let sample_json = r####"{
            "tag_name": "v0.8.0",
            "name": "OpenUU v0.8.0",
            "body": "### 新增\n- 支持一键无感更新",
            "html_url": "https://github.com/x6nux-oss/OpenUU/releases/tag/v0.8.0",
            "published_at": "2026-11-23T08:00:00Z",
            "draft": false,
            "prerelease": false,
            "assets": [
                {
                    "name": "OpenUU-v0.8.0-macOS-arm64.dmg",
                    "size": 24117248,
                    "browser_download_url": "https://github.com/x6nux-oss/OpenUU/releases/download/v0.8.0/OpenUU-v0.8.0-macOS-arm64.dmg",
                    "digest": "sha256:abcdef0123456789"
                },
                {
                    "name": "OpenUU-v0.8.0-Windows-x64.zip",
                    "size": 68157440,
                    "browser_download_url": "https://github.com/x6nux-oss/OpenUU/releases/download/v0.8.0/OpenUU-v0.8.0-Windows-x64.zip"
                },
                {
                    "name": "OpenUU-v0.8.0-Android-arm64.apk",
                    "size": 19922944,
                    "browser_download_url": "https://github.com/x6nux-oss/OpenUU/releases/download/v0.8.0/OpenUU-v0.8.0-Android-arm64.apk"
                },
                {
                    "name": "OpenUU-v0.8.0-iOS-unsigned.ipa",
                    "size": 14680064,
                    "browser_download_url": "https://github.com/x6nux-oss/OpenUU/releases/download/v0.8.0/OpenUU-v0.8.0-iOS-unsigned.ipa"
                }
            ]
        }"####;

        let payload: GithubReleasePayload = serde_json::from_str(sample_json).unwrap();
        let mac_res = parse_release_payload(
            payload.clone(),
            UpdateChannel::Stable,
            "v0.7.0",
            "macos",
            "aarch64",
        )
        .unwrap();
        assert!(mac_res.has_update);
        assert_eq!(mac_res.latest_version, "0.8.0");
        assert_eq!(mac_res.asset_name, "OpenUU-v0.8.0-macOS-arm64.dmg");
        assert_eq!(mac_res.asset_sha256, "abcdef0123456789");
        assert!(
            parse_release_payload(
                payload.clone(),
                UpdateChannel::Stable,
                "0.8.0+dev-20261207123045",
                "macos",
                "arm64",
            )
            .unwrap()
            .has_update
        );
        assert!(
            !parse_release_payload(
                payload.clone(),
                UpdateChannel::Stable,
                "0.7.0",
                "unknown",
                "arm64",
            )
            .unwrap()
            .has_update
        );

        let win_res = parse_release_payload(
            payload.clone(),
            UpdateChannel::Stable,
            "0.8.0",
            "windows",
            "x86_64",
        )
        .unwrap();
        assert!(!win_res.has_update);
        assert_eq!(win_res.asset_name, "OpenUU-v0.8.0-Windows-x64.zip");

        let and_res = parse_release_payload(
            payload.clone(),
            UpdateChannel::Stable,
            "0.7.0",
            "android",
            "arm64",
        )
        .unwrap();
        assert!(and_res.has_update);
        assert_eq!(and_res.asset_name, "OpenUU-v0.8.0-Android-arm64.apk");

        let ios_res =
            parse_release_payload(payload, UpdateChannel::Stable, "0.7.0", "ios", "arm64").unwrap();
        assert!(ios_res.has_update);
        assert_eq!(ios_res.asset_name, "OpenUU-v0.8.0-iOS-unsigned.ipa");

        // Channel selection across stable + prerelease list
        let mixed: Vec<GithubReleasePayload> = serde_json::from_str(
            r#"[
                {"tag_name": "v0.8.0-exp.1", "draft": false, "prerelease": true, "assets": []},
                {"tag_name": "v0.7.21", "draft": false, "prerelease": false, "assets": []}
            ]"#,
        )
        .unwrap();
        assert_eq!(
            select_best_release_for_channel(mixed.clone(), UpdateChannel::Stable)
                .unwrap()
                .tag_name,
            "v0.7.21"
        );
        assert_eq!(
            select_best_release_for_channel(mixed, UpdateChannel::Beta)
                .unwrap()
                .tag_name,
            "v0.8.0-exp.1"
        );

        let dev_list: Vec<GithubReleasePayload> = serde_json::from_str(
            r#"[
                {"tag_name": "dev-20261207123045", "draft": false, "prerelease": true, "assets": []},
                {"tag_name": "dev-20261207123046", "draft": false, "prerelease": true, "assets": []},
                {"tag_name": "dev-20261207123047", "draft": false, "prerelease": false, "assets": []},
                {"tag_name": "v0.8.3-exp.1", "draft": false, "prerelease": true, "assets": []},
                {"tag_name": "v0.9.0", "draft": false, "prerelease": false, "assets": []}
            ]"#,
        )
        .unwrap();
        assert_eq!(
            select_best_release_for_channel(dev_list.clone(), UpdateChannel::Dev)
                .unwrap()
                .tag_name,
            "dev-20261207123046"
        );
        assert_eq!(
            select_best_release_for_channel(dev_list.clone(), UpdateChannel::Stable)
                .unwrap()
                .tag_name,
            "v0.9.0"
        );
        assert_eq!(
            select_best_release_for_channel(dev_list.clone(), UpdateChannel::Beta)
                .unwrap()
                .tag_name,
            "v0.9.0"
        );

        let dev_payload: GithubReleasePayload = serde_json::from_str(
            r#"{
                "tag_name": "dev-20261207123046",
                "name": "OpenUU Dev 20261207123046",
                "draft": false,
                "prerelease": true,
                "assets": [{
                    "name": "OpenUU-dev-20261207123046-macOS-arm64.dmg",
                    "browser_download_url": "https://example.com/app.dmg"
                }]
            }"#,
        )
        .unwrap();
        assert!(
            parse_release_payload(
                dev_payload.clone(),
                UpdateChannel::Dev,
                "0.8.3+dev-20261207123045",
                "macos",
                "arm64",
            )
            .unwrap()
            .has_update
        );
        assert!(
            !parse_release_payload(
                dev_payload.clone(),
                UpdateChannel::Dev,
                "0.8.3+dev-20261207123046",
                "macos",
                "arm64",
            )
            .unwrap()
            .has_update
        );
        assert!(
            !parse_release_payload(
                dev_payload.clone(),
                UpdateChannel::Dev,
                "0.8.3+dev-20261207123047",
                "macos",
                "arm64",
            )
            .unwrap()
            .has_update
        );
        assert!(
            parse_release_payload(
                dev_payload,
                UpdateChannel::Dev,
                "0.8.3+dev-20261207123044",
                "macos",
                "arm64",
            )
            .unwrap()
            .has_update
        );
    }
}
