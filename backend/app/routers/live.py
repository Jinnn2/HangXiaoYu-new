"""实时推送：把数据库的 NOTIFY 以 Server-Sent Events 推给浏览器（数据库透视大屏、行情）。"""

from __future__ import annotations

import asyncio

from fastapi import APIRouter, Depends, Request
from fastapi.responses import StreamingResponse

from ..deps import admin_user
from ..live import hub

router = APIRouter(prefix="/api/live", tags=["实时"])

HEARTBEAT_SECONDS = 15


@router.get("/stream")
async def stream(request: Request, admin=Depends(admin_user)):
    """全部表变化的原始事件流（含积分流水），只对管理员开放。每条 data 是一条 NOTIFY 的 JSON 载荷。"""
    queue = hub.subscribe()

    async def events():
        try:
            yield "retry: 3000\n\n"
            while True:
                if await request.is_disconnected():
                    break
                try:
                    payload = await asyncio.wait_for(queue.get(), timeout=HEARTBEAT_SECONDS)
                except asyncio.TimeoutError:
                    yield ": ping\n\n"
                    continue
                yield f"data: {payload}\n\n"
        finally:
            hub.unsubscribe(queue)

    return StreamingResponse(events(), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
