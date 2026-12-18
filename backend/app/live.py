"""实时通知中转：数据库 NOTIFY → 浏览器 SSE。

数据库端（db/10_live.sql）在关键表变化时执行 pg_notify('hxy_live', 载荷)。这里用一个专用连接执行
原生 SQL `LISTEN hxy_live`，在后台线程里接收通知，再分发给每个正在连接的浏览器（Server-Sent Events）。

用线程而不是 psycopg 的异步连接：Windows 上 uvicorn 默认的事件循环不支持 psycopg 异步模式。
"""

from __future__ import annotations

import asyncio
import logging
import threading

import psycopg

from . import config

log = logging.getLogger("hangxiaoyu.live")

CHANNEL = "hxy_live"


class LiveHub:
    def __init__(self) -> None:
        # 每个订阅者的队列，以及它所在的事件循环（队列只能在自己的循环里操作）
        self._subscribers: dict[asyncio.Queue[str], asyncio.AbstractEventLoop] = {}
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.listening = threading.Event()  # 已执行 LISTEN，之后提交的事务都能收到

    # ------------------------------------------------------------ 生命周期
    def start(self) -> None:
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, name="hxy-live-listener", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=3)
        self.listening.clear()

    def _run(self) -> None:
        while not self._stop.is_set():
            try:
                with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
                    conn.execute(f"LISTEN {CHANNEL}")
                    self.listening.set()
                    while not self._stop.is_set():
                        for note in conn.notifies(timeout=1.0):
                            self._publish(note.payload)
            except Exception:  # noqa: BLE001 —— 数据库重启等情况：稍后重连
                self.listening.clear()
                if not self._stop.is_set():
                    log.exception("实时通知连接中断，2 秒后重连")
                    self._stop.wait(2)

    # ------------------------------------------------------------ 订阅
    def subscribe(self) -> asyncio.Queue[str]:
        """在请求处理协程里调用：队列绑定到当前事件循环。"""
        queue: asyncio.Queue[str] = asyncio.Queue(maxsize=2000)
        with self._lock:
            self._subscribers[queue] = asyncio.get_running_loop()
        return queue

    def unsubscribe(self, queue: asyncio.Queue[str]) -> None:
        with self._lock:
            self._subscribers.pop(queue, None)

    def _publish(self, payload: str) -> None:
        with self._lock:
            targets = list(self._subscribers.items())
        for queue, loop in targets:
            try:
                loop.call_soon_threadsafe(_put_latest, queue, payload)
            except RuntimeError:  # 该事件循环已关闭
                self.unsubscribe(queue)


def _put_latest(queue: asyncio.Queue[str], payload: str) -> None:
    """队列满时丢弃最旧的一条：慢速客户端不能拖住其他人。"""
    if queue.full():
        queue.get_nowait()
    queue.put_nowait(payload)


hub = LiveHub()
