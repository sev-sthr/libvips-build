import importlib.util
import sys
from pathlib import Path

from setuptools import setup

spec = importlib.util.find_spec("pyvips")
if spec is None or spec.origin is None:
    msg = "pyvips package not found"
    raise RuntimeError(msg)

pyvips_dir = Path(spec.origin).parent
sys.path.insert(0, str(pyvips_dir))

setup(
    cffi_modules=[f"{pyvips_dir / 'pyvips_build.py'}:ffibuilder"],
    options={"bdist_wheel": {"py_limited_api": "cp313"}},
)
