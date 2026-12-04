"""在临时 PostgreSQL 实例验证 HTTP API，避免覆盖日常的 hxy_api_test。

在仓库根目录运行 backend/.venv/Scripts/python.exe -X utf8 backend/run_isolated_tests.py
"""
from pathlib import Path
import os
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'db'))
from run_tests import Cluster, find_pg_bin, PORT  # noqa: E402


def main() -> int:
    cluster = Cluster(find_pg_bin(None))
    try:
        cluster.start()
        env = os.environ.copy()
        env['HXY_TEST_ADMIN_URL'] = f'postgresql://hxy_test@127.0.0.1:{PORT}/postgres'
        env['HXY_TASK_INTERVAL_SECONDS'] = '0'
        env['HXY_SECRET_KEY'] = 'isolated-api-test-only'
        env['PYTHONUTF8'] = '1'
        print('API tests use isolated PostgreSQL at port ' + PORT, flush=True)
        return subprocess.run([sys.executable, '-m', 'pytest', 'tests', '-q'],
                              cwd=ROOT / 'backend', env=env).returncode
    finally:
        cluster.stop()


if __name__ == '__main__':
    raise SystemExit(main())
