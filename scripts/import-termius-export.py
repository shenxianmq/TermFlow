#!/usr/bin/env python3
"""
Import exported Termius Hosts, Groups, and Snippets (JSON or OpenSSH config)
into TermFlow's local vault (~/Library/Application Support/TermFlow/vault.json).

Supports:
  1. `termius-export` JSON (`export.json` containing hosts, groups, snippets)
  2. Generic JSON containing `hosts` and/or `snippets` arrays
  3. OpenSSH `ssh_config` / `sshconfig` files

Never reads or modifies Termius's protected container or ~/.ssh/ directly;
only reads the user-exported file path passed explicitly on the command line.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import sys
import uuid
from pathlib import Path
from typing import Any

SAMPLE_GROUP_IDS = {
    f"10000000-0000-0000-0000-{i:012d}" for i in range(1, 4)
}
SAMPLE_HOST_IDS = {
    f"20000000-0000-0000-0000-{i:012d}" for i in range(1, 5)
}
SAMPLE_PORT_FORWARD_IDS = {
    f"30000000-0000-0000-0000-{i:012d}" for i in range(1, 3)
}
SAMPLE_SNIPPET_IDS = {
    f"40000000-0000-0000-0000-{i:012d}" for i in range(1, 35)
}


def _norm_id(value: Any) -> str:
    if value is None:
        return ""
    return str(value).strip().lower()


def iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def default_vault_path() -> Path:
    env_dir = os.environ.get("TERMFLOW_DATA_DIR")
    if env_dir:
        return Path(env_dir).expanduser() / "vault.json"
    return Path.home() / "Library" / "Application Support" / "TermFlow" / "vault.json"


def default_vault_structure() -> dict[str, Any]:
    return {
        "schemaVersion": 1,
        "groups": [],
        "hosts": [],
        "keys": [],
        "snippets": [],
        "portForwards": [],
        "settings": {
            "themeId": "termflow-midnight",
            "appearanceMode": "dark",
            "fontFamily": "Menlo",
            "fontSize": 13.5,
            "lineHeight": 1.25,
            "cursorStyle": "block",
            "inlineSnippetsEnabled": True,
            "inlineSnippetMinChars": 2,
            "inlineSnippetMaxResults": 8,
            "snippetEnterBehavior": "insertAndRun",
            "defaultShell": "/bin/zsh",
        },
    }


def load_vault(vault_path: Path) -> dict[str, Any]:
    if not vault_path.exists():
        return default_vault_structure()
    with vault_path.open("r", encoding="utf-8") as fh:
        data = json.load(fh)
    base = default_vault_structure()
    for k, v in base.items():
        data.setdefault(k, v)
    return data


def save_vault_atomic(vault_path: Path, data: dict[str, Any]) -> None:
    vault_path.parent.mkdir(parents=True, exist_ok=True)
    if vault_path.exists():
        stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        backup = vault_path.with_name(f"vault.backup-{stamp}.json")
        shutil.copy2(vault_path, backup)
    tmp_path = vault_path.with_suffix(".json.tmp")
    with tmp_path.open("w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp_path, vault_path)


def parse_ssh_config(text: str) -> list[dict[str, Any]]:
    hosts: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    in_match = False

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([A-Za-z0-9_-]+)\s*(?:=\s*|\s+)(.+)$", line)
        if not m:
            continue
        key, val = m.group(1).lower(), m.group(2).strip().strip('"')
        if key == "match":
            in_match = True
            current = None
            continue
        if key == "host":
            in_match = False
            aliases = [a for a in val.split() if "*" not in a and "?" not in a and not a.startswith("!")]
            if not aliases:
                current = None
                continue
            now = iso_now()
            current = {
                "id": str(uuid.uuid4()).upper(),
                "label": aliases[0],
                "hostname": aliases[0],
                "port": 22,
                "username": os.environ.get("USER", "root"),
                "authMethod": "sshAgent",
                "tags": ["termius-import"],
                "keepAliveSeconds": 30,
                "compression": False,
                "isFavorite": False,
                "notes": "Imported from SSH config",
                "createdAt": now,
                "updatedAt": now,
            }
            hosts.append(current)
            continue
        if in_match or current is None:
            continue
        if key == "hostname":
            current["hostname"] = val
        elif key == "user":
            current["username"] = val
        elif key == "port":
            try:
                current["port"] = int(val)
            except ValueError:
                pass
        elif key == "compression":
            current["compression"] = val.lower() in ("yes", "true", "1")
        elif key == "serveraliveinterval":
            try:
                current["keepAliveSeconds"] = int(val)
            except ValueError:
                pass
    return hosts


def parse_termius_json(payload: Any) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[dict[str, Any]]]:
    now = iso_now()
    groups: list[dict[str, Any]] = []
    hosts: list[dict[str, Any]] = []
    snippets: list[dict[str, Any]] = []

    if isinstance(payload, list):
        # Detect list of snippets or hosts
        for item in payload:
            if not isinstance(item, dict):
                continue
            if "script" in item or "command" in item:
                cmd = str(item.get("script") or item.get("command") or "").strip()
                if cmd:
                    snippets.append(_make_snippet(item, cmd, now))
            elif "address" in item or "hostname" in item or "host" in item:
                hosts.append(_make_host(item, now))
        return groups, hosts, snippets

    if not isinstance(payload, dict):
        return groups, hosts, snippets

    # Groups mapping (termius-export or generic)
    raw_groups = payload.get("groups") or payload.get("ssh_groups") or []
    group_id_map: dict[str, str] = {}
    if isinstance(raw_groups, dict):
        raw_groups = list(raw_groups.values())
    for idx, g in enumerate(raw_groups):
        if not isinstance(g, dict):
            continue
        name = str(g.get("label") or g.get("name") or "").strip()
        if not name:
            continue
        new_id = str(uuid.uuid4()).upper()
        old_id = str(g.get("id") or g.get("uid") or name)
        group_id_map[old_id] = new_id
        groups.append({
            "id": new_id,
            "name": name,
            "icon": "folder.fill",
            "sortOrder": idx,
        })

    # Hosts
    raw_hosts = payload.get("hosts") or payload.get("ssh_hosts") or payload.get("connections") or []
    if isinstance(raw_hosts, dict):
        raw_hosts = list(raw_hosts.values())
    for h in raw_hosts:
        if not isinstance(h, dict):
            continue
        hostname = str(h.get("address") or h.get("hostname") or h.get("host") or "").strip()
        if not hostname:
            continue
        entry = _make_host(h, now)
        raw_gid = h.get("group_id") or h.get("groupId") or h.get("group")
        if raw_gid is not None and str(raw_gid) in group_id_map:
            entry["groupId"] = group_id_map[str(raw_gid)]
        hosts.append(entry)

    # Snippets
    raw_snippets = payload.get("snippets") or payload.get("scripts") or payload.get("commands") or []
    if isinstance(raw_snippets, dict):
        raw_snippets = list(raw_snippets.values())
    for s in raw_snippets:
        if not isinstance(s, dict):
            continue
        cmd = str(s.get("script") or s.get("command") or s.get("content") or s.get("body") or "").strip()
        if not cmd:
            continue
        snippets.append(_make_snippet(s, cmd, now))

    return groups, hosts, snippets


def _make_host(h: dict[str, Any], now: str) -> dict[str, Any]:
    hostname = str(h.get("address") or h.get("hostname") or h.get("host") or "").strip()
    label = str(h.get("label") or h.get("name") or h.get("alias") or hostname).strip()
    ssh_cfg = h.get("ssh_config") if isinstance(h.get("ssh_config"), dict) else {}
    username = str(
        h.get("username")
        or h.get("user")
        or ssh_cfg.get("username")
        or ssh_cfg.get("user")
        or "root"
    ).strip() or "root"
    port_raw = h.get("port") or ssh_cfg.get("port") or 22
    try:
        port = int(port_raw)
    except (TypeError, ValueError):
        port = 22
    tags_raw = h.get("tags") or []
    tags = [str(t) for t in tags_raw if str(t).strip()] if isinstance(tags_raw, list) else []
    if "termius" not in [t.lower() for t in tags]:
        tags.append("termius")
    startup = h.get("startup_snippet") or h.get("startupSnippet") or None
    return {
        "id": str(uuid.uuid4()).upper(),
        "label": label,
        "hostname": hostname,
        "port": port,
        "username": username,
        "authMethod": "sshAgent",
        "tags": tags,
        "startupSnippet": str(startup) if startup else None,
        "keepAliveSeconds": 30,
        "compression": False,
        "isFavorite": bool(h.get("isFavorite") or h.get("pinned") or False),
        "notes": str(h.get("notes") or h.get("comment") or "Imported from Termius"),
        "createdAt": now,
        "updatedAt": now,
    }


def _make_snippet(s: dict[str, Any], cmd: str, now: str) -> dict[str, Any]:
    label = str(s.get("label") or s.get("name") or s.get("title") or cmd.splitlines()[0][:48]).strip()
    category = str(s.get("category") or s.get("package") or s.get("folder") or "Termius").strip() or "Termius"
    tags_raw = s.get("tags") or []
    tags = [str(t) for t in tags_raw if str(t).strip()] if isinstance(tags_raw, list) else []
    return {
        "id": str(uuid.uuid4()).upper(),
        "label": label,
        "command": cmd,
        "category": category,
        "tags": tags,
        "autoExecute": bool(s.get("autoExecute", True)),
        "usageCount": int(s.get("usageCount") or 0),
        "createdAt": now,
        "updatedAt": now,
    }


def merge_into_vault(
    vault: dict[str, Any],
    groups: list[dict[str, Any]],
    hosts: list[dict[str, Any]],
    snippets: list[dict[str, Any]],
    replace_samples: bool = False,
) -> tuple[int, int, int]:
    if replace_samples:
        if not groups and not hosts and not snippets:
            raise ValueError("Refusing to replace sample data when imported dataset is empty.")

        existing_hosts_list = vault.get("hosts", [])
        existing_groups_list = vault.get("groups", [])
        existing_snippets_list = vault.get("snippets", [])
        existing_pf_list = vault.get("portForwards", [])

        hosts_by_id = {_norm_id(h.get("id")): h for h in existing_hosts_list if _norm_id(h.get("id"))}
        user_hosts = [h for h in existing_hosts_list if _norm_id(h.get("id")) not in SAMPLE_HOST_IDS]
        user_port_forwards = [
            pf for pf in existing_pf_list if _norm_id(pf.get("id")) not in SAMPLE_PORT_FORWARD_IDS
        ]

        # Protect sample hosts referenced by user-created hosts (jumpHostId) or user-created portForwards (hostId),
        # plus transitive jumpHostId chains so no dangling foreign keys are created.
        protected_sample_host_ids: set[str] = set()
        queue: list[str] = []
        for uh in user_hosts:
            jid = _norm_id(uh.get("jumpHostId"))
            if jid in SAMPLE_HOST_IDS and jid not in protected_sample_host_ids:
                protected_sample_host_ids.add(jid)
                queue.append(jid)
        for upf in user_port_forwards:
            hid = _norm_id(upf.get("hostId"))
            if hid in SAMPLE_HOST_IDS and hid not in protected_sample_host_ids:
                protected_sample_host_ids.add(hid)
                queue.append(hid)
        while queue:
            cur_id = queue.pop()
            cur_host = hosts_by_id.get(cur_id)
            if not cur_host:
                continue
            next_jid = _norm_id(cur_host.get("jumpHostId"))
            if next_jid in SAMPLE_HOST_IDS and next_jid not in protected_sample_host_ids:
                protected_sample_host_ids.add(next_jid)
                queue.append(next_jid)

        kept_hosts = [
            h
            for h in existing_hosts_list
            if _norm_id(h.get("id")) not in SAMPLE_HOST_IDS
            or _norm_id(h.get("id")) in protected_sample_host_ids
        ]

        # Protect sample groups referenced by any kept host (user-created or protected sample host).
        protected_sample_group_ids: set[str] = set()
        for kh in kept_hosts:
            gid = _norm_id(kh.get("groupId"))
            if gid in SAMPLE_GROUP_IDS:
                protected_sample_group_ids.add(gid)

        vault["groups"] = [
            g
            for g in existing_groups_list
            if _norm_id(g.get("id")) not in SAMPLE_GROUP_IDS
            or _norm_id(g.get("id")) in protected_sample_group_ids
        ]
        vault["hosts"] = kept_hosts
        vault["snippets"] = [
            s for s in existing_snippets_list if _norm_id(s.get("id")) not in SAMPLE_SNIPPET_IDS
        ]
        # Remove sample portForwards (including those pointing to removed sample hosts) while preserving all user portForwards.
        vault["portForwards"] = user_port_forwards
        # Preserve vault["keys"] untouched.

    existing_group_names = {g.get("name", "").lower(): g["id"] for g in vault["groups"]}
    added_groups = 0
    group_remap: dict[str, str] = {}
    for g in groups:
        key = g["name"].lower()
        if key in existing_group_names:
            group_remap[g["id"]] = existing_group_names[key]
        else:
            vault["groups"].append(g)
            existing_group_names[key] = g["id"]
            group_remap[g["id"]] = g["id"]
            added_groups += 1

    existing_hosts = {
        (h.get("label", "").lower(), h.get("hostname", "").lower(), int(h.get("port", 22)), h.get("username", "").lower())
        for h in vault["hosts"]
    }
    added_hosts = 0
    for h in hosts:
        if h.get("groupId") in group_remap:
            h["groupId"] = group_remap[h["groupId"]]
        sig = (h["label"].lower(), h["hostname"].lower(), int(h["port"]), h["username"].lower())
        if sig not in existing_hosts:
            vault["hosts"].append(h)
            existing_hosts.add(sig)
            added_hosts += 1

    existing_snippets = {s.get("command", "").strip() for s in vault["snippets"]}
    added_snippets = 0
    for s in snippets:
        cmd_sig = s["command"].strip()
        if cmd_sig and cmd_sig not in existing_snippets:
            vault["snippets"].append(s)
            existing_snippets.add(cmd_sig)
            added_snippets += 1

    return added_groups, added_hosts, added_snippets


def main() -> int:
    parser = argparse.ArgumentParser(description="Import Termius export (JSON or ssh_config) into TermFlow vault.")
    parser.add_argument("input_path", help="Path to exported Termius export.json, snippets.json, or ssh_config file")
    parser.add_argument("--vault", default=str(default_vault_path()), help="Target TermFlow vault.json path")
    parser.add_argument("--replace-samples", action="store_true", help="Replace existing sample hosts/snippets instead of merging")
    args = parser.parse_args()

    src = Path(args.input_path).expanduser()
    if not src.exists():
        print(f"Error: file not found: {src}", file=sys.stderr)
        return 1

    text = src.read_text(encoding="utf-8")
    groups: list[dict[str, Any]] = []
    hosts: list[dict[str, Any]] = []
    snippets: list[dict[str, Any]] = []

    if src.suffix.lower() == ".json":
        payload = json.loads(text)
        groups, hosts, snippets = parse_termius_json(payload)
    else:
        try:
            payload = json.loads(text)
            groups, hosts, snippets = parse_termius_json(payload)
        except json.JSONDecodeError:
            hosts = parse_ssh_config(text)

    if args.replace_samples and not groups and not hosts and not snippets:
        print(
            "Error: no groups, hosts, or snippets were parsed from input; refusing to modify vault with --replace-samples.",
            file=sys.stderr,
        )
        return 1

    vault_path = Path(args.vault).expanduser()
    vault = load_vault(vault_path)
    ag, ah, asn = merge_into_vault(vault, groups, hosts, snippets, replace_samples=args.replace_samples)
    save_vault_atomic(vault_path, vault)

    print(f"Imported into {vault_path}: +{ag} groups, +{ah} hosts, +{asn} snippets")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
