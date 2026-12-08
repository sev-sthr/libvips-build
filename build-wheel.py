import importlib.util
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Mapping, Sequence
from pathlib import Path

ROOT = Path(__file__).resolve().parent
PACKAGE_FILES: tuple[str, ...] = (
    "pyproject.toml",
    "setup.py",
    "LICENSE",
    "THIRD-PARTY-NOTICES.md",
)

# Keep only core glibc and GCC runtime libraries external so the wheel runs
# in minimal containers without host libglib2.0-0, libatomic1, etc.
KEEP_SYSTEM_LIBS: frozenset[str] = frozenset({
    "libc.so.6",
    "libm.so.6",
    "libmvec.so.1",
    "libdl.so.2",
    "librt.so.1",
    "libpthread.so.0",
    "libresolv.so.2",
    "libutil.so.1",
    "libanl.so.1",
    "libnsl.so.1",
    "libgcc_s.so.1",
    "libstdc++.so.6",
})


def run_command(
    args: Sequence[str],
    *,
    env: Mapping[str, str] | None = None,
) -> None:
    subprocess.run(args, check=True, env=env)


def narrow_auditwheel_policy() -> None:
    spec = importlib.util.find_spec("auditwheel.policy")
    if spec is None or spec.origin is None:
        msg = "auditwheel package not found in current Python environment"
        raise RuntimeError(msg)

    policy_path = Path(spec.origin).parent / "manylinux-policy.json"
    raw_policies: object = json.loads(policy_path.read_text(encoding="utf-8"))
    if not isinstance(raw_policies, list):
        msg = "auditwheel manylinux-policy.json did not contain a JSON list"
        raise TypeError(msg)

    filtered_policies: list[object] = []
    for entry in raw_policies:
        if isinstance(entry, dict):
            whitelist: object = entry.get("lib_whitelist")
            if isinstance(whitelist, list):
                updated: dict[object, object] = {
                    **entry,
                    "lib_whitelist": [
                        lib
                        for lib in whitelist
                        if isinstance(lib, str) and lib in KEEP_SYSTEM_LIBS
                    ],
                }
                filtered_policies.append(updated)
                continue
        filtered_policies.append(entry)

    policy_path.write_text(json.dumps(filtered_policies), encoding="utf-8")


def main() -> None:
    system = platform.system()
    machine = platform.machine()
    if (system, machine) != ("Linux", "x86_64"):
        msg = f"unsupported platform: {system} {machine} (expected Linux x86_64)\n"
        sys.stderr.write(msg)
        raise SystemExit(1)

    out_dir = Path(os.environ.get("OUT_DIR", str(ROOT / "dist")))
    out_dir.mkdir(parents=True, exist_ok=True)

    narrow_auditwheel_policy()

    with tempfile.TemporaryDirectory() as work_tmp:
        work_dir = Path(work_tmp)
        src_dir = work_dir / "src"
        wheelhouse_dir = work_dir / "wheelhouse"
        src_dir.mkdir()
        wheelhouse_dir.mkdir()

        for filename in PACKAGE_FILES:
            shutil.copy2(ROOT / filename, src_dir / filename)

        run_command([
            sys.executable,
            "-m",
            "build",
            "--wheel",
            "--outdir",
            str(wheelhouse_dir),
            str(src_dir),
        ])

        built_wheels = sorted(wheelhouse_dir.glob("*.whl"))
        if not built_wheels:
            msg = f"no wheel produced in {wheelhouse_dir}"
            raise RuntimeError(msg)

        repair_env = os.environ.copy()
        bin_dir = str(Path(sys.executable).parent)
        repair_env["PATH"] = f"{bin_dir}{os.pathsep}{repair_env.get('PATH', '')}"
        run_command(
            [
                sys.executable,
                "-m",
                "auditwheel",
                "repair",
                "-w",
                str(out_dir),
                *(str(wheel) for wheel in built_wheels),
            ],
            env=repair_env,
        )


if __name__ == "__main__":
    main()
