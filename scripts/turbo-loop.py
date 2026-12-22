#!/usr/bin/env python3
"""Observe a pinned multi-change release, or replay a saved observation."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote


VERSION = 1
PROOF_GAPS = (
    "independent_review", "integrated_uat", "production_readiness",
    "benchmarks", "release_authorization",
)


def fields(value, label):
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be an object")
    return value


def string(value, label):
    if not isinstance(value, str) or not value.strip() or not value.isprintable():
        raise ValueError(f"{label} must be a printable, nonempty string")
    return value


def optional_string(value, label):
    return None if value is None else string(value, label)


def flag(value, label):
    if type(value) is not bool:
        raise ValueError(f"{label} must be a boolean")
    return value


def schema(value, label):
    value = fields(value, label)
    if type(value.get("schema_version")) is not int or value["schema_version"] != VERSION:
        raise ValueError(f"unsupported {label} schema_version")
    return value


def digest(value, label):
    value = string(value, label)
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", value):
        raise ValueError(f"{label} must be a lowercase sha256 digest")
    return value


def parse_manifest(raw):
    raw = schema(raw, "manifest")
    repo = fields(raw.get("repository"), "repository")
    candidate = fields(raw.get("candidate"), "candidate")
    changes = fields(raw.get("required_changes"), "required_changes")
    assets = fields(raw.get("required_assets"), "required_assets")
    if not changes or not assets:
        raise ValueError("required_changes and required_assets must be nonempty")
    return {
        "schema_version": VERSION,
        "run_id": string(raw.get("run_id"), "run_id"),
        "repository": {
            "id": string(repo.get("id"), "repository.id"),
            "location": string(repo.get("location"), "repository.location"),
        },
        "candidate": {
            "revision": string(candidate.get("revision"), "candidate.revision"),
            "version": string(candidate.get("version"), "candidate.version"),
        },
        "required_changes": {
            string(item, "work item"): string(change, "change ID")
            for item, change in changes.items()
        },
        "required_assets": {
            string(name, "asset name"): digest(value, "asset digest")
            for name, value in assets.items()
        },
    }


def read_json(path):
    def unique_fields(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate JSON field")
            result[key] = value
        return result

    return json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=unique_fields)


def parse_observation(raw):
    raw = schema(raw, "observation")
    observed_at = string(raw.get("observed_at"), "observed_at")
    try:
        stamp = datetime.fromisoformat(observed_at.removesuffix("Z") + (
            "+00:00" if observed_at.endswith("Z") else ""
        ))
    except ValueError:
        raise ValueError("observed_at must be an ISO 8601 timestamp") from None
    if stamp.utcoffset() is None:
        raise ValueError("observed_at needs a timezone")
    changes = {}
    for key, value in fields(raw.get("changes"), "changes").items():
        value = fields(value, "change observation")
        state = value.get("state")
        if state not in ("merged", "open", "closed"):
            raise ValueError("unknown change state")
        included = value.get("included")
        if included is not None:
            flag(included, "change.included")
        merge_revision = optional_string(value.get("merge_revision"), "merge revision")
        if state != "merged" and (merge_revision is not None or included is not None):
            raise ValueError("unmerged change cannot have merge evidence")
        if included is not None and merge_revision is None:
            raise ValueError("inclusion requires a merge revision")
        changes[string(key, "change key")] = {
            "state": state,
            "head_revision": string(value.get("head_revision"), "head revision"),
            "merge_revision": merge_revision,
            "included": included,
        }

    release = raw.get("release")
    if release is not None:
        release = fields(release, "release")
        assets = {}
        for name, value in fields(release.get("assets"), "assets").items():
            value = fields(value, "asset observation")
            asset_digest = value.get("digest")
            assets[string(name, "asset name")] = {
                "uploaded": flag(value.get("uploaded"), "asset.uploaded"),
                "digest": None if asset_digest is None else digest(asset_digest, "asset digest"),
            }
        release = {
            "id": string(release.get("id"), "release ID"),
            "version": string(release.get("version"), "release version"),
            "published": flag(release.get("published"), "release.published"),
            "assets": assets,
        }
    return {
        "schema_version": VERSION,
        "origin": string(raw.get("origin"), "observation origin"),
        "observed_at": observed_at,
        "repository_id": string(raw.get("repository_id"), "observed repository ID"),
        "candidate_revision": string(raw.get("candidate_revision"), "observed candidate revision"),
        "tag_revision": optional_string(raw.get("tag_revision"), "tag revision"),
        "changes": changes,
        "release": release,
    }


def change_result(change):
    if change is None:
        return "not_observed"
    if change["state"] != "merged":
        return change["state"]
    return {True: "included", False: "outside_candidate", None: "inclusion_unknown"}[
        change["included"]
    ]


def asset_result(asset, expected):
    if asset is None or not asset["uploaded"]:
        return "missing"
    if asset["digest"] is None:
        return "digest_unknown"
    return "match" if asset["digest"] == expected else "digest_mismatch"


def project(manifest, observation):
    """Derive a read-only result without depending on a provider or clock."""
    if observation["repository_id"] != manifest["repository"]["id"]:
        raise ValueError("observation is for a different repository")
    candidate = manifest["candidate"]
    if observation["candidate_revision"] != candidate["revision"]:
        raise ValueError("observation is for a different candidate")
    changes = {
        item: {"change_id": change_id, "state": change_result(observation["changes"].get(change_id))}
        for item, change_id in manifest["required_changes"].items()
    }
    release = observation["release"]
    is_requested_release = release is not None and release["version"] == candidate["version"]
    release_assets = release["assets"] if is_requested_release else {}
    assets = {
        name: asset_result(release_assets.get(name), expected)
        for name, expected in manifest["required_assets"].items()
    }
    tag_revision = observation["tag_revision"]
    tag = "not_observed" if tag_revision is None else (
        "match" if tag_revision == candidate["revision"] else "revision_mismatch"
    )
    publication = "not_observed"
    if release is not None:
        if is_requested_release:
            publication = "published" if release["published"] else "unpublished"
        else:
            publication = "version_mismatch"
    return {
        "changes": changes,
        "tag": tag,
        "publication": publication,
        "assets": assets,
        "observations_match": (
            all(change["state"] == "included" for change in changes.values())
            and tag == "match" and publication == "published"
            and all(result == "match" for result in assets.values())
        ),
        "proof": dict.fromkeys(PROOF_GAPS, "not_evaluated"),
    }


class GitHubNotFound(ValueError):
    """A resource was not exposed to this GitHub read."""


def github_get(path):
    try:
        result = subprocess.run(
            ["gh", "api", "--hostname", "github.com", "--method", "GET", "--include", path],
            capture_output=True, text=True, timeout=30, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError(f"GitHub read unavailable for {path}") from None
    headers, separator, body = result.stdout.partition("\n\n")
    status = headers.split("\n", 1)[0]
    if re.match(r"^HTTP/\S+ 404(?: |$)", status):
        raise GitHubNotFound(f"GitHub did not expose {path}")
    if result.returncode or not separator:
        raise ValueError(f"GitHub read failed for {path}")
    return json.loads(body)


def github_optional(get, path):
    try:
        return get(path)
    except GitHubNotFound:
        return None


def github_sha(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{40}", value):
        raise ValueError("invalid GitHub commit or tag object SHA")
    return value


def github_tag(get, repo_path, version):
    ref = github_optional(get, f"{repo_path}/git/ref/tags/{quote(version, safe='')}")
    if ref is None:
        return None
    if ref.get("ref") != f"refs/tags/{version}":
        raise ValueError("GitHub returned a different ref")
    obj = fields(ref.get("object"), "GitHub tag ref")
    seen = set()
    while obj.get("type") == "tag":
        sha = github_sha(obj.get("sha"))
        if sha in seen or len(seen) == 8:
            raise ValueError("GitHub tag chain is cyclic or too deep")
        seen.add(sha)
        tag = get(f"{repo_path}/git/tags/{sha}")
        if tag.get("sha") != sha:
            raise ValueError("GitHub returned a different tag object")
        obj = fields(tag.get("object"), "GitHub tag target")
    if obj.get("type") != "commit":
        raise ValueError("GitHub tag did not resolve to a commit")
    return github_sha(obj.get("sha"))


def github_change(get, repo_path, repo_id, change_id, candidate):
    pr = github_optional(get, f"{repo_path}/pulls/{change_id}")
    if pr is None:
        return None
    if (
        str(pr.get("number")) != change_id
        or str(pr["base"]["repo"]["id"]) != repo_id
    ):
        raise ValueError("GitHub returned a different PR or base repository")
    merged = flag(pr.get("merged"), "GitHub PR merged")
    merge = None
    included = None
    if merged:
        merge = github_sha(pr.get("merge_commit_sha"))
        if merge == candidate:
            included = True
        else:
            comparison = get(f"{repo_path}/compare/{merge}...{candidate}")
            status = comparison.get("status")
            if status == "ahead":
                if (
                    comparison["merge_base_commit"]["sha"] != merge
                    or comparison["base_commit"]["sha"] != merge
                    or comparison.get("behind_by") != 0
                ):
                    raise ValueError("GitHub comparison contradicts its ahead status")
                included = True
            elif status in ("behind", "diverged"):
                included = False
            else:
                raise ValueError("GitHub comparison returned an unexpected status")
    return {
        "state": "merged" if merged else pr.get("state"),
        "head_revision": github_sha(pr["head"].get("sha")),
        "merge_revision": merge,
        "included": included,
    }


def github_release(get, repo_path, version):
    release = github_optional(get, f"{repo_path}/releases/tags/{quote(version, safe='')}")
    if release is None:
        return None
    release_id = release["id"]
    if type(release_id) is not int or release_id <= 0:
        raise ValueError("invalid GitHub release ID")
    published_at = optional_string(release.get("published_at"), "GitHub publication time")
    assets = {}
    page = 1
    while True:
        batch = get(f"{repo_path}/releases/{release_id}/assets?per_page=100&page={page}")
        if not isinstance(batch, list) or len(batch) > 100:
            raise ValueError("invalid GitHub release asset page")
        for asset in batch:
            name = string(asset.get("name"), "GitHub asset name")
            if name in assets:
                raise ValueError("GitHub returned duplicate release asset names")
            assets[name] = {
                "uploaded": asset.get("state") == "uploaded",
                "digest": asset.get("digest"),
            }
        if len(batch) < 100:
            break
        page += 1
    return {
        "id": str(release_id),
        "version": release.get("tag_name"),
        "published": not flag(release.get("draft"), "GitHub release draft")
        and published_at is not None,
        "assets": assets,
    }


def github_observe(manifest, get=github_get):
    location = manifest["repository"]["location"]
    if (
        not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+", location)
        or location.split("/")[1] in (".", "..")
    ):
        raise ValueError("GitHub repository.location must be owner/repo")
    repo_path = f"repos/{location}"
    revision = github_sha(manifest["candidate"]["revision"])
    version = manifest["candidate"]["version"]
    if version in (".", ".."):
        raise ValueError("invalid GitHub tag version")
    change_ids = sorted(set(manifest["required_changes"].values()))
    if any(not re.fullmatch(r"[1-9][0-9]*", change) for change in change_ids):
        raise ValueError("GitHub change IDs must be positive PR numbers")
    repo_id = str(get(repo_path).get("id"))
    if repo_id != manifest["repository"]["id"]:
        raise ValueError("GitHub repository ID does not match the manifest")
    changes = {}
    for change_id in change_ids:
        change = github_change(get, repo_path, repo_id, change_id, revision)
        if change is not None:
            changes[change_id] = change
    tag_before = github_tag(get, repo_path, version)
    release = github_release(get, repo_path, version)
    tag_after = github_tag(get, repo_path, version)
    if tag_before != tag_after:
        raise ValueError("GitHub tag changed during observation")
    return parse_observation({
        "schema_version": VERSION,
        "origin": "github.com",
        "observed_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "repository_id": repo_id,
        "candidate_revision": revision,
        "tag_revision": tag_after,
        "changes": changes,
        "release": release,
    })


def summary(report):
    manifest = report["manifest"]
    observation = report["observation"]
    result = report["result"]
    print(f"{manifest['run_id']} | {report['mode']} | {observation['origin']} | {observation['observed_at']}")
    print(f"Candidate {manifest['candidate']['revision']}")
    for item, change in result["changes"].items():
        print(f"  {item} ({change['change_id']}): {change['state']}")
    print(f"Tag: {result['tag']} | release: {result['publication']}")
    for name, status in result["assets"].items():
        print(f"  {name}: {status}")
    print("Proof to verify separately: " + ", ".join(result["proof"]))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", help="versioned release manifest")
    parser.add_argument("--replay", metavar="REPORT", help="read a saved report instead of GitHub")
    parser.add_argument("--json", action="store_true", help="emit a replayable report")
    args = parser.parse_args(argv)
    try:
        manifest = parse_manifest(read_json(args.manifest))
        if args.replay:
            saved = schema(read_json(args.replay), "report")
            if parse_manifest(saved.get("manifest")) != manifest:
                raise ValueError("saved report manifest does not match")
            observation = parse_observation(saved.get("observation"))
        else:
            observation = github_observe(manifest)
        result = project(manifest, observation)
    except (ValueError, KeyError, TypeError, AttributeError, OSError) as error:
        message = str(error) if isinstance(error, ValueError) else "missing or unreadable input"
        print(f"turbo-loop: {message}", file=sys.stderr)
        return 2
    report = {
        "schema_version": VERSION,
        "mode": "replay" if args.replay else "live",
        "manifest": manifest,
        "observation": observation,
        "result": result,
    }
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        summary(report)
    return 0 if result["observations_match"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
