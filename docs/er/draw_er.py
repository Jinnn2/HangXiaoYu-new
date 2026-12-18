"""生成陈氏（Chen）记法的 E-R 图 SVG：矩形=实体，菱形=联系，椭圆=属性（主键加下划线）。

python docs/er/draw_er.py   → 在本目录输出 *.svg
"""

from __future__ import annotations

import math
from pathlib import Path
from xml.sax.saxutils import escape

OUT = Path(__file__).resolve().parent
FONT = "Noto Sans CJK SC, Microsoft YaHei, PingFang SC, sans-serif"


class Diagram:
    def __init__(self, w: int, h: int, title: str):
        self.w, self.h, self.title = w, h, title
        self.lines: list[str] = []
        self.shapes: list[str] = []
        self.pos: dict[str, tuple[float, float, str]] = {}

    # ---------------------------------------------------------------- 图元
    def entity(self, key: str, x: float, y: float, label: str, weak: bool = False):
        self.pos[key] = (x, y, "entity")
        w = max(96, 22 * len(label) + 28)
        s = f'<rect x="{x - w/2}" y="{y - 24}" width="{w}" height="48" fill="#eef5ff" stroke="#1d4ed8" stroke-width="2"/>'
        if weak:
            s += f'<rect x="{x - w/2 + 4}" y="{y - 20}" width="{w - 8}" height="40" fill="none" stroke="#1d4ed8" stroke-width="1.2"/>'
        s += self.text(x, y, label, 17, "#0f172a", bold=True)
        self.shapes.append(s)

    def relation(self, key: str, x: float, y: float, label: str):
        self.pos[key] = (x, y, "rel")
        w, h = max(92, 20 * len(label) + 44), 54
        pts = f"{x},{y - h/2} {x + w/2},{y} {x},{y + h/2} {x - w/2},{y}"
        self.shapes.append(f'<polygon points="{pts}" fill="#fff7ed" stroke="#c2410c" stroke-width="2"/>'
                           + self.text(x, y, label, 15, "#7c2d12", bold=True))

    def attr(self, owner: str, label: str, angle: float, r: float = 125, key: bool = False):
        ox, oy, _ = self.pos[owner]
        a = math.radians(angle)
        x, y = ox + r * math.cos(a), oy + r * math.sin(a)
        rx = max(34, 7.4 * len(label.encode("gbk")) + 12)
        self.lines.append(f'<line x1="{ox}" y1="{oy}" x2="{x}" y2="{y}" stroke="#94a3b8" stroke-width="1.2"/>')
        s = f'<ellipse cx="{x}" cy="{y}" rx="{rx}" ry="17" fill="#fff" stroke="#64748b" stroke-width="1.3"/>'
        s += self.text(x, y, label, 13, "#334155", underline=key)
        self.shapes.append(s)

    def attr_at(self, owner: str, label: str, x: float, y: float, key: bool = False):
        ox, oy, _ = self.pos[owner]
        rx = max(34, 7.4 * len(label.encode("gbk")) + 12)
        self.lines.append(f'<line x1="{ox}" y1="{oy}" x2="{x}" y2="{y}" stroke="#94a3b8" stroke-width="1.2"/>')
        s = f'<ellipse cx="{x}" cy="{y}" rx="{rx}" ry="17" fill="#fff" stroke="#64748b" stroke-width="1.3"/>'
        s += self.text(x, y, label, 13, "#334155", underline=key)
        self.shapes.append(s)

    def column(self, owner: str, labels: list[str], x: float, cy: float, gap: float = 42, keys: int = 1):
        """属性竖排成一列（第一个为主键），中心纵坐标 cy。"""
        top = cy - gap * (len(labels) - 1) / 2
        for i, lab in enumerate(labels):
            self.attr_at(owner, lab, x, top + i * gap, key=i < keys)

    def row(self, owner: str, labels: list[str], y: float, cx: float, gap: float = 130, keys: int = 1):
        left = cx - gap * (len(labels) - 1) / 2
        for i, lab in enumerate(labels):
            self.attr_at(owner, lab, left + i * gap, y, key=i < keys)

    def attrs(self, owner: str, labels: list[str], start: float, end: float, r: float = 125, keys: int = 1):
        n = len(labels)
        for i, lab in enumerate(labels):
            ang = start if n == 1 else start + (end - start) * i / (n - 1)
            self.attr(owner, lab, ang, r, key=i < keys)

    def link(self, a: str, b: str, card: str = "", via: list[tuple[float, float]] | None = None, total: bool = False):
        ax, ay, _ = self.pos[a]
        bx, by, _ = self.pos[b]
        pts = [(ax, ay)] + (via or []) + [(bx, by)]
        d = " ".join(f"{'M' if i == 0 else 'L'}{px},{py}" for i, (px, py) in enumerate(pts))
        width = "3.2" if total else "1.8"
        self.lines.append(f'<path d="{d}" fill="none" stroke="#334155" stroke-width="{width}"/>')
        if card:
            # 基数标在靠近实体一端（a 是实体）
            px, py = pts[1]
            t = 0.28
            cx, cy = ax + (px - ax) * t, ay + (py - ay) * t
            self.shapes.append(f'<circle cx="{cx}" cy="{cy}" r="11" fill="#fff"/>' + self.text(cx, cy, card, 15, "#b91c1c", bold=True))

    def text(self, x, y, s, size, color, bold=False, underline=False):
        deco = ' text-decoration="underline"' if underline else ""
        weight = ' font-weight="700"' if bold else ""
        return (f'<text x="{x}" y="{y}" dy="0.35em" text-anchor="middle" font-size="{size}" fill="{color}"'
                f'{weight}{deco} font-family="{FONT}">{escape(s)}</text>')

    def save(self, name: str, note: str = ""):
        svg = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" height="{self.h}" viewBox="0 0 {self.w} {self.h}">',
               f'<rect width="{self.w}" height="{self.h}" fill="#ffffff"/>',
               self.text(self.w / 2, 34, self.title, 22, "#0f172a", bold=True)]
        if note:
            svg.append(self.text(self.w / 2, self.h - 22, note, 13, "#64748b"))
        svg += self.lines + self.shapes + ["</svg>"]
        (OUT / f"{name}.svg").write_text("\n".join(svg), encoding="utf-8")
        print("wrote", name + ".svg")


# =====================================================================
# 初步 E-R 图（局部 E-R 图，含属性）
# =====================================================================
def local_user_listing():
    d = Diagram(1720, 1180, "局部 E-R 图（一）：用户、商品与估价子系统")
    d.entity("V", 440, 260, "估价记录")
    d.entity("U", 440, 740, "用户")
    d.entity("C", 1080, 260, "分类")
    d.entity("L", 1080, 740, "商品")
    d.entity("PH", 1080, 1040, "价格历史", weak=True)
    d.relation("apply", 440, 500, "申请")
    d.relation("ref", 760, 260, "参照")
    d.relation("belong", 1080, 500, "归属")
    d.relation("pub", 760, 660, "发布")
    d.relation("fav", 760, 820, "收藏")
    d.relation("rep", 1080, 900, "调价")
    d.link("U", "apply", "1"); d.link("V", "apply", "N", total=True)
    d.link("C", "ref", "1"); d.link("V", "ref", "N", total=True)
    d.link("C", "belong", "1"); d.link("L", "belong", "N", total=True)
    d.link("U", "pub", "1"); d.link("L", "pub", "N", total=True)
    d.link("U", "fav", "M"); d.link("L", "fav", "N")
    d.link("L", "rep", "1"); d.link("PH", "rep", "N", total=True)
    d.attr_at("fav", "收藏时间", 760, 910)
    d.column("V", ["估价编号", "物品名称", "成色", "原价", "建议价", "最低价", "最高价", "样本数", "估价依据", "估价时间"], 150, 260, 40)
    d.column("U", ["用户编号", "学号", "昵称", "密码哈希", "角色", "状态", "注册时间"], 150, 740)
    d.row("C", ["分类编号", "名称", "排序"], 120, 1080)
    d.column("L", ["商品编号", "标题", "描述", "成色", "原价", "当前价"], 1400, 740, 46)
    d.column("L", ["图片", "状态", "禁止再售", "发布时间", "更新时间"], 1580, 740, 46, keys=0)
    d.column("PH", ["历史编号", "价格", "变更类型", "生效时间"], 1400, 1040, 40)
    d.save("er_local_1_user_listing", "粗线表示全参与（每个商品必须有卖家与分类）；双线矩形为弱实体；带下划线的属性为主键")


def local_trade():
    d = Diagram(1880, 1010, "局部 E-R 图（二）：交易与核实子系统")
    d.entity("L", 260, 150, "商品")
    d.entity("U", 260, 520, "用户")
    d.entity("O", 860, 330, "订单")
    d.entity("R", 1420, 190, "核实单")
    d.entity("S", 1420, 570, "评分事件")
    d.relation("deal", 560, 240, "成交")
    d.relation("buy", 560, 425, "购买")
    d.relation("review", 1140, 260, "核实")
    d.relation("trigger", 1140, 450, "触发")
    d.relation("earn", 860, 830, "获得")
    d.relation("handle", 860, 930, "处理")
    d.link("L", "deal", "1"); d.link("O", "deal", "N", total=True)
    d.link("U", "buy", "1"); d.link("O", "buy", "N", total=True)
    d.link("O", "review", "1"); d.link("R", "review", "N", total=True)
    d.link("O", "trigger", "1"); d.link("S", "trigger", "N", total=True)
    d.link("U", "earn", "1", via=[(260, 830)]); d.link("S", "earn", "N", total=True, via=[(1420, 830)])
    d.link("U", "handle", "1", via=[(260, 930)]); d.link("R", "handle", "N", via=[(1560, 190), (1560, 930)])
    d.column("O", ["订单编号", "价格快照", "状态", "来源", "下单时间", "付款截止", "付款时间"], 740, 580, 44)
    d.column("O", ["交付时间", "自动完成时间", "完成时间", "完成方式", "取消时间", "取消原因"], 990, 580, 44, keys=0)
    d.column("R", ["核实编号", "原因", "原状态", "提交时间", "结论", "处理时间"], 1720, 190, 40)
    d.column("S", ["评分事件编号", "评分类型", "原因", "变动分值", "发生时间"], 1720, 570, 40)
    d.save("er_local_2_trade", "“处理”联系中的用户为管理员角色；“获得”联系记录买家奖励分与卖家信誉分；粗线 = 全参与")


def local_points():
    d = Diagram(1580, 1000, "局部 E-R 图（三）：积分账户与复式记账子系统")
    d.entity("U", 250, 200, "用户")
    d.entity("O", 1250, 200, "订单")
    d.entity("A", 250, 530, "积分账户")
    d.entity("B", 750, 530, "积分流水")
    d.entity("T", 1250, 530, "积分转移")
    d.entity("E", 1250, 800, "事件类型")
    d.entity("RU", 750, 800, "记账规则", weak=True)
    d.relation("own", 250, 365, "拥有")
    d.relation("produce", 1250, 365, "产生")
    d.relation("post", 500, 530, "记入")
    d.relation("contain", 1000, 530, "包含")
    d.relation("classify", 1250, 665, "归类")
    d.relation("constrain", 1000, 800, "约束")
    d.link("U", "own", "1"); d.link("A", "own", "N")
    d.link("O", "produce", "1"); d.link("T", "produce", "N")
    d.link("A", "post", "1"); d.link("B", "post", "N", total=True)
    d.link("T", "contain", "1"); d.link("B", "contain", "N", total=True)
    d.link("E", "classify", "1"); d.link("T", "classify", "N", total=True)
    d.link("E", "constrain", "1"); d.link("RU", "constrain", "N", total=True)
    d.attr_at("U", "用户编号", 250, 105, key=True)
    d.attr_at("O", "订单编号", 1250, 105, key=True)
    d.row("A", ["账户编号", "账户类型", "余额"], 650, 250, 140)
    d.row("B", ["流水编号", "变动积分"], 650, 750, 150)
    d.attr_at("T", "转移编号", 1420, 440, key=True)
    d.attr_at("T", "发生时间", 1420, 620)
    d.row("E", ["事件类型", "引用对象", "金额规则", "流水条数"], 910, 1250, 150)
    d.row("RU", ["账户类型", "方向", "参与方"], 910, 640, 140, keys=0)
    d.save("er_local_3_points", "用户可有可用账户与保证金账户各一个；平台账户不属于任何用户；"
           "每次转移 ≥ 2 条流水且合计为 0，流水的账户类型与方向须符合所属事件类型的记账规则（弱实体，部分键：账户类型 + 方向）")


def local_auction():
    d = Diagram(1760, 1120, "局部 E-R 图（四）：拍卖子系统")
    d.entity("L", 200, 470, "商品")
    d.entity("AU", 800, 470, "拍卖")
    d.entity("O", 1460, 470, "订单")
    d.entity("U", 200, 850, "用户")
    d.entity("BID", 800, 850, "出价")
    d.entity("T", 1460, 850, "积分转移")
    d.relation("list", 480, 470, "上拍")
    d.relation("gen", 1130, 470, "生成")
    d.relation("compete", 800, 660, "竞价")
    d.relation("bid", 480, 850, "出价")
    d.relation("hold", 1130, 850, "冻结")
    d.link("L", "list", "1"); d.link("AU", "list", "N", total=True)
    d.link("AU", "gen", "1"); d.link("O", "gen", "1")
    d.link("AU", "compete", "1"); d.link("BID", "compete", "N", total=True)
    d.link("U", "bid", "1"); d.link("BID", "bid", "N", total=True)
    d.link("BID", "hold", "1"); d.link("T", "hold", "N")
    # 拍卖的属性沿上半圆交错排列（内外两圈），避免连线穿过椭圆
    labels = ["拍卖编号", "起拍价", "加价幅度", "保留价", "开始时间", "原定结束", "结束时间", "顺延次数", "状态", "结拍时间"]
    n = len(labels)
    for i, label in enumerate(labels):
        ang = math.pi * (1.1 + 0.8 * i / (n - 1))
        r = 230 if i % 2 else 340
        d.attr_at("AU", label, 800 + r * math.cos(ang), 470 + r * math.sin(ang) * 0.95, key=(i == 0))
    d.attr_at("L", "商品编号", 200, 380, key=True)
    d.attr_at("O", "订单编号", 1460, 380, key=True)
    d.attr_at("O", "来源", 1460, 560)
    d.attr_at("U", "用户编号", 200, 760, key=True)
    d.row("BID", ["出价编号", "金额", "出价时间", "状态"], 1010, 800, 150)
    d.attr_at("T", "转移编号", 1460, 940, key=True)
    d.attr_at("T", "事件类型", 1640, 850)
    d.save("er_local_4_auction", "一件商品可先后多次上拍，但同时至多一场开放；成交的拍卖恰好生成一张来源为“拍卖”的订单（1:1）；"
           "每条出价至多冻结一次、退回一次（积分转移的业务引用为出价）")


def local_exchange():
    d = Diagram(2080, 1410, "局部 E-R 图（五）：交易所子系统")
    d.entity("C", 160, 420, "分类")
    d.entity("P", 620, 420, "品种")
    d.entity("K", 1300, 420, "合约")
    d.entity("ST", 1880, 420, "结算价", weak=True)
    d.entity("U", 160, 870, "用户")
    d.entity("EO", 1300, 870, "委托")
    d.entity("T", 640, 1170, "积分转移")
    d.entity("X", 1300, 1170, "成交")
    d.entity("O", 1860, 1170, "订单")
    d.relation("cat", 390, 420, "归入")
    d.relation("list", 960, 420, "上市")
    d.relation("settle", 1640, 420, "结算")
    d.relation("rest", 1300, 650, "挂于")
    d.relation("place", 730, 870, "下单")
    d.relation("hold", 900, 1030, "冻结")
    d.relation("buy", 1200, 1030, "买方")
    d.relation("sell", 1400, 1030, "卖方")
    d.relation("gen", 1580, 1170, "生成")
    d.link("C", "cat", "1"); d.link("P", "cat", "N", total=True)
    d.link("P", "list", "1"); d.link("K", "list", "N", total=True)
    d.link("K", "settle", "1"); d.link("ST", "settle", "N", total=True)
    d.link("K", "rest", "1"); d.link("EO", "rest", "N", total=True)
    d.link("U", "place", "1"); d.link("EO", "place", "N", total=True)
    d.link("EO", "hold", "1"); d.link("T", "hold", "N")
    d.link("EO", "buy", "1"); d.link("X", "buy", "N", total=True)
    d.link("EO", "sell", "1"); d.link("X", "sell", "N", total=True)
    d.link("X", "gen", "1"); d.link("O", "gen", "1", total=True)

    def arc(owner, labels, cx, cy, a0, a1, r_in=220, r_out=320, sy=0.95):
        n = len(labels)
        for i, label in enumerate(labels):
            ang = math.pi * (a0 + (a1 - a0) * i / (n - 1))
            r = r_in if i % 2 else r_out
            d.attr_at(owner, label, cx + r * math.cos(ang), cy + r * math.sin(ang) * sy, key=(i == 0))
    arc("P", ["品种编号", "代码", "名称", "计量单位", "成色", "描述", "最小变动价位", "涨跌停幅度", "状态"], 620, 420, 1.08, 1.84)
    arc("K", ["合约编号", "类型", "合约代码", "交割时间", "最后交易时间", "结算周期", "下次结算", "参考结算价", "状态", "上市时间"], 1300, 420, 1.16, 1.92)
    d.column("ST", ["结算时间", "结算价", "成交量"], 1880, 560, 46)
    arc("EO", ["委托编号", "方向", "类型", "限价", "数量", "已成交数量", "状态", "来源", "下单时间"], 1300, 870, 1.62, 2.17, 250, 330, 1.0)
    d.row("X", ["成交编号", "成交价", "数量", "主动方向", "成交时间"], 1310, 1300, 150)
    d.attr_at("C", "分类编号", 160, 330, key=True)
    d.attr_at("U", "用户编号", 160, 780, key=True)
    d.attr_at("T", "转移编号", 520, 1250, key=True)
    d.attr_at("T", "事件类型", 760, 1250)
    d.attr_at("O", "订单编号", 1860, 1080, key=True)
    d.attr_at("O", "来源", 1860, 1260)
    d.save("er_local_5_exchange", "一个品种至多一个现货合约，可有多个不同交割期的期货合约；每笔成交恰好一张买方委托与一张卖方委托，"
           "并生成一张来源为“现货”的订单（1:1）；每张买单至多冻结一次（结算价为弱实体，部分键：结算时间）")


def local_futures():
    d = Diagram(1900, 1500, "局部 E-R 图（六）：期货持仓、盯市结算与到期交割")
    d.entity("P", 420, 200, "品种")
    d.entity("KW", 1100, 200, "关键词", weak=True)
    d.entity("K", 420, 620, "合约")
    d.entity("ST", 420, 1000, "结算价", weak=True)
    d.entity("U", 1540, 620, "用户")
    d.entity("T", 980, 1000, "积分转移")
    d.entity("DL", 1540, 1000, "交割记录")
    d.entity("O", 1540, 1340, "订单")
    d.relation("kw", 760, 200, "识别")
    d.relation("lst", 420, 410, "上市")
    d.relation("settle", 420, 820, "结算")
    d.relation("pos", 980, 620, "持仓")
    d.relation("dbuy", 1440, 810, "交割买方")
    d.relation("dsell", 1640, 810, "交割卖方")
    d.relation("vm", 700, 1000, "盯市划转")
    d.relation("pen", 1260, 1000, "违约罚没")
    d.relation("pair", 1200, 1180, "配对交割")
    d.relation("dgen", 1540, 1180, "交割生成")
    d.link("P", "kw", "1"); d.link("KW", "kw", "N", total=True)
    d.link("P", "lst", "1"); d.link("K", "lst", "N", total=True)
    d.link("K", "settle", "1"); d.link("ST", "settle", "N", total=True)
    d.link("K", "pos", "N"); d.link("U", "pos", "M")
    d.link("U", "dbuy", "1"); d.link("DL", "dbuy", "N", total=True)
    d.link("U", "dsell", "1"); d.link("DL", "dsell", "N", total=True)
    d.link("ST", "vm", "1"); d.link("T", "vm", "N")
    d.link("DL", "pen", "1"); d.link("T", "pen", "N")
    d.link("K", "pair", "1", via=[(40, 620), (40, 1180)]); d.link("DL", "pair", "N", total=True, via=[(1400, 1180)])
    d.link("DL", "dgen", "1"); d.link("O", "dgen", "1")
    d.row("P", ["品种编号", "代码", "初始保证金比例", "维持保证金比例"], 100, 500, 260)
    d.attr_at("KW", "关键词", 1100, 100, key=True)
    d.column("K", ["合约编号", "合约代码", "交割时间", "最后交易时间"], 200, 620, 46)
    d.row("pos", ["净持仓", "持仓成本", "开仓均价"], 515, 980, 140, keys=0)
    d.row("pos", ["已实现盈亏", "开仓时间"], 725, 980, 170, keys=0)
    d.attr_at("U", "用户编号", 1540, 530, key=True)
    d.row("ST", ["结算时间", "结算价", "成交量"], 1090, 420, 130)
    d.attr_at("T", "转移编号", 900, 1090, key=True)
    d.attr_at("T", "事件类型", 1060, 1090)
    d.column("DL", ["交割编号", "数量", "交割价", "履约保证金", "结果", "交割时间"], 1800, 1000, 42)
    d.attr_at("O", "订单编号", 1400, 1340, key=True)
    d.attr_at("O", "来源", 1680, 1340)
    d.save("er_local_6_futures", "持仓是用户与期货合约之间带属性的 M:N 联系，同一合约上多空净持仓之和为 0；每个结算价恰好一次盯市划转；"
           "到期按开仓先后配对多空，买方付款成功则生成一张来源为“期货交割”的订单（1:1），否则记为违约（关键词为弱实体）")


# =====================================================================
# 基本 E-R 图（合并、消除冗余后的全局图，仅保留主键）
# =====================================================================
def basic():
    d = Diagram(2460, 2100, "航小鱼 基本 E-R 图（全局）")
    d.entity("C", 180, 160, "分类")
    d.entity("L", 760, 160, "商品")
    d.entity("PH", 1320, 160, "价格历史", weak=True)
    d.entity("V", 180, 520, "估价记录")
    d.entity("U", 760, 520, "用户")
    d.entity("O", 1320, 520, "订单")
    d.entity("R", 1620, 330, "核实单")
    d.entity("S", 1620, 760, "评分事件")
    d.entity("A", 760, 900, "积分账户")
    d.entity("B", 1040, 900, "积分流水")
    d.entity("T", 1320, 900, "积分转移")
    d.entity("E", 1640, 1000, "事件类型")
    d.entity("RU", 1640, 1150, "记账规则", weak=True)
    d.relation("belong", 470, 160, "归属")
    d.relation("rep", 1040, 160, "调价")
    d.relation("ref", 180, 340, "参照")
    d.relation("apply", 470, 520, "申请")
    d.relation("pub", 660, 340, "发布")
    d.relation("fav", 860, 340, "收藏")
    d.relation("deal", 1040, 340, "成交")
    d.relation("buy", 1040, 520, "购买")
    d.relation("review", 1470, 425, "核实")
    d.relation("handle", 1320, 300, "处理")
    d.relation("trigger", 1470, 640, "触发")
    d.relation("earn", 1100, 720, "获得")
    d.relation("own", 760, 710, "拥有")
    d.relation("post", 900, 980, "记入")
    d.relation("contain", 1180, 980, "包含")
    d.relation("produce", 1320, 710, "产生")
    d.entity("AU", 1990, 520, "拍卖")
    d.entity("BID", 1990, 900, "出价")
    d.relation("list", 1990, 250, "上拍")
    d.relation("gen", 1810, 520, "生成")
    d.relation("compete", 1990, 710, "竞价")
    d.relation("bid", 2160, 900, "出价")
    d.relation("hold", 1660, 900, "冻结")
    d.relation("classify", 1480, 1000, "归类")
    d.relation("constrain", 1640, 1075, "约束")
    d.link("C", "belong", "1"); d.link("L", "belong", "N", total=True)
    d.link("L", "rep", "1"); d.link("PH", "rep", "N", total=True)
    d.link("C", "ref", "1"); d.link("V", "ref", "N", total=True)
    d.link("U", "apply", "1"); d.link("V", "apply", "N", total=True)
    d.link("U", "pub", "1"); d.link("L", "pub", "N", total=True)
    d.link("U", "fav", "M"); d.link("L", "fav", "N")
    d.link("L", "deal", "1"); d.link("O", "deal", "N", total=True)
    d.link("U", "buy", "1"); d.link("O", "buy", "N", total=True)
    d.link("O", "review", "1"); d.link("R", "review", "N", total=True)
    d.link("U", "handle", "1", via=[(860, 445), (1240, 445)]); d.link("R", "handle", "N")
    d.link("O", "trigger", "1"); d.link("S", "trigger", "N", total=True)
    d.link("U", "earn", "1"); d.link("S", "earn", "N", total=True)
    d.link("U", "own", "1"); d.link("A", "own", "N")
    d.link("A", "post", "1", via=[(760, 980)]); d.link("B", "post", "N", total=True, via=[(1040, 980)])
    d.link("T", "contain", "1", via=[(1320, 980)]); d.link("B", "contain", "N", total=True, via=[(1040, 980)])
    d.link("O", "produce", "1"); d.link("T", "produce", "N")
    d.link("E", "classify", "1"); d.link("T", "classify", "N", total=True)
    d.link("E", "constrain", "1"); d.link("RU", "constrain", "N", total=True)
    d.link("L", "list", "1", via=[(880, 118), (1990, 118)]); d.link("AU", "list", "N", total=True)
    d.link("AU", "gen", "1"); d.link("O", "gen", "1")
    d.link("AU", "compete", "1"); d.link("BID", "compete", "N", total=True)
    d.link("U", "bid", "1", via=[(560, 600), (560, 1270), (2160, 1270)]); d.link("BID", "bid", "N", total=True)
    d.link("BID", "hold", "1"); d.link("T", "hold", "N")
    # 交易所：品种 → 合约 → 委托 → 成交 → 订单
    d.entity("P", 300, 1480, "品种")
    d.entity("K", 760, 1480, "合约")
    d.entity("ST", 760, 1700, "结算价", weak=True)
    d.entity("EO", 1320, 1480, "委托")
    d.entity("X", 1990, 1480, "成交")
    d.relation("cat", 300, 1340, "归入")
    d.relation("lst", 530, 1480, "上市")
    d.relation("settle", 760, 1590, "结算")
    d.relation("rest", 1040, 1480, "挂于")
    d.relation("place", 1040, 1360, "下单")
    d.relation("xhold", 1320, 1180, "挂单冻结")
    d.relation("xbuy", 1655, 1410, "买方")
    d.relation("xsell", 1655, 1560, "卖方")
    d.relation("xgen", 2330, 1040, "交割")
    d.link("C", "cat", "1", via=[(20, 160), (20, 1340)]); d.link("P", "cat", "N", total=True)
    d.link("P", "lst", "1"); d.link("K", "lst", "N", total=True)
    d.link("K", "settle", "1"); d.link("ST", "settle", "N", total=True)
    d.link("K", "rest", "1"); d.link("EO", "rest", "N", total=True)
    d.link("U", "place", "1", via=[(600, 610), (600, 1360)]); d.link("EO", "place", "N", total=True)
    d.link("EO", "xhold", "1"); d.link("T", "xhold", "N")
    d.link("EO", "xbuy", "1"); d.link("X", "xbuy", "N", total=True)
    d.link("EO", "xsell", "1"); d.link("X", "xsell", "N", total=True)
    d.link("X", "xgen", "1", via=[(2330, 1480)]); d.link("O", "xgen", "1", total=True, via=[(1560, 600), (2330, 600)])
    # 期货与跨模块参考：关键词、持仓、交割记录
    d.entity("KW", 300, 1730, "关键词", weak=True)
    d.entity("DL", 1320, 1900, "交割记录")
    d.relation("kw", 300, 1610, "识别")
    d.relation("pos", 380, 1150, "持仓")
    d.relation("pair", 1040, 1900, "配对交割")
    d.relation("dbuy", 1150, 1990, "交割买方")
    d.relation("dsell", 1490, 1990, "交割卖方")
    d.relation("dgen", 1600, 1900, "交割生成")
    d.relation("vm", 1180, 1700, "盯市划转")
    d.relation("pen", 1250, 1800, "违约罚没")
    d.link("P", "kw", "1"); d.link("KW", "kw", "N", total=True)
    d.link("U", "pos", "M", via=[(720, 640), (380, 640)]); d.link("K", "pos", "N")
    d.link("K", "pair", "1", via=[(900, 1560), (900, 1900)]); d.link("DL", "pair", "N", total=True)
    d.link("U", "dbuy", "1", via=[(440, 560), (440, 1990)]); d.link("DL", "dbuy", "N", total=True)
    d.link("U", "dsell", "1", via=[(460, 560), (460, 2030), (1490, 2030)]); d.link("DL", "dsell", "N", total=True)
    d.link("DL", "dgen", "1"); d.link("O", "dgen", "1", via=[(1400, 560), (2420, 560), (2420, 1900)])
    d.link("ST", "vm", "1"); d.link("T", "vm", "N", via=[(1180, 1250)])
    d.link("DL", "pen", "1"); d.link("T", "pen", "N", via=[(1120, 1250), (1120, 1800)])
    d.attr_at("pos", "净持仓", 230, 1150)
    for key, label, x, y in [("KW", "关键词", 130, 1730), ("DL", "交割编号", 1470, 1830)]:
        d.attr_at(key, label, x, y, key=True)
    for key, label, x, y in [("P", "品种编号", 130, 1480), ("K", "合约编号", 610, 1580), ("ST", "结算时间", 600, 1700),
                             ("EO", "委托编号", 1320, 1590), ("X", "成交编号", 1990, 1590)]:
        d.attr_at(key, label, x, y, key=True)
    d.attr_at("fav", "收藏时间", 960, 420)
    for key, label, x, y in [("C", "分类编号", 180, 80), ("L", "商品编号", 760, 80), ("PH", "历史编号", 1320, 80),
                             ("V", "估价编号", 180, 610), ("U", "用户编号", 640, 440), ("O", "订单编号", 1200, 600),
                             ("R", "核实编号", 1780, 330), ("S", "评分事件编号", 1620, 850), ("A", "账户编号", 660, 820),
                             ("B", "流水编号", 1040, 820), ("T", "转移编号", 1450, 1085), ("E", "事件类型", 1480, 1170),
                             ("AU", "拍卖编号", 2150, 520), ("BID", "出价编号", 1990, 1010)]:
        d.attr_at(key, label, x, y, key=True)
    d.save("er_basic", "23 个实体、40 个联系；只标出主键，完整属性见各局部 E-R 图与关系模式。粗线 = 全参与")


if __name__ == "__main__":
    local_user_listing()
    local_trade()
    local_points()
    local_auction()
    local_exchange()
    local_futures()
    basic()
