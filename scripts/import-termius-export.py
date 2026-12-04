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
import fnmatch
import json
import os
import re
import shutil
import sys
import tempfile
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


def _safe_str(value: Any, default: str = "") -> str:
    if value is None:
        return default
    return str(value)


def _safe_int(value: Any, default: int) -> int:
    if value is None or isinstance(value, bool):
        return default
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _first_present(mapping: dict[str, Any], *keys: str) -> Any:
    for key in keys:
        if key in mapping and mapping[key] is not None:
            return mapping[key]
    return None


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
            "fontFamily": "SF Mono",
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
    if not isinstance(data, dict):
        raise ValueError(f"Invalid vault JSON root in {vault_path}: expected object")
    base = default_vault_structure()
    for list_key in ("groups", "hosts", "keys", "snippets", "portForwards"):
        val = data.get(list_key)
        if not isinstance(val, list):
            data[list_key] = []
    if data.get("schemaVersion") is None:
        data["schemaVersion"] = base["schemaVersion"]
    raw_settings = data.get("settings")
    if not isinstance(raw_settings, dict):
        data["settings"] = dict(base["settings"])
    else:
        for sk, sv in base["settings"].items():
            if raw_settings.get(sk) is None:
                raw_settings[sk] = sv
    return data


def save_vault_atomic(vault_path: Path, data: dict[str, Any]) -> None:
    vault_path.parent.mkdir(parents=True, exist_ok=True)
    if vault_path.exists():
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S-%f")
        backup = vault_path.with_name(f"vault.backup-{stamp}.json")
        if backup.exists():
            backup = vault_path.with_name(f"vault.backup-{stamp}-{uuid.uuid4().hex[:8]}.json")
        shutil.copy2(vault_path, backup)
        os.chmod(backup, 0o600)
    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=str(vault_path.parent),
            prefix=f".{vault_path.name}.tmp-",
            delete=False,
        ) as fh:
            tmp_path = Path(fh.name)
            os.chmod(tmp_path, 0o600)
            json.dump(data, fh, ensure_ascii=False, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, vault_path)
        os.chmod(vault_path, 0o600)
        tmp_path = None
    finally:
        if tmp_path is not None and tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass


def _strip_ssh_comment(line: str) -> str:
    quote: str | None = None
    for idx, ch in enumerate(line):
        if ch in ('"', "'"):
            if quote is None:
                quote = ch
            elif quote == ch:
                quote = None
        elif ch == "#" and quote is None:
            return line[:idx]
    return line


def _unquote_ssh_value(val: str) -> str:
    s = val.strip()
    if len(s) >= 2 and ((s[0] == '"' and s[-1] == '"') or (s[0] == "'" and s[-1] == "'")):
        return s[1:-1]
    return s


def _split_ssh_tokens(val: str) -> list[str]:
    tokens: list[str] = []
    current: list[str] = []
    quote: str | None = None
    for ch in val:
        if ch in ('"', "'"):
            if quote is None:
                quote = ch
                continue
            if quote == ch:
                quote = None
                continue
        if quote is None and ch.isspace():
            if current:
                tokens.append("".join(current))
                current = []
        else:
            current.append(ch)
    if current:
        tokens.append("".join(current))
    return tokens


def _expand_ssh_path(val: str) -> str:
    if val == "%d":
        return str(Path.home())
    if val.startswith("%d/"):
        return str(Path.home() / val[3:])
    return str(Path(val).expanduser())


def _ssh_section_matches_host(patterns: list[str], host: str) -> bool:
    matched = False
    for pat in patterns:
        if pat.startswith("!"):
            if fnmatch.fnmatchcase(host, pat[1:]):
                return False
        elif fnmatch.fnmatchcase(host, pat):
            matched = True
    return matched


def parse_ssh_config(text: str) -> list[dict[str, Any]]:
    sections: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    in_match = False

    for raw_line in text.splitlines():
        line = _strip_ssh_comment(raw_line).strip()
        if not line:
            continue
        m = re.match(r"^([A-Za-z0-9_-]+)\s*(?:=\s*|\s+)(.+)$", line)
        if not m:
            continue
        key, raw_val = m.group(1).lower(), m.group(2).strip()
        if key == "match":
            in_match = True
            current = None
            continue
        if key == "host":
            in_match = False
            patterns = [p for p in _split_ssh_tokens(raw_val) if p]
            if not patterns:
                current = None
                continue
            current = {"patterns": patterns, "options": {}}
            sections.append(current)
            continue
        if key == "include":
            continue
        if in_match or current is None:
            continue
        val = _unquote_ssh_value(raw_val)
        opts = current["options"]
        if key not in opts:
            opts[key] = val

    wildcard_sections = [
        sec for sec in sections if any("*" in p or "?" in p for p in sec["patterns"])
    ]

    now = iso_now()
    pending: list[tuple[dict[str, Any], str | None]] = []
    alias_to_id: dict[str, str] = {}

    for sec in sections:
        for pattern in sec["patterns"]:
            if "*" in pattern or "?" in pattern or pattern.startswith("!"):
                continue
            if pattern in alias_to_id:
                continue

            def opt(k: str) -> str | None:
                if k in sec["options"]:
                    return sec["options"][k]
                for wsec in wildcard_sections:
                    if _ssh_section_matches_host(wsec["patterns"], pattern) and k in wsec["options"]:
                        return wsec["options"][k]
                return None

            hostname = opt("hostname") or pattern
            username = opt("user") or os.environ.get("USER", "root")
            port_val = _safe_int(opt("port"), 22)
            port = port_val if 1 <= port_val <= 65535 else 22
            keepalive_val = _safe_int(opt("serveraliveinterval"), 30)
            keepalive = keepalive_val if keepalive_val >= 0 else 30
            comp_str = _safe_str(opt("compression")).lower()
            compression = comp_str in ("yes", "true", "1")
            raw_ident = opt("identityfile")
            identity_file = (
                _expand_ssh_path(raw_ident)
                if raw_ident and raw_ident.strip().lower() != "none"
                else None
            )
            auth_method = "privateKey" if identity_file else "sshAgent"
            notes = ["Imported from SSH config"]
            if identity_file:
                notes.append(f"IdentityFile: {identity_file}")

            host_id = str(uuid.uuid4()).upper()
            alias_to_id[pattern] = host_id
            host_obj: dict[str, Any] = {
                "id": host_id,
                "label": pattern,
                "hostname": hostname,
                "port": port,
                "username": username,
                "authMethod": auth_method,
                "tags": ["termius-import"],
                "keepAliveSeconds": keepalive,
                "compression": compression,
                "isFavorite": False,
                "notes": "\n".join(notes),
                "createdAt": now,
                "updatedAt": now,
            }
            pending.append((host_obj, opt("proxyjump")))

    hosts: list[dict[str, Any]] = []
    for host_obj, raw_jump in pending:
        jump = _safe_str(raw_jump).strip()
        if jump and jump.lower() != "none":
            hops = [h.strip() for h in jump.split(",") if h.strip()]
            if len(hops) == 1 and "%" not in hops[0]:
                target = hops[0].split("@")[-1]
                if target.startswith("[") and "]" in target:
                    target = target[1:target.index("]")]
                elif ":" in target and target.rsplit(":", 1)[1].isdigit():
                    target = target.rsplit(":", 1)[0]
                resolved_id = alias_to_id.get(target)
                if resolved_id == host_obj["id"]:
                    host_obj["notes"] += f"\nProxyJump: {jump} (ignored self-reference)"
                elif resolved_id:
                    host_obj["jumpHostId"] = resolved_id
                else:
                    host_obj["notes"] += f"\nProxyJump: {jump}"
            else:
                host_obj["notes"] += f"\nProxyJump: {jump}"
        hosts.append(host_obj)

    hosts_by_id = {h["id"]: h for h in hosts}
    for start_host in hosts:
        visiting: set[str] = set()
        cur: dict[str, Any] | None = start_host
        while cur is not None and cur.get("jumpHostId"):
            visiting.add(cur["id"])
            jid = cur["jumpHostId"]
            if jid in visiting:
                target_label = hosts_by_id.get(jid, {}).get("label", jid)
                cur.pop("jumpHostId", None)
                cur["notes"] += f"\nProxyJump cycle broken (target: {target_label})"
                break
            cur = hosts_by_id.get(jid)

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
        name = _safe_str(_first_present(g, "label", "name")).strip()
        if not name:
            continue
        new_id = str(uuid.uuid4()).upper()
        raw_old_id = _first_present(g, "id", "uid")
        old_id_key = _norm_id(raw_old_id) if raw_old_id is not None else _norm_id(name)
        group_id_map[old_id_key] = new_id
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
        hostname = _safe_str(_first_present(h, "address", "hostname", "host")).strip()
        if not hostname:
            continue
        entry = _make_host(h, now)
        raw_gid = _first_present(h, "group_id", "groupId", "group")
        gid_key = _norm_id(raw_gid)
        if raw_gid is not None and gid_key in group_id_map:
            entry["groupId"] = group_id_map[gid_key]
        hosts.append(entry)

    # Snippets
    raw_snippets = payload.get("snippets") or payload.get("scripts") or payload.get("commands") or []
    if isinstance(raw_snippets, dict):
        raw_snippets = list(raw_snippets.values())
    for s in raw_snippets:
        if not isinstance(s, dict):
            continue
        cmd = _safe_str(_first_present(s, "script", "command", "content", "body")).strip()
        if not cmd:
            continue
        snippets.append(_make_snippet(s, cmd, now))

    return groups, hosts, snippets


def _make_host(h: dict[str, Any], now: str) -> dict[str, Any]:
    hostname = _safe_str(_first_present(h, "address", "hostname", "host")).strip()
    label = _safe_str(_first_present(h, "label", "name", "alias"), hostname).strip() or hostname
    ssh_cfg = h.get("ssh_config") if isinstance(h.get("ssh_config"), dict) else {}
    username = (
        _safe_str(
            _first_present(h, "username", "user")
            or _first_present(ssh_cfg, "username", "user")
            or "root"
        ).strip()
        or "root"
    )
    port_raw = _first_present(h, "port")
    if port_raw is None:
        port_raw = _first_present(ssh_cfg, "port")
    port = _safe_int(port_raw, 22)
    if not (1 <= port <= 65535):
        port = 22
    tags_raw = h.get("tags") or []
    tags = [_safe_str(t).strip() for t in tags_raw if _safe_str(t).strip()] if isinstance(tags_raw, list) else []
    if "termius" not in [t.lower() for t in tags]:
        tags.append("termius")
    startup = _first_present(h, "startup_snippet", "startupSnippet")
    startup_str = _safe_str(startup).strip() or None
    notes = _safe_str(_first_present(h, "notes", "comment"), "Imported from Termius")
    return {
        "id": str(uuid.uuid4()).upper(),
        "label": label,
        "hostname": hostname,
        "port": port,
        "username": username,
        "authMethod": "sshAgent",
        "tags": tags,
        "startupSnippet": startup_str,
        "keepAliveSeconds": 30,
        "compression": False,
        "isFavorite": bool(h.get("isFavorite") or h.get("pinned") or False),
        "notes": notes,
        "createdAt": now,
        "updatedAt": now,
    }


def _make_snippet(s: dict[str, Any], cmd: str, now: str) -> dict[str, Any]:
    first_line = cmd.splitlines()[0][:48] if cmd.splitlines() else cmd[:48]
    label = _safe_str(_first_present(s, "label", "name", "title"), first_line).strip() or first_line
    category = _safe_str(_first_present(s, "category", "package", "folder"), "Termius").strip() or "Termius"
    sub_category = _safe_str(_first_present(s, "subCategory", "sub_category")).strip() or None
    tags_raw = s.get("tags") or []
    tags = [_safe_str(t).strip() for t in tags_raw if _safe_str(t).strip()] if isinstance(tags_raw, list) else []
    payload: dict[str, Any] = {
        "id": str(uuid.uuid4()).upper(),
        "label": label,
        "command": cmd,
        "category": category,
        "tags": tags,
        "autoExecute": bool(s.get("autoExecute", True)) if s.get("autoExecute") is not None else True,
        "usageCount": max(0, _safe_int(s.get("usageCount"), 0)),
        "createdAt": now,
        "updatedAt": now,
    }
    if sub_category:
        payload["subCategory"] = sub_category
    return payload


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

        existing_hosts_list = [h for h in (vault.get("hosts") or []) if isinstance(h, dict)]
        existing_groups_list = [g for g in (vault.get("groups") or []) if isinstance(g, dict)]
        existing_snippets_list = [s for s in (vault.get("snippets") or []) if isinstance(s, dict)]
        existing_pf_list = [pf for pf in (vault.get("portForwards") or []) if isinstance(pf, dict)]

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
        surviving_snippets = [
            s for s in existing_snippets_list if _norm_id(s.get("id")) not in SAMPLE_SNIPPET_IDS
        ]
        removed_sample_host_ids = SAMPLE_HOST_IDS - protected_sample_host_ids
        removed_sample_group_ids = SAMPLE_GROUP_IDS - protected_sample_group_ids
        for snip in surviving_snippets:
            scope = snip.get("scope")
            if isinstance(scope, dict):
                for key in ("includedHostIds", "excludedHostIds"):
                    arr = scope.get(key)
                    if isinstance(arr, list):
                        scope[key] = [item for item in arr if _norm_id(item) not in removed_sample_host_ids]
                for key in ("includedGroupIds", "excludedGroupIds"):
                    arr = scope.get(key)
                    if isinstance(arr, list):
                        scope[key] = [item for item in arr if _norm_id(item) not in removed_sample_group_ids]

        vault["hosts"] = kept_hosts
        vault["snippets"] = surviving_snippets
        # Remove sample portForwards (including those pointing to removed sample hosts) while preserving all user portForwards.
        vault["portForwards"] = user_port_forwards
        # Preserve vault["keys"] untouched.

    vault["groups"] = [g for g in (vault.get("groups") or []) if isinstance(g, dict)]
    vault["hosts"] = [h for h in (vault.get("hosts") or []) if isinstance(h, dict)]
    vault["snippets"] = [s for s in (vault.get("snippets") or []) if isinstance(s, dict)]

    existing_group_names = {
        _safe_str(g.get("name")).lower(): g["id"]
        for g in vault["groups"]
        if g.get("id") is not None
    }
    added_groups = 0
    group_remap: dict[str, str] = {}
    for g in groups:
        key = _safe_str(g.get("name")).lower()
        if key in existing_group_names:
            group_remap[g["id"]] = existing_group_names[key]
        else:
            vault["groups"].append(g)
            existing_group_names[key] = g["id"]
            group_remap[g["id"]] = g["id"]
            added_groups += 1

    existing_hosts = {
        (
            _safe_str(h.get("label")).lower(),
            _safe_str(h.get("hostname")).lower(),
            _safe_int(h.get("port"), 22),
            _safe_str(h.get("username")).lower(),
        )
        for h in vault["hosts"]
    }
    added_hosts = 0
    for h in hosts:
        if h.get("groupId") in group_remap:
            h["groupId"] = group_remap[h["groupId"]]
        sig = (
            _safe_str(h.get("label")).lower(),
            _safe_str(h.get("hostname")).lower(),
            _safe_int(h.get("port"), 22),
            _safe_str(h.get("username")).lower(),
        )
        if sig not in existing_hosts:
            vault["hosts"].append(h)
            existing_hosts.add(sig)
            added_hosts += 1

    existing_snippets = {_safe_str(s.get("command")).strip() for s in vault["snippets"]}
    added_snippets = 0
    for s in snippets:
        cmd_sig = _safe_str(s.get("command")).strip()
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

    try:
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
    except (OSError, UnicodeDecodeError, json.JSONDecodeError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(f"Imported into {vault_path}: +{ag} groups, +{ah} hosts, +{asn} snippets")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
