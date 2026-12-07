#!/usr/bin/env python3
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parent.parent
SEMVER = re.compile(
    r"v?(?P<version>(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))"
    r"(?P<suffix>-(?P<label>pre|exp)\.(?P<revision>[1-9][0-9]*))?"
)
DEV = re.compile(r"dev-[0-9]{14}")


def release_metadata(tag, base):
    if DEV.fullmatch(tag):
        datetime.datetime.strptime(tag[4:], "%Y%m%d%H%M%S")
        version = base
        channel = "dev"
        build_version = f"{base}+{tag}"
    else:
        match = SEMVER.fullmatch(tag)
        if not match or match["label"] == "exp":
            raise ValueError(f"Unsupported release tag: {tag}")
        version = match["version"]
        channel = "beta" if match["suffix"] else "stable"
        build_version = version + (match["suffix"] or "")
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", version):
        raise ValueError(f"Invalid base version: {version}")
    patch = int(version.rsplit(".", 1)[1])
    if patch and patch % 2 == 0:
        raise ValueError(f"Patch must be zero or odd: {version}")
    return {"tag": tag, "version": version, "build_version": build_version, "channel": channel}


def prepare(tag, sha, output):
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    target = subprocess.check_output(["git", "rev-parse", f"{sha}^{{commit}}"], cwd=ROOT, text=True).strip()
    if target != head:
        raise ValueError("The build checkout does not match the requested commit")
    info = release_metadata(tag, (ROOT / "VERSION").read_text().strip())
    output.mkdir(parents=True, exist_ok=True)
    info["sha"] = head
    (output / "metadata.json").write_text(json.dumps(info) + "\n")
    changelog = (ROOT / "CHANGELOG.md").read_text()
    heading = re.search(rf"^## \[v?{re.escape(tag.removeprefix('v'))}\].*$", changelog, re.MULTILINE)
    if heading:
        section = re.split(r"^## ", changelog[heading.end():], maxsplit=1, flags=re.MULTILINE)[0].strip()
        if "### English" not in section or "### 简体中文" not in section:
            raise ValueError("Release changelog must contain English and 简体中文 sections")
        notes = section
    else:
        commits = subprocess.check_output(["git", "log", "-12", "--format=- %s (%h)", sha], cwd=ROOT, text=True).strip()
        notes = (
            f"### English\n\nAutomated {info['channel']} build from `{sha}`.\n\n"
            f"Base version: `{info['version']}`. Release tag: `{tag}`.\n\n"
            f"#### Recent commits\n\n{commits}\n\n"
            f"### 简体中文\n\n基于提交 `{sha}` 自动构建的 {info['channel']} 版本。\n\n"
            f"基础版本：`{info['version']}`。发布标签：`{tag}`。\n\n"
            f"#### 最近提交\n\n{commits}\n"
        )
    (output / "notes.md").write_text(notes + "\n")
    with open(os.environ.get("GITHUB_OUTPUT", os.devnull), "a") as stream:
        for key in ("tag", "version", "build_version"):
            stream.write(f"{key}={info[key]}\n")


def releases_to_delete(releases, channel):
    candidates = [item for item in releases if not item.get("draft") and item.get("prerelease")]
    if channel == "dev":
        candidates = [item for item in candidates if DEV.fullmatch(item["tag_name"])]
        candidates.sort(key=lambda item: item["tag_name"], reverse=True)
        return candidates[5:]
    if channel != "beta":
        return []
    candidates = [
        item for item in candidates
        if (match := SEMVER.fullmatch(item["tag_name"])) and match["suffix"]
    ]
    candidates.sort(key=lambda item: version_key(item["tag_name"]), reverse=True)
    return candidates[10:]


def commits_to_build(event):
    if event.get("deleted"):
        return []
    commits = event.get("commits", [])
    return [commit["id"] for commit in commits] or [event["after"]]


def dev_builds(commits, started_at, tags):
    occupied = set(tag for tag in tags if DEV.fullmatch(tag))
    timestamp = datetime.datetime.fromisoformat(started_at).astimezone(datetime.timezone.utc)
    builds = []
    for sha in commits:
        tag = f"dev-{timestamp:%Y%m%d%H%M%S}"
        while tag in occupied:
            timestamp += datetime.timedelta(seconds=1)
            tag = f"dev-{timestamp:%Y%m%d%H%M%S}"
        builds.append({"sha": sha, "tag": tag})
        timestamp += datetime.timedelta(seconds=1)
    return builds


def plan(output):
    if not output.is_file():
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        if os.environ["GITHUB_REF_TYPE"] == "tag":
            builds = [{"sha": event["after"], "tag": os.environ["GITHUB_REF_NAME"]}]
        else:
            started_at = subprocess.check_output([
                "gh", "api", f"repos/{{owner}}/{{repo}}/actions/runs/{os.environ['GITHUB_RUN_ID']}", "--jq", ".run_started_at"
            ], text=True).strip()
            refs = subprocess.check_output(["git", "ls-remote", "--tags", "--refs", "origin", "dev-*"], text=True)
            tags = [line.rsplit("/", 1)[-1] for line in refs.splitlines()]
            tags.extend(item["tag_name"] for item in repository_releases())
            builds = dev_builds(commits_to_build(event), started_at, tags)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(builds, separators=(",", ":")))
    with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
        print(f"matrix={output.read_text().strip()}", file=stream)


def version_key(tag):
    match = SEMVER.fullmatch(tag)
    return (
        *map(int, match["version"].split(".")),
        match["suffix"] is None,
        match["label"] or "",
        int(match["revision"] or 0),
    )


def repository_releases():
    pages = json.loads(subprocess.check_output([
        "gh", "api", "--paginate", "--slurp", "repos/{owner}/{repo}/releases?per_page=100"
    ], text=True))
    return [item for page in pages for item in page]


def publish(metadata, assets):
    info = json.loads((metadata / "metadata.json").read_text())
    tag = info["tag"]
    channel = info["channel"]
    if release_metadata(tag, info["version"])["channel"] != channel:
        raise ValueError("Release metadata channel does not match tag")
    files = [assets / f"OpenUU-{tag}-{suffix}" for suffix in ("macOS-arm64.dmg", "Windows-x64.zip")]
    installer = assets / f"OpenUU-{tag}-Windows-x64-Setup.exe"
    if installer.is_file():
        files.append(installer)
    checksums = assets / "SHA256SUMS.txt"
    with checksums.open("w") as manifest:
        for path in files:
            with path.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
            manifest.write(f"{digest}  {path.name}\n")
    files.append(checksums)

    releases = repository_releases()
    existing = next((item for item in releases if item["tag_name"] == tag), None)
    ref = subprocess.run(["gh", "api", f"repos/{{owner}}/{{repo}}/commits/{tag}", "--jq", ".sha"],
                         capture_output=True, text=True)
    if ref.returncode == 0 and ref.stdout.strip() != info["sha"]:
        raise ValueError(f"Tag {tag} points to a different commit")
    missing_ref = "HTTP 422" in ref.stderr or "HTTP 404" in ref.stderr
    if ref.returncode != 0 and (channel != "dev" or not missing_ref):
        raise ValueError(ref.stderr.strip())

    labels = {"stable": ("Stable", "稳定版"), "beta": ("Beta", "测试版"), "dev": ("Dev", "开发版")}
    english, chinese = labels[channel]
    latest = channel == "stable" and not any(
        not item["prerelease"] and not item["draft"] and SEMVER.fullmatch(item["tag_name"])
        and version_key(item["tag_name"]) > version_key(tag) for item in releases
    )
    options = ["--title", f"OpenUU {tag} — {english} / {chinese}", "--notes-file", str(metadata / "notes.md"),
               "--latest" if latest else "--latest=false"]
    if channel != "stable":
        options.append("--prerelease")
    if not existing:
        command = ["gh", "release", "create", tag, *map(str, files), "--target", info["sha"], *options]
        if ref.returncode == 0:
            command.append("--verify-tag")
        subprocess.run(command, check=True)
    elif existing["draft"]:
        if ref.returncode != 0 and existing["target_commitish"] != info["sha"]:
            raise ValueError(f"Draft {tag} does not belong to this build")
        subprocess.run(["gh", "release", "upload", tag, *map(str, files), "--clobber"], check=True)
        subprocess.run(["gh", "release", "edit", tag, "--draft=false", *options], check=True)

    result = json.loads(subprocess.check_output([
        "gh", "release", "view", tag, "--json", "assets,isDraft,isPrerelease"
    ], text=True))
    if (result["isDraft"] or result["isPrerelease"] != (channel != "stable")
            or not {path.name for path in files}.issubset({item["name"] for item in result["assets"]})):
        raise ValueError("Published assets could not be verified; skipping cleanup")
    if channel != "stable":
        for item in releases_to_delete(repository_releases(), channel):
            subprocess.run(["gh", "release", "delete", item["tag_name"], "--yes", "--cleanup-tag"], check=True)


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    planning = commands.add_parser("plan")
    planning.add_argument("--output", type=Path, required=True)
    prep = commands.add_parser("prepare")
    prep.add_argument("--tag", required=True)
    prep.add_argument("--sha", required=True)
    prep.add_argument("--output", type=Path, required=True)
    pub = commands.add_parser("publish")
    pub.add_argument("--metadata", type=Path, required=True)
    pub.add_argument("--assets", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "plan":
        plan(args.output)
    elif args.command == "prepare":
        prepare(args.tag, args.sha, args.output)
    else:
        publish(args.metadata, args.assets)


if __name__ == "__main__":
    main()
