#!/usr/bin/env python3
"""Audit, clean, and refresh GitHub repository contributors (Claude/Codex/Copilot).

Subcommands:
  audit    Inspect _sidebar, REST API contributors, and full Git history across repos.
  clean    Rewrite Git history to remove AI Co-Authored-By trailers and AI author/committer
           identities, then force-push branches and tags.
  refresh  Force GitHub to rebuild the cached homepage _sidebar contributors widget by
           temporarily toggling the repository's default branch.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

DEFAULT_PATTERNS = ("claude", "codex", "copilot", "anthropic", "openai")
DEFAULT_AUTHOR_NAME = "kebyn"
DEFAULT_AUTHOR_EMAIL = "kebyn@kebyn.cc"
TMP_REFRESH_BRANCH = "__refresh_contributors_tmp"


def run_cmd(
    cmd: list[str],
    *,
    cwd: str | Path | None = None,
    env: dict[str, str] | None = None,
    check: bool = True,
    capture: bool = True,
) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=merged_env,
        check=check,
        text=True,
        capture_output=capture,
    )


def gh_json(args: list[str]) -> Any:
    res = run_cmd(["gh", *args])
    out = res.stdout.strip()
    return json.loads(out) if out else None


def list_repos(
    *,
    repos: list[str] | None = None,
    include_forks: bool = False,
    include_archived: bool = False,
) -> list[dict[str, Any]]:
    if repos:
        result = []
        for full_name in repos:
            data = gh_json(
                [
                    "repo",
                    "view",
                    full_name,
                    "--json",
                    "nameWithOwner,isPrivate,isFork,isArchived,defaultBranchRef",
                ]
            )
            result.append(data)
        return result

    all_repos = gh_json(
        [
            "repo",
            "list",
            "--limit",
            "1000",
            "--json",
            "nameWithOwner,isPrivate,isFork,isArchived,defaultBranchRef",
        ]
    )
    filtered = []
    for r in all_repos:
        if r.get("isFork") and not include_forks:
            continue
        if r.get("isArchived") and not include_archived:
            continue
        default_branch = (r.get("defaultBranchRef") or {}).get("name") or ""
        if not default_branch:
            continue
        filtered.append(r)
    return filtered


def fetch_sidebar_contributors(full_name: str) -> list[str] | None:
    url = f"https://github.com/{full_name}/_sidebar"
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": "gh-clean-contributors/1.0",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            data = json.loads(resp.read().decode())
    except Exception:
        return None
    contribs = (data.get("contributors") or {}).get("contributors") or []
    return [c.get("login") or "" for c in contribs if c.get("login")]


def fetch_api_contributors(full_name: str) -> list[str]:
    try:
        data = gh_json(["api", f"repos/{full_name}/contributors?per_page=100&anon=1"])
    except subprocess.CalledProcessError:
        return []
    if not isinstance(data, list):
        return []
    out = []
    for c in data:
        if c.get("login"):
            out.append(c["login"])
        else:
            out.append(f"anon:{c.get('name', '')}<{c.get('email', '')}>")
    return out


def build_regex(patterns: tuple[str, ...]) -> re.Pattern[str]:
    escaped = "|".join(re.escape(p) for p in patterns if p)
    return re.compile(escaped, re.IGNORECASE)


def clone_url_for_repo(full_name: str) -> str:
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        return f"https://x-access-token:{token}@github.com/{full_name}.git"
    return f"https://github.com/{full_name}.git"


def scan_git_history(
    full_name: str,
    pattern_re: re.Pattern[str],
    *,
    only_author_emails: tuple[str, ...] = (),
) -> list[dict[str, Any]]:
    """Bare-clone a repository and scan all refs for AI authors/committers/Co-Authored-By."""
    hits: list[dict[str, Any]] = []
    email_set = {e.lower() for e in only_author_emails if e}

    with tempfile.TemporaryDirectory(prefix="gh-audit-") as tmpdir:
        repo_dir = Path(tmpdir) / "repo.git"
        run_cmd(
            ["git", "clone", "--bare", "--quiet", clone_url_for_repo(full_name), str(repo_dir)],
            env={"GIT_TERMINAL_PROMPT": "0"},
        )
        fmt = "%H%x1f%an%x1f%ae%x1f%cn%x1f%ce%x1f%B%x1e"
        res = run_cmd(["git", "log", "--all", f"--format={fmt}"], cwd=repo_dir)
        for record in res.stdout.split("\x1e"):
            record = record.strip("\n")
            if not record:
                continue
            parts = record.split("\x1f", 5)
            if len(parts) < 6:
                continue
            sha, an, ae, cn, ce, body = parts
            reasons: list[str] = []

            if email_set:
                if ae.lower() in email_set:
                    reasons.append(f"author={an}<{ae}>")
                if ce.lower() in email_set:
                    reasons.append(f"committer={cn}<{ce}>")
            else:
                if pattern_re.search(an) or pattern_re.search(ae):
                    reasons.append(f"author={an}<{ae}>")
                if pattern_re.search(cn) or pattern_re.search(ce):
                    reasons.append(f"committer={cn}<{ce}>")
                for line in body.splitlines():
                    if re.match(r"^\s*co-authored-by\s*:", line, re.IGNORECASE) and pattern_re.search(line):
                        reasons.append(f"trailer={line.strip()}")

            if reasons:
                hits.append(
                    {
                        "sha": sha[:10],
                        "author": f"{an} <{ae}>",
                        "subject": body.splitlines()[0] if body.splitlines() else "",
                        "reasons": reasons,
                    }
                )
    return hits


def cmd_audit(args: argparse.Namespace) -> int:
    patterns = tuple(p.strip() for p in args.patterns.split(",") if p.strip())
    pat_re = build_regex(patterns)
    repos = list_repos(
        repos=args.repos,
        include_forks=args.include_forks,
        include_archived=args.include_archived,
    )

    print(f"Auditing {len(repos)} repositories (patterns={patterns})...\n")
    summary: list[dict[str, Any]] = []

    for r in repos:
        full_name = r["nameWithOwner"]
        is_private = r["isPrivate"]
        default_branch = (r.get("defaultBranchRef") or {}).get("name") or ""

        sidebar_all = None if is_private else fetch_sidebar_contributors(full_name)
        sidebar_hits = [c for c in (sidebar_all or []) if pat_re.search(c)]

        api_all = fetch_api_contributors(full_name)
        api_hits = [c for c in api_all if pat_re.search(c)]

        git_hits: list[dict[str, Any]] = []
        if args.scan_git:
            git_hits = scan_git_history(full_name, pat_re)

        status = "CLEAN"
        if git_hits:
            status = "DIRTY_GIT"
        elif sidebar_hits or api_hits:
            status = "STALE_CACHE"

        vis = "private" if is_private else "public "
        print(
            f"[{status:11}] {full_name:34} ({vis}, {default_branch:6}) "
            f"sidebar={sidebar_hits} api={api_hits} git_hits={len(git_hits)}"
        )
        for h in git_hits[:5]:
            print(f"    - {h['sha']} {h['author']} | {h['reasons']}")
        if len(git_hits) > 5:
            print(f"    ... and {len(git_hits) - 5} more commits")

        summary.append(
            {
                "repo": full_name,
                "private": is_private,
                "default_branch": default_branch,
                "status": status,
                "sidebar_hits": sidebar_hits,
                "api_hits": api_hits,
                "git_hit_count": len(git_hits),
                "git_hits_sample": git_hits[:10],
            }
        )

    if args.json_out:
        Path(args.json_out).write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
        print(f"\nSaved audit report to {args.json_out}")
    return 0


def rewrite_repo_history(
    repo_dir: Path,
    *,
    author_name: str,
    author_email: str,
    patterns: tuple[str, ...],
    only_author_emails: tuple[str, ...] = (),
) -> None:
    """Rewrite all branches/tags in a bare repo using git-filter-repo or git filter-branch."""
    if shutil.which("git-filter-repo"):
        _rewrite_with_filter_repo(
            repo_dir,
            author_name=author_name,
            author_email=author_email,
            patterns=patterns,
            only_author_emails=only_author_emails,
        )
    else:
        _rewrite_with_filter_branch(
            repo_dir,
            author_name=author_name,
            author_email=author_email,
            patterns=patterns,
            only_author_emails=only_author_emails,
        )


def _rewrite_with_filter_repo(
    repo_dir: Path,
    *,
    author_name: str,
    author_email: str,
    patterns: tuple[str, ...],
    only_author_emails: tuple[str, ...],
) -> None:
    escaped = "|".join(re.escape(p) for p in patterns)
    emails_repr = repr([e.lower().encode() for e in only_author_emails if e])
    an_bytes = repr(author_name.encode())
    ae_bytes = repr(author_email.encode())

    if only_author_emails:
        commit_cb = (
            f"emails = set({emails_repr})\n"
            f"if commit.author_email.lower() in emails:\n"
            f"    commit.author_name = {an_bytes}\n"
            f"    commit.author_email = {ae_bytes}\n"
            f"if commit.committer_email.lower() in emails:\n"
            f"    commit.committer_name = {an_bytes}\n"
            f"    commit.committer_email = {ae_bytes}\n"
        )
        run_cmd(
            ["git-filter-repo", "--force", "--commit-callback", commit_cb],
            cwd=repo_dir,
        )
    else:
        commit_cb = (
            f"import re\n"
            f"pat = re.compile(rb'{escaped}', re.IGNORECASE)\n"
            f"if pat.search(commit.author_name) or pat.search(commit.author_email):\n"
            f"    commit.author_name = {an_bytes}\n"
            f"    commit.author_email = {ae_bytes}\n"
            f"if pat.search(commit.committer_name) or pat.search(commit.committer_email):\n"
            f"    commit.committer_name = {an_bytes}\n"
            f"    commit.committer_email = {ae_bytes}\n"
            f"lines = commit.message.splitlines(keepends=True)\n"
            f"trailer_re = re.compile(rb'^\\s*co-authored-by\\s*:.*({escaped})', re.IGNORECASE)\n"
            f"new_lines = [l for l in lines if not trailer_re.search(l)]\n"
            f"if len(new_lines) != len(lines):\n"
            f"    msg = b''.join(new_lines).rstrip() + b'\\n'\n"
            f"    commit.message = msg\n"
        )
        run_cmd(
            ["git-filter-repo", "--force", "--commit-callback", commit_cb],
            cwd=repo_dir,
        )


def _rewrite_with_filter_branch(
    repo_dir: Path,
    *,
    author_name: str,
    author_email: str,
    patterns: tuple[str, ...],
    only_author_emails: tuple[str, ...],
) -> None:
    escaped = "|".join(re.escape(p) for p in patterns)
    if only_author_emails:
        email_conds = " || ".join(
            f'[ "$(printf "%s" "$GIT_AUTHOR_EMAIL" | tr "[:upper:]" "[:lower:]")" = "{e.lower()}" ]'
            for e in only_author_emails
        )
        committer_conds = " || ".join(
            f'[ "$(printf "%s" "$GIT_COMMITTER_EMAIL" | tr "[:upper:]" "[:lower:]")" = "{e.lower()}" ]'
            for e in only_author_emails
        )
        env_filter = (
            f'if {email_conds}; then '
            f'export GIT_AUTHOR_NAME="{author_name}"; '
            f'export GIT_AUTHOR_EMAIL="{author_email}"; '
            f'fi; '
            f'if {committer_conds}; then '
            f'export GIT_COMMITTER_NAME="{author_name}"; '
            f'export GIT_COMMITTER_EMAIL="{author_email}"; '
            f'fi'
        )
        cmd = [
            "git",
            "filter-branch",
            "-f",
            "--env-filter",
            env_filter,
            "--tag-name-filter",
            "cat",
            "--",
            "--all",
        ]
    else:
        env_filter = (
            f'if printf "%s %s" "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" | grep -iqE "{escaped}"; then '
            f'export GIT_AUTHOR_NAME="{author_name}"; '
            f'export GIT_AUTHOR_EMAIL="{author_email}"; '
            f'fi; '
            f'if printf "%s %s" "$GIT_COMMITTER_NAME" "$GIT_COMMITTER_EMAIL" | grep -iqE "{escaped}"; then '
            f'export GIT_COMMITTER_NAME="{author_name}"; '
            f'export GIT_COMMITTER_EMAIL="{author_email}"; '
            f'fi'
        )
        msg_filter = (
            "python3 -c 'import re, sys; "
            f"pat = re.compile(r\"^\\s*co-authored-by\\s*:.*({escaped})\", re.IGNORECASE); "
            "lines = sys.stdin.read().splitlines(); "
            "kept = [l for l in lines if not pat.search(l)]; "
            "sys.stdout.write(\"\\n\".join(kept).rstrip() + \"\\n\")'"
        )
        cmd = [
            "git",
            "filter-branch",
            "-f",
            "--env-filter",
            env_filter,
            "--msg-filter",
            msg_filter,
            "--tag-name-filter",
            "cat",
            "--",
            "--all",
        ]

    run_cmd(cmd, cwd=repo_dir, env={"FILTER_BRANCH_SQUELCH_WARNING": "1"})
    # Remove refs/original/* created by filter-branch
    refs = run_cmd(
        ["git", "for-each-ref", "--format=%(refname)", "refs/original/"],
        cwd=repo_dir,
    ).stdout.splitlines()
    for ref in refs:
        if ref.strip():
            run_cmd(["git", "update-ref", "-d", ref.strip()], cwd=repo_dir)


def cmd_clean(args: argparse.Namespace) -> int:
    patterns = tuple(p.strip() for p in args.patterns.split(",") if p.strip())
    only_emails = tuple(e.strip() for e in args.only_author_emails.split(",") if e.strip())
    pat_re = build_regex(patterns)

    repos = list_repos(
        repos=args.repos,
        include_forks=args.include_forks,
        include_archived=args.include_archived,
    )

    backup_root = Path(args.backup_dir) if args.backup_dir else None
    if backup_root:
        backup_root.mkdir(parents=True, exist_ok=True)

    for r in repos:
        full_name = r["nameWithOwner"]
        print(f"\n=== Cleaning {full_name} ===")
        hits = scan_git_history(full_name, pat_re, only_author_emails=only_emails)
        if not hits:
            print("  Git history is already clean. Skipping rewrite.")
            continue

        print(f"  Found {len(hits)} commits to rewrite:")
        for h in hits[:5]:
            print(f"    - {h['sha']} {h['author']} | {h['reasons']}")
        if len(hits) > 5:
            print(f"    ... and {len(hits) - 5} more commits")

        if args.dry_run:
            print("  [dry-run] Would rewrite history and force-push branches/tags.")
            continue

        with tempfile.TemporaryDirectory(prefix="gh-clean-") as tmpdir:
            repo_dir = Path(tmpdir) / "repo.git"
            url = clone_url_for_repo(full_name)
            run_cmd(
                ["git", "clone", "--bare", "--quiet", url, str(repo_dir)],
                env={"GIT_TERMINAL_PROMPT": "0"},
            )
            if backup_root:
                dest = backup_root / (full_name.replace("/", "__") + ".git")
                if dest.exists():
                    shutil.rmtree(dest)
                shutil.copytree(repo_dir, dest)
                print(f"  Backed up mirror to {dest}")

            rewrite_repo_history(
                repo_dir,
                author_name=args.author_name,
                author_email=args.author_email,
                patterns=patterns,
                only_author_emails=only_emails,
            )

            # Ensure origin URL is set (git-filter-repo removes origin remote)
            run_cmd(["git", "remote", "remove", "origin"], cwd=repo_dir, check=False)
            run_cmd(["git", "remote", "add", "origin", url], cwd=repo_dir)

            print("  Force-pushing all branches and tags...")
            run_cmd(
                ["git", "push", "--force", "--all", "origin"],
                cwd=repo_dir,
                env={"GIT_TERMINAL_PROMPT": "0"},
            )
            run_cmd(
                ["git", "push", "--force", "--tags", "origin"],
                cwd=repo_dir,
                env={"GIT_TERMINAL_PROMPT": "0"},
            )
            print(f"  Successfully cleaned and pushed {full_name}.")

    return 0


def create_temp_branch(full_name: str, default_branch: str, mode: str) -> None:
    if mode == "same-sha":
        ref_data = gh_json(["api", f"repos/{full_name}/git/ref/heads/{default_branch}"])
        sha = ref_data["object"]["sha"]
        # Delete stale temp branch if it exists
        run_cmd(
            ["gh", "api", "-X", "DELETE", f"repos/{full_name}/git/refs/heads/{TMP_REFRESH_BRANCH}"],
            check=False,
        )
        run_cmd(
            [
                "gh",
                "api",
                "-X",
                "POST",
                f"repos/{full_name}/git/refs",
                "-f",
                f"ref=refs/heads/{TMP_REFRESH_BRANCH}",
                "-f",
                f"sha={sha}",
            ]
        )
    elif mode == "orphan":
        with tempfile.TemporaryDirectory(prefix="gh-refresh-") as tmpdir:
            repo_dir = Path(tmpdir) / "repo"
            repo_dir.mkdir()
            url = clone_url_for_repo(full_name)
            run_cmd(["git", "init", "--quiet"], cwd=repo_dir)
            run_cmd(["git", "config", "user.name", DEFAULT_AUTHOR_NAME], cwd=repo_dir)
            run_cmd(["git", "config", "user.email", DEFAULT_AUTHOR_EMAIL], cwd=repo_dir)
            run_cmd(["git", "checkout", "--quiet", "--orphan", TMP_REFRESH_BRANCH], cwd=repo_dir)
            run_cmd(
                ["git", "commit", "--quiet", "--allow-empty", "-m", "chore: temporary branch to refresh contributors"],
                cwd=repo_dir,
            )
            run_cmd(["git", "remote", "add", "origin", url], cwd=repo_dir)
            run_cmd(
                ["git", "push", "--quiet", "--force", "origin", TMP_REFRESH_BRANCH],
                cwd=repo_dir,
                env={"GIT_TERMINAL_PROMPT": "0"},
            )
    else:
        raise ValueError(f"Unknown refresh mode: {mode}")


def cmd_refresh(args: argparse.Namespace) -> int:
    repos = list_repos(
        repos=args.repos,
        include_forks=args.include_forks,
        include_archived=args.include_archived,
    )

    for r in repos:
        full_name = r["nameWithOwner"]
        is_private = r["isPrivate"]
        default_branch = (r.get("defaultBranchRef") or {}).get("name") or ""
        print(f"\n=== Refreshing {full_name} (default_branch={default_branch}, mode={args.mode}) ===")

        before = None
        if not is_private:
            before = fetch_sidebar_contributors(full_name)
            print(f"  _sidebar before: {before}")

        if args.dry_run:
            print("  [dry-run] Would refresh default branch cache.")
            continue

        if args.mode == "rename":
            tmp_name = f"{default_branch}-refresh-tmp"
            run_cmd(
                [
                    "gh",
                    "api",
                    "-X",
                    "POST",
                    f"repos/{full_name}/branches/{default_branch}/rename",
                    "-f",
                    f"new_name={tmp_name}",
                ]
            )
            print(f"  Renamed {default_branch} -> {tmp_name}; waiting {args.wait}s...")
            try:
                time.sleep(args.wait)
            finally:
                run_cmd(
                    [
                        "gh",
                        "api",
                        "-X",
                        "POST",
                        f"repos/{full_name}/branches/{tmp_name}/rename",
                        "-f",
                        f"new_name={default_branch}",
                    ]
                )
                print(f"  Restored {tmp_name} -> {default_branch}")
        else:
            create_temp_branch(full_name, default_branch, args.mode)
            try:
                run_cmd(
                    [
                        "gh",
                        "api",
                        "-X",
                        "PATCH",
                        f"repos/{full_name}",
                        "-f",
                        f"default_branch={TMP_REFRESH_BRANCH}",
                    ]
                )
                print(f"  Switched default_branch -> {TMP_REFRESH_BRANCH}; waiting {args.wait}s...")
                time.sleep(args.wait)
            finally:
                run_cmd(
                    [
                        "gh",
                        "api",
                        "-X",
                        "PATCH",
                        f"repos/{full_name}",
                        "-f",
                        f"default_branch={default_branch}",
                    ]
                )
                print(f"  Restored default_branch -> {default_branch}")
                run_cmd(
                    ["gh", "api", "-X", "DELETE", f"repos/{full_name}/git/refs/heads/{TMP_REFRESH_BRANCH}"],
                    check=False,
                )
                print(f"  Deleted temp branch {TMP_REFRESH_BRANCH}")

        if not is_private:
            after = before
            for _ in range(6):
                time.sleep(5)
                after = fetch_sidebar_contributors(full_name)
                if after != before:
                    break
            print(f"  _sidebar after:  {after}")

    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Audit, clean, and refresh GitHub repository contributors."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "--repos",
        nargs="+",
        help="Specific owner/repo names to process (default: all non-fork, non-archived repos).",
    )
    common.add_argument("--include-forks", action="store_true", help="Include forked repositories.")
    common.add_argument("--include-archived", action="store_true", help="Include archived repositories.")

    p_audit = sub.add_parser("audit", parents=[common], help="Audit contributors and Git history.")
    p_audit.add_argument(
        "--patterns",
        default=",".join(DEFAULT_PATTERNS),
        help="Comma-separated case-insensitive keywords to flag.",
    )
    p_audit.add_argument(
        "--no-scan-git",
        dest="scan_git",
        action="store_false",
        default=True,
        help="Skip cloning and scanning full Git history.",
    )
    p_audit.add_argument("--json-out", help="Write audit results to a JSON file.")
    p_audit.set_defaults(func=cmd_audit)

    p_clean = sub.add_parser("clean", parents=[common], help="Rewrite Git history to remove AI contributors.")
    p_clean.add_argument(
        "--patterns",
        default=",".join(DEFAULT_PATTERNS),
        help="Comma-separated case-insensitive keywords to clean.",
    )
    p_clean.add_argument(
        "--only-author-emails",
        default="",
        help="Comma-separated exact author/committer emails to rewrite (leaves other commits/trailers untouched).",
    )
    p_clean.add_argument("--author-name", default=DEFAULT_AUTHOR_NAME, help="Replacement author/committer name.")
    p_clean.add_argument("--author-email", default=DEFAULT_AUTHOR_EMAIL, help="Replacement author/committer email.")
    p_clean.add_argument("--backup-dir", help="Directory to store bare mirror backups before rewriting.")
    p_clean.add_argument("--dry-run", action="store_true", help="Show what would be rewritten without pushing.")
    p_clean.set_defaults(func=cmd_clean)

    p_refresh = sub.add_parser("refresh", parents=[common], help="Refresh GitHub _sidebar contributors cache.")
    p_refresh.add_argument(
        "--mode",
        choices=("rename", "same-sha", "orphan"),
        default="rename",
        help="Refresh mode: 'rename' (rename default branch & back, default), 'same-sha', or 'orphan'.",
    )
    p_refresh.add_argument("--wait", type=int, default=10, help="Seconds to wait while default branch is renamed/switched.")
    p_refresh.add_argument("--dry-run", action="store_true", help="Show what would be refreshed without modifying.")
    p_refresh.set_defaults(func=cmd_refresh)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
