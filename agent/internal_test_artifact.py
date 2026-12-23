"""Protected internal ``main-dev`` client artifact builder."""

from __future__ import annotations

import ast
import datetime as _dt
import base64
import hashlib
import io
import json
import marshal
import os
import re
import subprocess
import tarfile
import time
import zlib
from pathlib import Path

MAIN_DEV_ARCHIVE_REL_PATH = "releases/main-dev/deng-tool-rejoin-main-dev.tar.gz"
TEST_LATEST2_ARCHIVE_REL_PATH = "releases/test-latest2/deng-tool-rejoin-test-latest2.tar.gz"

_CLIENT_SOURCE_DIR = "agent"
_PROTECTED_BUNDLE = "agent/.deng_runtime.bin"
_MANIFEST_NAME = "RELEASE-MANIFEST.json"
_MANIFEST_SIG_NAME = "RELEASE-MANIFEST.sig"
_ALLOWED_ARTIFACT_PATHS = frozenset(
    {
        "BUILD-INFO.json",
        _MANIFEST_NAME,
        _MANIFEST_SIG_NAME,
        _PROTECTED_BUNDLE,
        ".deng_build.json",
        "agent/__init__.py",
        "agent/_protected_runtime.py",
        "agent/deng_tool_rejoin.py",
        "agent/install_verify_standalone.py",
        "agent/version_standalone.py",
        "tools/boot_probe.py",
    }
)
# Minimum plain-source modules required for Termux source-mode startup.
_SOURCE_RUNTIME_REQUIRED = frozenset(
    {
        "agent/commands.py",
        "agent/supervisor.py",
        "agent/roblox_presence.py",
        "agent/launcher.py",
        "agent/deng_tool_rejoin.py",
    }
)
_CLIENT_PROTOCOL = 2
_MIN_SERVER_PROTOCOL = 2
_SIGNING_KEY_ENV = "DENG_REJOIN_MANIFEST_SIGNING_KEY_PEM"
_SIGNING_KEY_REL = Path("data") / "rejoin_manifest_signing_key.pem"

_RAW_RUNTIME_FILES = {
    "agent/__init__.py": '''__all__ = ["__version__"]\n__version__ = {package_version!r}\n''',
    "agent/_protected_runtime.py": r'''from __future__ import annotations
import base64, hashlib, importlib.abc, importlib.machinery, json, marshal, sys, zlib
from pathlib import Path
_N={public_n}
_E={public_e}
_FALLBACK_INSTALL_ENDPOINT={fallback_install_endpoint!r}
_MINP=2
_B=None
class IntegrityError(RuntimeError): pass
class _L(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    def find_spec(self, fullname, path=None, target=None):
        if fullname in _m():
            return importlib.machinery.ModuleSpec(fullname, self, origin=_o(fullname))
        return None
    def create_module(self, spec):
        return None
    def exec_module(self, module):
        code=_m()[module.__name__]
        module.__file__=_o(module.__name__)
        module.__loader__=self
        module.__package__=module.__name__.rpartition(".")[0]
        exec(code, module.__dict__)
def _o(fullname):
    return str(Path(__file__).resolve().parent.parent / (fullname.replace(".","/")+".py"))
def _repair_cmd(root):
    base="https://dengrejoin.com"; endpoint=""
    try:
        raw=(root/".installed-build.json").read_text(encoding="utf-8", errors="replace")
        meta=json.loads(raw)
        base=str(meta.get("install_api") or base).strip().rstrip("/") or base
        endpoint=str(meta.get("installer_url") or "").strip()
        if endpoint.startswith(base):
            return "curl -fsSL "+endpoint+" -o install.sh && bash install.sh"
    except Exception:
        pass
    try:
        line=(root/".install_api").read_text(encoding="utf-8", errors="replace").strip().splitlines()[0].strip()
        if line:
            base=line.rstrip("/")
    except Exception:
        pass
    try:
        version=(root/".install_version").read_text(encoding="utf-8", errors="replace").strip().splitlines()[0].strip()
    except Exception:
        version=""
    if version and version!="main-dev":
        endpoint=base+"/install/"+version
    elif _FALLBACK_INSTALL_ENDPOINT:
        endpoint=base+_FALLBACK_INSTALL_ENDPOINT
    else:
        endpoint=base+"/install/"+("test"+"/latest")
    return "curl -fsSL "+endpoint+" -o install.sh && bash install.sh"
def _err():
    root=Path(__file__).resolve().parent.parent
    sys.stderr.write("[!] DENG Tool: Rejoin integrity check failed.\n[!] Your installation may be incomplete, outdated, or modified.\n[*] Please reinstall using the official command:\n"+_repair_cmd(root)+"\n")
def _b64u(x):
    return base64.urlsafe_b64decode(x.encode()+b"="*((4-len(x)%4)%4))
def _canon(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
def _rsav(sig, msg):
    k=(_N.bit_length()+7)//8
    if len(sig)!=k: return False
    em=pow(int.from_bytes(sig,"big"),_E,_N).to_bytes(k,"big")
    di=bytes.fromhex("3031300d060960864801650304020105000420")+hashlib.sha256(msg).digest()
    return em==b"\x00\x01"+b"\xff"*(k-len(di)-3)+b"\x00"+di
def _verify():
    root=Path(__file__).resolve().parent.parent
    mp=root/"RELEASE-MANIFEST.json"; sp=root/"RELEASE-MANIFEST.sig"
    try:
        m=json.loads(mp.read_text(encoding="utf-8"))
        sig=json.loads(sp.read_text(encoding="utf-8"))
        if m.get("project")!="deng-tool-rejoin" or int(m.get("client_protocol") or 0)<_MINP:
            raise IntegrityError()
        if sig.get("algorithm")!="RS256" or not _rsav(_b64u(sig.get("signature","")), _canon(m)):
            raise IntegrityError()
        for item in m.get("files", []):
            p=str(item.get("path") or "")
            if not p or p.startswith("/") or ".." in p.replace("\\","/").split("/"):
                raise IntegrityError()
            raw=(root/p).read_bytes()
            if len(raw)!=int(item.get("size", -1)) or hashlib.sha256(raw).hexdigest()!=item.get("sha256"):
                raise IntegrityError()
    except Exception:
        _err()
        raise SystemExit(126)
def _m():
    global _B
    if _B is None:
        _verify()
        p=Path(__file__).with_name(".deng_runtime.bin")
        _B=marshal.loads(zlib.decompress(p.read_bytes()))
    return _B
def install():
    if not any(isinstance(x,_L) for x in sys.meta_path):
        sys.meta_path.insert(0,_L())
''',
}

_SERVER_ONLY_MODULES = frozenset(
    {
        "agent/bootstrap_installer.py",
        "agent/deferred_bundle_install.py",
        "agent/dev_probe_store.py",
        "agent/install_internal_access.py",
        "agent/install_registry.py",
        "agent/install_signing.py",
        "agent/internal_test_artifact.py",
        "agent/key_stats_format.py",
        "agent/keygen.py",
        "agent/license_key_export.py",
        "agent/license_owner_recovery.py",
        "agent/license_panel.py",
        "agent/license_store.py",
        "agent/rejoin_versions.py",
    }
)

_CLIENT_ONLY_MODULES = frozenset(
    {
        "agent/deng_tool_rejoin.py",
        "agent/__init__.py",
        "agent/_protected_runtime.py",
        "agent/install_verify_standalone.py",
        "agent/version_standalone.py",
        "tools/boot_probe.py",
    }
)

_FORBIDDEN_PATH_SEGMENTS = frozenset(
    {
        ".git",
        ".github",
        "__pycache__",
        "backups",
        "bot",
        "data",
        "docs",
        "examples",
        "logs",
        "migrations",
        "node_modules",
        "scripts",
        "server",
        "site",
        "tests",
    }
)

_FORBIDDEN_STRING_MARKERS = (
    "DISCORD_TOKEN",
    "BOT_TOKEN",
    "SUPABASE_SERVICE_ROLE",
    "SERVICE_ROLE",
    "SUPABASE_URL",
    "DATABASE_URL",
    "AD_RETURN_SIGNING_SECRET",
    "LOOTLABS_API_TOKEN",
    "LINKVERTISE_SECRET",
    "CLIENT_SECRET",
    "PRIVATE_KEY",
    "CLOUDFLARE",
    "process.env",
    "ecosystem.config",
    "generate_license_key",
    "create_key_in_db",
    "license_panel",
    "reset HWID admin",
    "use Reset HWID",
    "Open DENG Tool: Rejoin Panel and use Reset HWID",
)

_LICENSE_GATE_REQUIRED_STRINGS = (
    "already bound to another device",
    "Enter license key:",
    "1. Enter Different Key",
    "License check timed out",
)

_USER_FACING_FORBIDDEN_STRINGS = (
    "use Reset HWID",
    "Open DENG Tool: Rejoin Panel and use Reset HWID",
)

_SKIP_DIR_NAMES = frozenset(
    {
        ".git",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        "node_modules",
        "htmlcov",
        ".idea",
        ".vscode",
        ".cursor",
        "logs",
        "run",
        "backups",
        "launcher",
        "dist",
        "build",
        ".egg-info",
    }
)

_SENSITIVE_MARKERS = ("token", "secret", "password", "credential", "cookie", "session")


def path_should_exclude(rel_posix: str) -> bool:
    """Return True if *rel_posix* must not appear in the internal test tarball."""
    lower = rel_posix.strip().lower().replace("\\", "/")
    if not lower or lower.startswith("../"):
        return True
    parts = lower.split("/")
    # Junk / secrets-by-location
    if parts[0] in {"data", "tests"}:
        return True
    if lower == ".env" or lower.endswith("/.env"):
        return True
    if lower.endswith((".db", ".sqlite", ".sqlite3")):
        return True
    for p in parts:
        pl = p.lower()
        if p in _SKIP_DIR_NAMES or (p.startswith(".") and pl != ".env.example"):
            return True
        if pl == ".env.example":
            return True
        if pl.endswith(".pyc") or pl.endswith(".pyo"):
            return True
        for m in _SENSITIVE_MARKERS:
            if m in pl:
                return True
    # Root-only junk Filenames
    if lower.endswith(
        (
            ".pid",
            ".sock",
            "pm2-out.log",
            "pm2-error.log",
            "ecosystem.config.js.map",
        )
    ):
        return True
    return False


def expected_artifact_paths(client_rels: list[str]) -> frozenset[str]:
    """Full tarball path set: infrastructure files plus shipped source modules."""
    return _ALLOWED_ARTIFACT_PATHS | frozenset(client_rels)


def _client_source_text(rel: str, path: Path) -> str:
    """Return client source sanitized the same way as the protected bundle."""
    text = path.read_text(encoding="utf-8")
    return _client_source_for_compile(rel, text)


def iter_internal_test_pack_files(repo_root: Path) -> list[tuple[str, Path]]:
    """Sorted client source files compiled into the protected runtime bundle."""
    repo_root = repo_root.resolve()
    out: list[tuple[str, Path]] = []

    base = repo_root / _CLIENT_SOURCE_DIR
    if not base.is_dir():
        return []
    for path in base.rglob("*.py"):
        if path.is_dir():
            continue
        try:
            rel = path.relative_to(repo_root).as_posix()
        except ValueError:
            continue
        if rel in _SERVER_ONLY_MODULES or rel in _CLIENT_ONLY_MODULES:
            continue
        if path_should_exclude(rel):
            continue
        out.append((rel, path))

    out.sort(key=lambda x: x[0])
    return out


def _strip_docstrings(tree: ast.AST) -> ast.AST:
    for node in ast.walk(tree):
        body = getattr(node, "body", None)
        if (
            isinstance(body, list)
            and body
            and isinstance(body[0], ast.Expr)
            and isinstance(getattr(body[0], "value", None), ast.Constant)
            and isinstance(body[0].value.value, str)
        ):
            body.pop(0)
        if isinstance(body, list) and not body and not isinstance(node, ast.Module):
            body.append(ast.Pass())
    ast.fix_missing_locations(tree)
    return tree


def _client_source_for_compile(rel: str, text: str) -> str:
    if rel == "agent/build_info.py":
        text = re.sub(
            r"\ndef _module_file_path\(modname: str\) -> str \| None:\n(?:    .*\n)+?(?=\ndef _hash_file)",
            '\ndef _module_file_path(modname: str) -> str | None:\n    import importlib.util\n    try:\n        spec = importlib.util.find_spec(modname)\n        if spec is None:\n            return None\n        origin = getattr(spec, "origin", None) or ""\n        if origin and origin != "<deng-protected>":\n            return origin\n        if modname.startswith("agent."):\n            return str(INSTALL_ROOT / (modname.replace(".", "/") + ".py"))\n        return origin or None\n    except Exception:\n        return None\n\n',
            text,
            count=1,
        )
        text = re.sub(
            r"sv_src = Path\(sv_path\)\.read_text\(encoding=\"utf-8\", errors=\"replace\"\)",
            lambda _m: 'sv_src = "" if "agent/supervisor.py" in sv_path.replace("\\\\", "/") else Path(sv_path).read_text(encoding="utf-8", errors="replace")',
            text,
        )
    if rel == "agent/license.py":
        text = re.sub(
            r"\ndef generate_license_key\(\) -> str:\n(?:    .*\n)+?\n(?=# ── Normalization)",
            "\ndef generate_license_key() -> str:\n    raise RuntimeError(\"server-only\")\n\n",
            text,
            count=1,
        )
    if rel == "agent/keystore.py":
        for name in (
            "generate_key",
            "create_key_in_db",
            "revoke_key_in_db",
            "list_keys_in_db",
            "unbind_key",
        ):
            text = re.sub(
                rf"\ndef {name}\([^)]*\)(?: -> [^:]+)?:\n(?:    .*\n)+?(?=\ndef |\n# ──|\Z)",
                f"\ndef {name}(*_args, **_kwargs):\n    raise RuntimeError(\"server-only\")\n",
                text,
                count=1,
            )
    return text


def _module_name_from_rel(rel: str) -> str:
    return rel[:-3].replace("/", ".")


def _compile_client_bundle(pairs: list[tuple[str, Path]]) -> bytes:
    modules: dict[str, object] = {}
    for rel, path in pairs:
        text = _client_source_for_compile(rel, path.read_text(encoding="utf-8"))
        tree = _strip_docstrings(ast.parse(text, filename=f"<deng-protected>/{rel}"))
        modules[_module_name_from_rel(rel)] = compile(
            tree,
            f"<deng-protected>/{rel}",
            "exec",
            optimize=2,
        )
    return zlib.compress(marshal.dumps(modules), level=9)


def _git_commit_short(repo_root: Path) -> str:
    """Best-effort: ``git rev-parse --short=12 HEAD`` from the repo.

    Returns empty string if git is unavailable or the directory is not a repo.
    """
    try:
        res = subprocess.run(
            ["git", "rev-parse", "--short=12", "HEAD"],
            cwd=str(repo_root),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
        sha = res.stdout.strip()
        return sha if res.returncode == 0 and sha else ""
    except Exception:  # noqa: BLE001
        return ""


def _make_build_info_bytes(
    repo_root: Path,
    *,
    channel: str = "main-dev",
    version: str = "main-dev",
    source_version: str = "",
) -> bytes:
    """Render the BUILD-INFO.json payload embedded into the tarball.

    The hash of the tarball itself is computed AFTER write, so it's added
    to ``.installed-build.json`` at install time, not here.  This file
    carries the parts the runtime cannot otherwise discover: git commit
    hash, build time, channel, and a unique probe_id for this build.
    """
    import hashlib

    commit = _git_commit_short(repo_root)
    built_at_iso = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    built_at_unix = int(time.time())
    # probe_id: short stable ID that uniquely identifies this build.
    # Derived from commit + timestamp so it differs even for same-commit rebuilds.
    probe_seed = f"{commit}{built_at_unix}{channel}{version}"
    probe_id = "p-" + hashlib.sha256(probe_seed.encode()).hexdigest()[:16]
    info = {
        "channel": channel,
        "version": version,
        "git_commit": commit,
        "built_at_iso": built_at_iso,
        "built_at_unix": built_at_unix,
        "product": "DENG Tool: Rejoin",
        "artifact_format_version": 3,
        "protection": "protected-bytecode-bundle",
        "probe_id": probe_id,
    }
    if source_version:
        info["source_version"] = str(source_version).strip()
    return json.dumps(info, indent=2, sort_keys=True).encode("utf-8")


def _sha256_bytes(raw: bytes) -> str:
    return hashlib.sha256(raw).hexdigest()


def _canonical_json_bytes(payload: dict) -> bytes:
    return json.dumps(
        payload,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode("utf-8")


def _load_or_create_signing_key(repo_root: Path):
    try:
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import rsa
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError("cryptography is required to sign release manifests") from exc

    raw = os.environ.get(_SIGNING_KEY_ENV, "").strip().encode("utf-8")
    key_path = repo_root / _SIGNING_KEY_REL
    if not raw:
        if key_path.exists():
            raw = key_path.read_bytes()
        else:
            key_path.parent.mkdir(parents=True, exist_ok=True)
            key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
            raw = key.private_bytes(
                encoding=serialization.Encoding.PEM,
                format=serialization.PrivateFormat.PKCS8,
                encryption_algorithm=serialization.NoEncryption(),
            )
            key_path.write_bytes(raw)
            try:
                key_path.chmod(0o600)
            except OSError:
                pass
    return serialization.load_pem_private_key(raw, password=None)


def _public_numbers(signing_key) -> tuple[int, int]:
    nums = signing_key.public_key().public_numbers()
    return int(nums.n), int(nums.e)


def _render_raw_runtime_files(
    signing_key,
    *,
    repo_root: Path,
    fallback_install_endpoint: str = "/install/test/latest",
    package_version: str = "1.0.0",
) -> dict[str, str]:
    public_n, public_e = _public_numbers(signing_key)
    rendered = dict(_RAW_RUNTIME_FILES)
    rendered["agent/__init__.py"] = rendered["agent/__init__.py"].format(
        package_version=package_version.lstrip("v"),
    )
    rendered["agent/_protected_runtime.py"] = rendered["agent/_protected_runtime.py"].format(
        public_n=public_n,
        public_e=public_e,
        fallback_install_endpoint=fallback_install_endpoint,
    )
    entrypoint = repo_root / "agent" / "deng_tool_rejoin.py"
    if not entrypoint.is_file():
        raise RuntimeError("agent/deng_tool_rejoin.py is required for protected artifacts")
    rendered["agent/deng_tool_rejoin.py"] = entrypoint.read_text(encoding="utf-8")
    return rendered


def _make_deng_build_json_bytes(
    build_info: dict,
    *,
    version: str,
    channel: str,
    artifact_sha: str = "",
) -> bytes:
    payload = {
        "version": version,
        "channel": channel,
        "artifact_sha": artifact_sha,
        "build_id": str(build_info.get("probe_id") or ""),
        "build_time": str(build_info.get("built_at_iso") or ""),
        "git_commit": str(build_info.get("git_commit") or ""),
    }
    return (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")


def _make_release_manifest_bytes(
    entries: dict[str, bytes | str],
    *,
    build_info: dict,
    version: str = "main-dev",
    artifact_sha256: str | None = None,
) -> bytes:
    def raw_bytes(data: bytes | str) -> bytes:
        return data.encode("utf-8") if isinstance(data, str) else data

    payload = {
        "project": "deng-tool-rejoin",
        "product": "DENG Tool: Rejoin",
        "version": version,
        "build_id": str(build_info.get("probe_id") or ""),
        "artifact_sha256": artifact_sha256,
        "created_at": str(build_info.get("built_at_iso") or ""),
        "client_protocol": _CLIENT_PROTOCOL,
        "min_server_protocol": _MIN_SERVER_PROTOCOL,
        "artifact_format_version": 3,
        "protection": "protected-bytecode-bundle",
        "allowed_top_level": ["agent", "BUILD-INFO.json", _MANIFEST_NAME, _MANIFEST_SIG_NAME],
        "files": [
            {
                "path": name,
                "sha256": _sha256_bytes(raw_bytes(data)),
                "size": len(raw_bytes(data)),
            }
            for name, data in sorted(entries.items())
        ],
    }
    return _canonical_json_bytes(payload)


def _sign_manifest(signing_key, manifest_bytes: bytes) -> bytes:
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import padding

    sig = signing_key.sign(manifest_bytes, padding.PKCS1v15(), hashes.SHA256())
    payload = {
        "algorithm": "RS256",
        "key": "deng-rejoin-manifest-v1",
        "signature": base64.urlsafe_b64encode(sig).decode("ascii").rstrip("="),
    }
    return _canonical_json_bytes(payload)


def _tar_bytes(entries: dict[str, bytes | str]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=9) as tf:
        for arcname, data in sorted(entries.items()):
            ti = tarfile.TarInfo(name=arcname)
            raw = data.encode("utf-8") if isinstance(data, str) else data
            ti.size = len(raw)
            ti.mtime = int(time.time())
            ti.mode = 0o755 if arcname.endswith("deng_tool_rejoin.py") else 0o644
            tf.addfile(ti, io.BytesIO(raw))
    return buf.getvalue()


def build_internal_test_tarball(
    repo_root: Path,
    output_tar_gz: Path,
    *,
    channel: str = "main-dev",
    version: str = "main-dev",
    source_version: str = "",
) -> str:
    """Write gzip tarball and return lowercase SHA-256 hex digest of the file.

    Also embeds a top-level ``BUILD-INFO.json`` with git commit + build time
    so the runtime can prove what build it is even before the installer
    drops ``.installed-build.json``.
    """
    repo_root = repo_root.resolve()
    output_tar_gz = output_tar_gz.resolve()
    output_tar_gz.parent.mkdir(parents=True, exist_ok=True)
    pairs = iter_internal_test_pack_files(repo_root)
    if not pairs:
        raise RuntimeError("No client modules matched protected artifact rules.")

    signing_key = _load_or_create_signing_key(repo_root)
    build_info_bytes = _make_build_info_bytes(
        repo_root,
        channel=channel,
        version=version,
        source_version=source_version,
    )
    build_info = json.loads(build_info_bytes.decode("utf-8"))
    bundle_bytes = _compile_client_bundle(pairs)
    if version == "main-dev":
        fallback_install_endpoint = "/install/test/latest"
    elif version == "test-latest2":
        fallback_install_endpoint = "/install/test/latest2"
    else:
        fallback_install_endpoint = f"/install/{version}"
    entries = _render_raw_runtime_files(
        signing_key,
        repo_root=repo_root,
        fallback_install_endpoint=fallback_install_endpoint,
        package_version=version,
    )
    standalone_verify = repo_root / "agent" / "install_verify_standalone.py"
    if not standalone_verify.is_file():
        raise RuntimeError("agent/install_verify_standalone.py is required for install verification")
    version_standalone = repo_root / "agent" / "version_standalone.py"
    if not version_standalone.is_file():
        raise RuntimeError("agent/version_standalone.py is required for install-safe version output")
    entries["agent/install_verify_standalone.py"] = standalone_verify.read_text(encoding="utf-8")
    entries["agent/version_standalone.py"] = version_standalone.read_text(encoding="utf-8")
    boot_probe = repo_root / "tools" / "boot_probe.py"
    if not boot_probe.is_file():
        raise RuntimeError("tools/boot_probe.py is required for Termux startup diagnostics")
    entries["tools/boot_probe.py"] = boot_probe.read_text(encoding="utf-8")
    client_rels = [rel for rel, _ in pairs]
    for rel, path in pairs:
        entries[rel] = _client_source_text(rel, path)
    expected_paths = expected_artifact_paths(client_rels)
    for required in _SOURCE_RUNTIME_REQUIRED:
        if required not in entries:
            raise RuntimeError(f"source runtime missing required module: {required}")
    entries[_PROTECTED_BUNDLE] = bundle_bytes
    entries["BUILD-INFO.json"] = build_info_bytes
    entries[".deng_build.json"] = _make_deng_build_json_bytes(
        build_info,
        version=version,
        channel=channel,
        artifact_sha="",
    )
    for _ in range(3):
        entries.pop(_MANIFEST_NAME, None)
        entries.pop(_MANIFEST_SIG_NAME, None)
        manifest_bytes = _make_release_manifest_bytes(entries, build_info=build_info, version=version)
        entries[_MANIFEST_NAME] = manifest_bytes
        entries[_MANIFEST_SIG_NAME] = _sign_manifest(signing_key, manifest_bytes)
    raw = _tar_bytes(entries)
    digest = hashlib.sha256(raw).hexdigest()
    entries[".deng_build.json"] = _make_deng_build_json_bytes(
        build_info,
        version=version,
        channel=channel,
        artifact_sha=digest,
    )
    for _ in range(3):
        entries.pop(_MANIFEST_NAME, None)
        entries.pop(_MANIFEST_SIG_NAME, None)
        manifest_bytes = _make_release_manifest_bytes(
            entries,
            build_info=build_info,
            version=version,
            artifact_sha256=digest,
        )
        entries[_MANIFEST_NAME] = manifest_bytes
        entries[_MANIFEST_SIG_NAME] = _sign_manifest(signing_key, manifest_bytes)
    raw = _tar_bytes(entries)
    digest = hashlib.sha256(raw).hexdigest()
    output_tar_gz.write_bytes(raw)
    return digest


def verify_tarball_exclusions(
    tar_bytes: bytes,
    *,
    require_license_gate_strings: bool = False,
    expected_paths: frozenset[str] | None = None,
) -> None:
    """Raise AssertionError if forbidden names appear inside tarball bytes.

    Also asserts the tarball contains a top-level ``BUILD-INFO.json`` so
    every published artifact carries its own build proof.
    """
    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz") as tf:
        names = [n for n in tf.getnames() if n.rstrip("/")]
        file_bytes = {
            n: (tf.extractfile(n).read() if tf.getmember(n).isfile() else b"")
            for n in names
        }
    lowered = [n.lower().replace("\\", "/") for n in names]
    if expected_paths is None:
        manifest = json.loads(file_bytes.get(_MANIFEST_NAME, b"{}").decode("utf-8", errors="replace") or "{}")
        expected_paths = frozenset(str(item.get("path") or "") for item in manifest.get("files", []))
    expected_lower = {p.lower() for p in expected_paths if p}
    expected_lower |= {_MANIFEST_NAME.lower(), _MANIFEST_SIG_NAME.lower()}
    for n in lowered:
        segs = n.split("/")
        assert _FORBIDDEN_PATH_SEGMENTS.isdisjoint(segs), n
        assert not n.endswith(".db"), n
        assert not n.endswith(".sqlite"), n
        assert not n.endswith(".sqlite3"), n
        assert not n.endswith(".pyc"), n
        if n == ".env" or n.endswith("/.env"):
            raise AssertionError(f"unexpected env file in tarball: {n}")
        if n.endswith(".py") and n not in expected_lower:
            raise AssertionError(f"unexpected raw python source in tarball: {n}")
    if "BUILD-INFO.json" not in names:
        raise AssertionError("tarball missing BUILD-INFO.json — build proof is required")
    if _MANIFEST_NAME not in names:
        raise AssertionError("tarball missing RELEASE-MANIFEST.json")
    if _MANIFEST_SIG_NAME not in names:
        raise AssertionError("tarball missing RELEASE-MANIFEST.sig")
    if _PROTECTED_BUNDLE not in names:
        raise AssertionError("tarball missing protected runtime bundle")
    if set(lowered) != expected_lower:
        raise AssertionError(f"unexpected artifact file list: {sorted(names)}")
    for required in _SOURCE_RUNTIME_REQUIRED:
        if required.lower() not in lowered:
            raise AssertionError(f"source runtime missing required module in tarball: {required}")
    marker_scope = [
        file_bytes.get(_PROTECTED_BUNDLE) or file_bytes.get(_PROTECTED_BUNDLE.lower()) or b"",
        file_bytes.get("agent/_protected_runtime.py") or b"",
        file_bytes.get("agent/__init__.py") or b"",
        file_bytes.get("BUILD-INFO.json") or b"",
    ]
    combined = b"\n".join(marker_scope).decode("utf-8", errors="ignore")
    for marker in _FORBIDDEN_STRING_MARKERS:
        if marker in combined:
            raise AssertionError(f"forbidden string marker in tarball: {marker}")
    bundle_raw = file_bytes.get(_PROTECTED_BUNDLE) or file_bytes.get(_PROTECTED_BUNDLE.lower()) or b""
    if bundle_raw:
        try:
            bundle_text = zlib.decompress(bundle_raw).decode("utf-8", errors="ignore")
        except Exception:
            bundle_text = bundle_raw.decode("utf-8", errors="ignore")
        for marker in _USER_FACING_FORBIDDEN_STRINGS:
            if marker in bundle_text:
                raise AssertionError(f"forbidden user-facing string in protected bundle: {marker}")
        for required in _LICENSE_GATE_REQUIRED_STRINGS:
            if require_license_gate_strings and required not in bundle_text:
                raise AssertionError(f"required license-gate string missing from bundle: {required}")
