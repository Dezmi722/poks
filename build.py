#!/usr/bin/env python3
"""Build single-file dist/poks.sh from modular src/*.sh and run bash -n + shellcheck."""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SRC_DIR = ROOT / "src"
DIST_DIR = ROOT / "dist"
OUT_FILE = DIST_DIR / "poks.sh"


def find_bash() -> str | None:
    found = shutil.which("bash")
    if found:
        return found
    git_bin = shutil.which("git")
    if git_bin:
        git_root = Path(git_bin).resolve().parents[1]
        for rel in ("usr/bin/bash.exe", "bin/bash.exe", "usr/bin/sh.exe"):
            cand = git_root / rel
            if cand.is_file():
                return str(cand)
    for env_key in ("ProgramFiles", "ProgramFiles(x86)"):
        base = os.environ.get(env_key)
        if base:
            cand = Path(base) / "Git" / "usr" / "bin" / "bash.exe"
            if cand.is_file():
                return str(cand)
    return None


def find_shellcheck() -> str | None:
    found = shutil.which("shellcheck")
    if found:
        return found
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        uv_cache = Path(local_app_data) / "uv" / "cache"
        if uv_cache.is_dir():
            matches = sorted(
                uv_cache.rglob("shellcheck.exe"),
                key=lambda p: p.stat().st_mtime,
                reverse=True,
            )
            if matches:
                return str(matches[0])
    return None


def find_ruff() -> str | None:
    return shutil.which("ruff")


def normalize_lf(path: Path) -> str:
    text = path.read_bytes().decode("utf-8-sig")
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    path.write_bytes(normalized.encode("utf-8"))
    return normalized


def build_bundle() -> Path:
    parts = sorted(SRC_DIR.glob("*.sh"))
    if not parts:
        raise FileNotFoundError(f"No .sh modules found in {SRC_DIR}")

    chunks: list[str] = []
    for idx, part in enumerate(parts):
        content = normalize_lf(part)
        if idx > 0:
            raw_lines = content.splitlines()
            if raw_lines and raw_lines[0].startswith("#!/"):
                raw_lines = raw_lines[1:]
            lines = [ln for ln in raw_lines if ln.strip() != "# shellcheck shell=bash"]
            content = "\n".join(lines).strip() + "\n"
        else:
            content = content.rstrip() + "\n"
        chunks.append(f"# --- [MODULE: {part.name}] ---\n" if idx > 0 else "")
        chunks.append(content)
        chunks.append("\n")

    bundle = "".join(chunks).rstrip() + "\n"
    raw = bundle.encode("utf-8")

    if b"\r" in raw:
        raise ValueError("CR byte detected in output bundle!")
    if raw.startswith(b"\xef\xbb\xbf"):
        raise ValueError("UTF-8 BOM detected in output bundle!")

    DIST_DIR.mkdir(parents=True, exist_ok=True)
    OUT_FILE.write_bytes(raw)

    sha256 = hashlib.sha256(raw).hexdigest()
    line_count = bundle.count("\n")
    print(f"[BUILD] Modules: {len(parts)} -> {OUT_FILE}")
    print(f"[BUILD] Lines  : {line_count} | Bytes: {len(raw)} | Encoding: UTF-8 no BOM (LF)")
    print(f"[BUILD] SHA256 : {sha256}")
    return OUT_FILE


def verify_bundle(bundle_path: Path) -> None:
    bash_bin = find_bash()
    if not bash_bin:
        raise RuntimeError("GNU bash / sh binary not found for syntax check")

    posix_path = str(bundle_path).replace("\\", "/")
    bash_cmd = [bash_bin, "+o", "posix", "-n", posix_path]
    res_bash = subprocess.run(bash_cmd, capture_output=True, text=True, check=False)
    if res_bash.returncode != 0:
        print(res_bash.stdout, file=sys.stderr)
        print(res_bash.stderr, file=sys.stderr)
        raise RuntimeError(f"bash -n failed with exit code {res_bash.returncode}")
    print(f"[CHECK] bash -n    : OK ({Path(bash_bin).name} +o posix -n)")

    sc_bin = find_shellcheck()
    if not sc_bin:
        raise RuntimeError("shellcheck binary not found")

    sc_cmd = [sc_bin, "-s", "bash", str(bundle_path)]
    res_sc = subprocess.run(sc_cmd, capture_output=True, text=True, check=False)
    if res_sc.returncode != 0 or res_sc.stdout.strip() or res_sc.stderr.strip():
        print(res_sc.stdout, file=sys.stderr)
        print(res_sc.stderr, file=sys.stderr)
        raise RuntimeError(f"shellcheck reported issues (exit code {res_sc.returncode})")
    print("[CHECK] shellcheck : OK (0 errors, 0 warnings on outer dist/poks.sh)")

    verify_inner_payloads(bundle_path, bash_bin, sc_bin)
    verify_embedded_python(bundle_path)


def verify_inner_payloads(bundle_path: Path, bash_bin: str, sc_bin: str) -> None:
    lines = bundle_path.read_text(encoding="utf-8").splitlines()
    blocks: list[tuple[int, str, list[str], str]] = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        if not ln.lstrip().startswith("#") and re.search(r"(ssh_run_root|ssh_run_detached|tty_run_node)\b.*<<'EOF'", ln):
            hdr_start = i
            while hdr_start > 0 and lines[hdr_start - 1].rstrip().endswith("\\"):
                hdr_start -= 1
            hdr_text = " ".join(lines[hdr_start : i + 1])
            env_vars = re.findall(r'"([A-Z0-9_]+)=', hdr_text)
            body_lines: list[str] = []
            i += 1
            while i < len(lines) and lines[i] != "EOF":
                body_lines.append(lines[i])
                i += 1
            blocks.append((hdr_start + 1, hdr_text.strip(), env_vars, "\n".join(body_lines) + "\n"))
        i += 1

    issues = 0
    with tempfile.TemporaryDirectory() as td:
        for idx, (lineno, hdr, envs, body) in enumerate(blocks, 1):
            preamble = "#!/usr/bin/env bash\nset -Eeuo pipefail\n"
            for ev in envs:
                preamble += f': "${{{ev}:-}}"\n'
            tf = Path(td) / f"payload_{idx:02d}_L{lineno}.sh"
            tf.write_bytes((preamble + body).encode("utf-8"))

            rb = subprocess.run(
                [bash_bin, "+o", "posix", "-n", str(tf).replace("\\", "/")],
                capture_output=True,
                text=True,
                check=False,
            )
            rs = subprocess.run(
                [sc_bin, "-s", "bash", str(tf)],
                capture_output=True,
                text=True,
                check=False,
            )
            if rb.returncode != 0 or rs.returncode != 0:
                issues += 1
                print(f"[INNER ISSUE] Payload #{idx} at line {lineno}: {hdr}", file=sys.stderr)
                if rb.stdout or rb.stderr:
                    print(rb.stdout, rb.stderr, file=sys.stderr)
                if rs.stdout or rs.stderr:
                    print(rs.stdout, rs.stderr, file=sys.stderr)

    if issues:
        raise RuntimeError(f"Inner remote payload validation failed ({issues} payloads had issues)")
    print(f"[CHECK] inner SSH  : OK ({len(blocks)} remote/TTY Bash payloads passed bash -n & shellcheck)")


def verify_embedded_python(bundle_path: Path) -> None:
    import py_compile

    lines = bundle_path.read_text(encoding="utf-8").splitlines()
    py_blocks: list[tuple[int, str]] = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        m = re.search(r"(?:python3\s+-[^\n]*|cat)\s+<<'?(PY|PYTHON)'?\s*$", ln)
        if m:
            delim = m.group(1)
            start_ln = i + 1
            body: list[str] = []
            i += 1
            while i < len(lines) and lines[i] != delim:
                body.append(lines[i])
                i += 1
            py_blocks.append((start_ln, "\n".join(body) + "\n"))
        i += 1

    ruff_bin = find_ruff()
    issues = 0
    with tempfile.TemporaryDirectory() as td:
        for idx, (lineno, code) in enumerate(py_blocks, 1):
            pf = Path(td) / f"embedded_{idx:02d}_L{lineno}.py"
            pf.write_text(code, encoding="utf-8")
            try:
                py_compile.compile(str(pf), doraise=True)
            except py_compile.PyCompileError as exc:
                issues += 1
                print(f"[PY SYNTAX ISSUE] Block #{idx} at line {lineno}:\n{exc}", file=sys.stderr)
                continue

            if ruff_bin:
                rr = subprocess.run(
                    [ruff_bin, "check", str(pf)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if rr.returncode != 0:
                    issues += 1
                    print(
                        f"[PY RUFF ISSUE] Block #{idx} at line {lineno}:\n{rr.stdout}\n{rr.stderr}",
                        file=sys.stderr,
                    )

    if issues:
        raise RuntimeError(f"Embedded Python validation failed ({issues} blocks had issues)")
    linter_label = "py_compile + ruff check" if ruff_bin else "py_compile"
    print(f"[CHECK] embedded PY: OK ({len(py_blocks)} Python blocks passed {linter_label})")


def main() -> int:
    bundle = build_bundle()
    verify_bundle(bundle)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
