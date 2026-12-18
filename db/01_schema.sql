-- 航小鱼：校园二手交易与智能估价平台 —— 基本表定义（原生 PostgreSQL DDL）
-- 适用：PostgreSQL 16 及以上（开发环境 18）。在一个新建的专用数据库中首次执行。
-- 全部表放在 hxy schema 中；不包含 DROP，不会覆盖已有对象。
--
-- 共 21 张表：18 个实体 + 1 张多对多联系表（收藏）+ 2 张记账规则表
--   app_user 用户          category 商品分类       listing 商品
--   valuation 估价记录     trade_order 订单        point_account 积分账户
--   point_transfer 积分转移 balance_ledger 积分流水明细
--   price_history 价格历史  order_review 异常核实   score_event 评分事件
--   favorite 收藏（用户与商品的多对多联系）
--   transfer_event_type 转移事件类型  transfer_rule 记账规则（数据驱动的复式记账约束）
--   auction 拍卖          auction_bid 拍卖出价
--   ex_product 交易品种   ex_contract 合约   ex_order 挂单   ex_trade 成交   ex_settlement 结算价
--   ex_position 期货持仓   ex_delivery 期货交割记录   ex_product_keyword 品种关键词

BEGIN;

CREATE SCHEMA hxy;

-- pgcrypto 是受信任扩展，数据库所有者即可创建；用于在 SQL 中完成密码哈希与校验。
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------- 用户
CREATE TABLE hxy.app_user (
    user_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_no    VARCHAR(20)  NOT NULL,
    display_name  VARCHAR(40)  NOT NULL,
    password_hash TEXT         NOT NULL,
    role          VARCHAR(10)  NOT NULL DEFAULT 'USER',
    status        VARCHAR(10)  NOT NULL DEFAULT 'ACTIVE',
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT app_user_student_no_key UNIQUE (student_no),
    CONSTRAINT app_user_student_no_format CHECK (student_no ~ '^[0-9A-Za-z]{4,20}$'),
    CONSTRAINT app_user_name_not_blank CHECK (length(btrim(display_name)) > 0),
    CONSTRAINT app_user_role_check CHECK (role IN ('USER', 'ADMIN')),
    CONSTRAINT app_user_status_check CHECK (status IN ('ACTIVE', 'BANNED'))
);

-- ---------------------------------------------------------------- 分类
CREATE TABLE hxy.category (
    category_id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        VARCHAR(20) NOT NULL,
    sort_order  INTEGER     NOT NULL DEFAULT 0,
    CONSTRAINT category_name_key UNIQUE (name)
);

-- ---------------------------------------------------------------- 商品
CREATE TABLE hxy.listing (
    listing_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    seller_id             BIGINT       NOT NULL REFERENCES hxy.app_user (user_id),
    category_id           INTEGER      NOT NULL REFERENCES hxy.category (category_id),
    title                 VARCHAR(60)  NOT NULL,
    description           TEXT         NOT NULL DEFAULT '',
    condition_level       SMALLINT     NOT NULL,
    original_price_points BIGINT,
    current_price_points  BIGINT       NOT NULL,
    image_url             TEXT,
    status                VARCHAR(20)  NOT NULL DEFAULT 'ON_SALE',
    relist_blocked        BOOLEAN      NOT NULL DEFAULT FALSE,
    created_at            TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    updated_at            TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT listing_title_not_blank CHECK (length(btrim(title)) > 0),
    -- 成色：5 全新/几乎全新，4 九成新，3 八成新，2 七成新，1 有明显瑕疵
    CONSTRAINT listing_condition_check CHECK (condition_level BETWEEN 1 AND 5),
    CONSTRAINT listing_original_price_check CHECK (original_price_points IS NULL OR original_price_points > 0),
    CONSTRAINT listing_price_check CHECK (current_price_points > 0),
    CONSTRAINT listing_status_check CHECK (status IN
        ('ON_SALE', 'PAYMENT_RESERVED', 'TRADING', 'RELIST_BUFFER', 'OFF_SHELF', 'SOLD', 'AUCTION'))
);

-- ---------------------------------------------------------------- 收藏（多对多联系）
CREATE TABLE hxy.favorite (
    user_id    BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    listing_id BIGINT      NOT NULL REFERENCES hxy.listing (listing_id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, listing_id)
);

-- ---------------------------------------------------------------- 估价记录
-- 记录用户某次提交的估价条件与当时的结果；不引用商品，避免与商品属性形成传递依赖。
CREATE TABLE hxy.valuation (
    valuation_id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    requester_id           BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    category_id            INTEGER     NOT NULL REFERENCES hxy.category (category_id),
    item_name              VARCHAR(60) NOT NULL,
    condition_level        SMALLINT    NOT NULL,
    original_price_points  BIGINT      NOT NULL,
    suggested_price_points BIGINT      NOT NULL,
    low_price_points       BIGINT      NOT NULL,
    high_price_points      BIGINT      NOT NULL,
    sample_count           INTEGER     NOT NULL,
    basis                  VARCHAR(10) NOT NULL DEFAULT 'CATEGORY',
    created_at             TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT valuation_condition_check CHECK (condition_level BETWEEN 1 AND 5),
    CONSTRAINT valuation_original_check CHECK (original_price_points > 0),
    CONSTRAINT valuation_range_check CHECK (
        0 < low_price_points AND low_price_points <= suggested_price_points
        AND suggested_price_points <= high_price_points),
    CONSTRAINT valuation_sample_check CHECK (sample_count >= 0),
    -- 估价依据：SAME_ITEM 同款成交 / CATEGORY 同分类成交 / DEFAULT 成色经验值
    CONSTRAINT valuation_basis_check CHECK (basis IN ('SAME_ITEM', 'CATEGORY', 'DEFAULT'))
);

-- ---------------------------------------------------------------- 积分账户
-- 用户账户（每个用户每类至多一个）：
--   USER 可用积分；USER_MARGIN 期货保证金（首次交易期货时开户）。
-- 平台账户（每类恰好一个）：
--   PLATFORM_ESCROW 二手订单托管；PLATFORM_AUCTION_HOLD 拍卖领先出价冻结；
--   PLATFORM_EXCHANGE_HOLD 交易所现货买单冻结；PLATFORM_INSURANCE 风险准备金；
--   PLATFORM_ISSUER 演示积分发行账户，余额为负，表示已发放的积分总额。
-- 由此所有账户余额之和恒为 0，每个余额都可以由流水重新计算；
-- 每个平台账户的余额还应等于一项可由业务表算出的"义务"（见视图 v_platform_reconciliation）。
CREATE TABLE hxy.point_account (
    account_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_type     VARCHAR(30) NOT NULL,
    user_id        BIGINT REFERENCES hxy.app_user (user_id),
    balance_points BIGINT      NOT NULL DEFAULT 0,
    CONSTRAINT point_account_owner_type_check CHECK (owner_type IN (
        'USER', 'USER_MARGIN', 'PLATFORM_ESCROW', 'PLATFORM_AUCTION_HOLD',
        'PLATFORM_EXCHANGE_HOLD', 'PLATFORM_INSURANCE', 'PLATFORM_ISSUER')),
    -- 用户类账户必须属于某个用户，平台类账户不属于任何用户
    CONSTRAINT point_account_owner_shape CHECK (
        (owner_type IN ('USER', 'USER_MARGIN')) = (user_id IS NOT NULL)),
    CONSTRAINT point_account_balance_check CHECK (balance_points >= 0 OR owner_type = 'PLATFORM_ISSUER'),
    CONSTRAINT point_account_user_key UNIQUE (user_id, owner_type)
);

CREATE UNIQUE INDEX point_account_one_platform_account
    ON hxy.point_account (owner_type) WHERE user_id IS NULL;

INSERT INTO hxy.point_account (owner_type) VALUES
    ('PLATFORM_ESCROW'), ('PLATFORM_ISSUER'), ('PLATFORM_AUCTION_HOLD'),
    ('PLATFORM_EXCHANGE_HOLD'), ('PLATFORM_INSURANCE');

-- ---------------------------------------------------------------- 订单
CREATE TABLE hxy.trade_order (
    order_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    listing_id            BIGINT      NOT NULL REFERENCES hxy.listing (listing_id),
    buyer_id              BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    price_snapshot_points BIGINT      NOT NULL,
    status                VARCHAR(20) NOT NULL,
    -- 订单来源：MARKET 一口价下单；AUCTION 拍卖结拍；SPOT 交易所现货成交；FUTURES_DELIVERY 期货到期交割。
    -- 后三种在生成订单时积分已经冻结，订单直接从"待交付"开始，没有付款期限。
    origin                VARCHAR(20) NOT NULL DEFAULT 'MARKET',
    created_at            TIMESTAMPTZ NOT NULL,
    payment_deadline_at   TIMESTAMPTZ,
    paid_at               TIMESTAMPTZ,
    delivered_at          TIMESTAMPTZ,
    auto_complete_at      TIMESTAMPTZ,
    completed_at          TIMESTAMPTZ,
    completion_method     VARCHAR(20),
    canceled_at           TIMESTAMPTZ,
    cancel_reason         VARCHAR(30),
    CONSTRAINT trade_order_price_check CHECK (price_snapshot_points > 0),
    CONSTRAINT trade_order_status_check CHECK (status IN
        ('PENDING_PAYMENT', 'PENDING_DELIVERY', 'PENDING_RECEIPT',
         'UNDER_REVIEW', 'COMPLETED', 'CANCELED', 'PAYMENT_EXPIRED')),
    CONSTRAINT trade_order_method_check CHECK (completion_method IN ('BUYER_CONFIRMED', 'AUTO')),
    CONSTRAINT trade_order_cancel_reason_check CHECK (cancel_reason IN
        ('BUYER_CANCEL_UNPAID', 'BUYER_CANCEL_REQUEST', 'NOT_RECEIVED', 'SELLER_DELIVERY_LATE')),
    CONSTRAINT trade_order_origin_check CHECK (origin IN ('MARKET', 'AUCTION', 'SPOT', 'FUTURES_DELIVERY')),
    CONSTRAINT trade_order_deadline_check CHECK (payment_deadline_at > created_at),
    -- 只有一口价订单有付款期限；其余来源的订单生成时就已付款
    CONSTRAINT trade_order_deadline_shape CHECK ((origin = 'MARKET') = (payment_deadline_at IS NOT NULL)),
    CONSTRAINT trade_order_prepaid_shape CHECK (origin = 'MARKET' OR paid_at IS NOT NULL),
    CONSTRAINT trade_order_completion_together CHECK (
        (completed_at IS NULL) = (completion_method IS NULL)),
    CONSTRAINT trade_order_cancel_together CHECK (
        (canceled_at IS NULL) = (cancel_reason IS NULL)),
    CONSTRAINT trade_order_completed_shape CHECK (
        status <> 'COMPLETED' OR (paid_at IS NOT NULL AND delivered_at IS NOT NULL AND completed_at IS NOT NULL))
);

-- 历史订单可有多笔，但同一商品同时最多一笔有效订单（并发下单的最终防线）。
CREATE UNIQUE INDEX trade_order_one_active_per_listing
    ON hxy.trade_order (listing_id)
    WHERE status IN ('PENDING_PAYMENT', 'PENDING_DELIVERY', 'PENDING_RECEIPT', 'UNDER_REVIEW');

-- ---------------------------------------------------------------- 拍卖（英式加价拍：价高者得）
-- 状态只有"开放 / 成交 / 流拍 / 撤销"四种；"未开始 / 进行中 / 待结拍"由时间推出（视图 v_auction_card），
-- 不重复存储。当前价不存储：由唯一一条领先出价得到。
CREATE TABLE hxy.auction (
    auction_id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    listing_id           BIGINT      NOT NULL REFERENCES hxy.listing (listing_id),
    start_price_points   BIGINT      NOT NULL,
    min_increment_points BIGINT      NOT NULL,
    reserve_price_points BIGINT,
    starts_at            TIMESTAMPTZ NOT NULL,
    original_ends_at     TIMESTAMPTZ NOT NULL,
    ends_at              TIMESTAMPTZ NOT NULL,
    extension_count      INTEGER     NOT NULL DEFAULT 0,
    status               VARCHAR(10) NOT NULL DEFAULT 'OPEN',
    order_id             BIGINT REFERENCES hxy.trade_order (order_id),
    created_at           TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    closed_at            TIMESTAMPTZ,
    CONSTRAINT auction_price_check CHECK (start_price_points > 0 AND min_increment_points > 0),
    CONSTRAINT auction_reserve_check CHECK (
        reserve_price_points IS NULL OR reserve_price_points >= start_price_points),
    -- 防狙击顺延只会推迟结束时间
    CONSTRAINT auction_time_check CHECK (original_ends_at > starts_at AND ends_at >= original_ends_at),
    CONSTRAINT auction_extension_check CHECK (extension_count >= 0),
    CONSTRAINT auction_status_check CHECK (status IN ('OPEN', 'SOLD', 'UNSOLD', 'CANCELED')),
    CONSTRAINT auction_order_shape CHECK ((status = 'SOLD') = (order_id IS NOT NULL)),
    CONSTRAINT auction_closed_shape CHECK ((status = 'OPEN') = (closed_at IS NULL)),
    CONSTRAINT auction_order_key UNIQUE (order_id)
);

-- 一件商品同时最多一场开放的拍卖。
CREATE UNIQUE INDEX auction_one_open_per_listing ON hxy.auction (listing_id) WHERE status = 'OPEN';

CREATE TABLE hxy.auction_bid (
    bid_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    auction_id    BIGINT      NOT NULL REFERENCES hxy.auction (auction_id),
    bidder_id     BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    amount_points BIGINT      NOT NULL,
    placed_at     TIMESTAMPTZ NOT NULL,
    -- LEADING 领先（积分冻结中）/ OUTBID 被超越（已退回）/ WON 中标 / RELEASED 流拍或撤销后退回
    status        VARCHAR(10) NOT NULL DEFAULT 'LEADING',
    CONSTRAINT auction_bid_amount_check CHECK (amount_points > 0),
    CONSTRAINT auction_bid_status_check CHECK (status IN ('LEADING', 'OUTBID', 'WON', 'RELEASED'))
);

-- 同一场拍卖至多一条领先或中标出价：并发出价的最终防线。
CREATE UNIQUE INDEX auction_bid_one_leader ON hxy.auction_bid (auction_id) WHERE status IN ('LEADING', 'WON');

-- ---------------------------------------------------------------- 交易所：品种、合约、挂单、成交、结算价
-- 品种是一类标准化的校园物品（如"校运会门票"），合约是它的一个可交易标的：
-- 现货（SPOT，成交即生成实物订单）或期货（FUTURES，保证金交易、盯市结算、到期实物交割）。
CREATE TABLE hxy.ex_product (
    product_id         INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code               VARCHAR(12)  NOT NULL,
    name               VARCHAR(40)  NOT NULL,
    category_id        INTEGER      NOT NULL REFERENCES hxy.category (category_id),
    unit_desc          VARCHAR(40)  NOT NULL,
    condition_level    SMALLINT     NOT NULL DEFAULT 4,
    description        VARCHAR(200) NOT NULL DEFAULT '',
    tick_size          BIGINT       NOT NULL DEFAULT 1,
    limit_pct          SMALLINT     NOT NULL DEFAULT 10,
    initial_margin_pct SMALLINT     NOT NULL DEFAULT 20,
    maint_margin_pct   SMALLINT     NOT NULL DEFAULT 12,
    status             VARCHAR(10)  NOT NULL DEFAULT 'ACTIVE',
    CONSTRAINT ex_product_code_key UNIQUE (code),
    CONSTRAINT ex_product_code_format CHECK (code ~ '^[A-Z][A-Z0-9]{1,11}$'),
    CONSTRAINT ex_product_condition_check CHECK (condition_level BETWEEN 1 AND 5),
    CONSTRAINT ex_product_tick_check CHECK (tick_size > 0),
    CONSTRAINT ex_product_limit_check CHECK (limit_pct BETWEEN 1 AND 50),
    CONSTRAINT ex_product_margin_check CHECK (0 < maint_margin_pct AND maint_margin_pct < initial_margin_pct
                                              AND initial_margin_pct <= 100),
    CONSTRAINT ex_product_status_check CHECK (status IN ('ACTIVE', 'INACTIVE'))
);

-- 品种关键词：二手市场里同分类、标题含关键词的商品视为"同一类东西"，
-- 用于在市场、拍卖与交易所之间互相给出参考价（视图 v_listing_ex_ref、v_ex_product_market）。
CREATE TABLE hxy.ex_product_keyword (
    product_id INTEGER     NOT NULL REFERENCES hxy.ex_product (product_id),
    keyword    VARCHAR(20) NOT NULL,
    PRIMARY KEY (product_id, keyword),
    CONSTRAINT ex_product_keyword_length CHECK (char_length(btrim(keyword)) >= 2)
);

-- prev_settle_price：上一结算价（现货为上一周期收盘价），涨跌停以它为基准；
-- settle_interval / next_settle_at：结算周期（正式 1 天，演示合约可设为几分钟）。
CREATE TABLE hxy.ex_contract (
    contract_id       INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id        INTEGER     NOT NULL REFERENCES hxy.ex_product (product_id),
    kind              VARCHAR(8)  NOT NULL,
    symbol            VARCHAR(20) NOT NULL,
    delivery_at       TIMESTAMPTZ,
    last_trade_at     TIMESTAMPTZ,
    settle_interval   INTERVAL    NOT NULL DEFAULT INTERVAL '1 day',
    next_settle_at    TIMESTAMPTZ NOT NULL,
    prev_settle_price BIGINT      NOT NULL,
    status            VARCHAR(10) NOT NULL DEFAULT 'TRADING',
    created_at        TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT ex_contract_symbol_key UNIQUE (symbol),
    CONSTRAINT ex_contract_kind_check CHECK (kind IN ('SPOT', 'FUTURES')),
    -- 现货没有交割日；期货必须有，且最后交易时间不晚于交割时间
    CONSTRAINT ex_contract_delivery_shape CHECK (
        (kind = 'SPOT' AND delivery_at IS NULL AND last_trade_at IS NULL)
        OR (kind = 'FUTURES' AND delivery_at IS NOT NULL AND last_trade_at IS NOT NULL AND last_trade_at <= delivery_at)),
    CONSTRAINT ex_contract_price_check CHECK (prev_settle_price > 0),
    CONSTRAINT ex_contract_interval_check CHECK (settle_interval >= INTERVAL '1 minute'),
    CONSTRAINT ex_contract_status_check CHECK (status IN ('TRADING', 'HALTED', 'EXPIRED', 'DELIVERED'))
);

-- 现货每个品种至多一个合约。
CREATE UNIQUE INDEX ex_contract_one_spot_per_product ON hxy.ex_contract (product_id) WHERE kind = 'SPOT';

-- 挂单。price 为限价；市价单存保护价（买：涨停价，卖：跌停价），未成交部分立即撤销（IOC）。
-- filled_qty 是可由成交推出的冗余（撮合时频繁读取），由视图 v_ex_order_audit 校验。
CREATE TABLE hxy.ex_order (
    ex_order_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    contract_id INTEGER     NOT NULL REFERENCES hxy.ex_contract (contract_id),
    user_id     BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    side        VARCHAR(4)  NOT NULL,
    order_type  VARCHAR(6)  NOT NULL DEFAULT 'LIMIT',
    price       BIGINT      NOT NULL,
    qty         INTEGER     NOT NULL,
    filled_qty  INTEGER     NOT NULL DEFAULT 0,
    status      VARCHAR(8)  NOT NULL DEFAULT 'NEW',
    source      VARCHAR(12) NOT NULL DEFAULT 'USER',
    created_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT ex_order_side_check CHECK (side IN ('BUY', 'SELL')),
    CONSTRAINT ex_order_type_check CHECK (order_type IN ('LIMIT', 'MARKET')),
    CONSTRAINT ex_order_price_check CHECK (price > 0),
    CONSTRAINT ex_order_qty_check CHECK (qty BETWEEN 1 AND 1000),
    CONSTRAINT ex_order_filled_check CHECK (filled_qty BETWEEN 0 AND qty),
    CONSTRAINT ex_order_status_check CHECK (status IN ('NEW', 'PARTIAL', 'FILLED', 'CANCELED')),
    -- 状态与成交量一致
    CONSTRAINT ex_order_status_shape CHECK (
        (status = 'NEW' AND filled_qty = 0)
        OR (status = 'PARTIAL' AND filled_qty BETWEEN 1 AND qty - 1)
        OR (status = 'FILLED' AND filled_qty = qty)
        OR (status = 'CANCELED' AND filled_qty < qty)),
    CONSTRAINT ex_order_source_check CHECK (source IN ('USER', 'BOT', 'LIQUIDATION'))
);

-- 逐笔成交，只追加。成交价为被动方（maker）挂单价；现货成交同时生成一张实物订单。
CREATE TABLE hxy.ex_trade (
    ex_trade_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    contract_id   INTEGER     NOT NULL REFERENCES hxy.ex_contract (contract_id),
    buy_order_id  BIGINT      NOT NULL REFERENCES hxy.ex_order (ex_order_id),
    sell_order_id BIGINT      NOT NULL REFERENCES hxy.ex_order (ex_order_id),
    price         BIGINT      NOT NULL,
    qty           INTEGER     NOT NULL,
    taker_side    VARCHAR(4)  NOT NULL,
    executed_at   TIMESTAMPTZ NOT NULL,
    order_id      BIGINT REFERENCES hxy.trade_order (order_id),
    CONSTRAINT ex_trade_price_check CHECK (price > 0),
    CONSTRAINT ex_trade_qty_check CHECK (qty > 0),
    CONSTRAINT ex_trade_taker_check CHECK (taker_side IN ('BUY', 'SELL')),
    CONSTRAINT ex_trade_distinct_orders CHECK (buy_order_id <> sell_order_id),
    CONSTRAINT ex_trade_order_key UNIQUE (order_id)
);

-- 结算价历史：每个结算周期一行（现货为收盘价，用作下一周期的涨跌停基准）。
CREATE TABLE hxy.ex_settlement (
    settlement_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    contract_id   INTEGER     NOT NULL REFERENCES hxy.ex_contract (contract_id),
    price         BIGINT      NOT NULL,
    volume        INTEGER     NOT NULL,
    settled_at    TIMESTAMPTZ NOT NULL,
    CONSTRAINT ex_settlement_price_check CHECK (price > 0),
    CONSTRAINT ex_settlement_volume_check CHECK (volume >= 0),
    CONSTRAINT ex_settlement_key UNIQUE (contract_id, settled_at)
);

-- 期货持仓（净持仓模型）：每人每合约一行，买为正、卖为负，不区分开平仓。
--   cost_points  未结算成本：上次结算后 Σ(带符号成交量 × 成交价)，每次盯市结算后重置为 net_qty × 结算价。
--                本周期盯市盈亏 = net_qty × 结算价 − cost_points；对同一合约全体持仓求和恒为 0（多空守恒）。
--   avg_price    当前方向的开仓均价（展示浮动盈亏用）；opened_at 当前方向持仓的开仓时间（交割配对先后）。
--   realized_pnl 累计已划转的盯市盈亏。
-- 持仓是可由成交推出的冗余快照，由视图 v_ex_position_audit 校验。
CREATE TABLE hxy.ex_position (
    user_id      BIGINT        NOT NULL REFERENCES hxy.app_user (user_id),
    contract_id  INTEGER       NOT NULL REFERENCES hxy.ex_contract (contract_id),
    net_qty      INTEGER       NOT NULL DEFAULT 0,
    cost_points  BIGINT        NOT NULL DEFAULT 0,
    avg_price    NUMERIC(14, 2),
    realized_pnl BIGINT        NOT NULL DEFAULT 0,
    opened_at    TIMESTAMPTZ,
    updated_at   TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, contract_id),
    CONSTRAINT ex_position_open_shape CHECK ((net_qty = 0) = (avg_price IS NULL) AND (net_qty = 0) = (opened_at IS NULL)),
    CONSTRAINT ex_position_avg_check CHECK (avg_price > 0)
);

-- 期货交割记录：到期时多空按开仓先后配对，每一对生成一行。
--   outcome = ORDER          买方付清交割款，生成一张 FUTURES_DELIVERY 订单（之后走交付、收货流程）；
--   outcome = BUYER_DEFAULT  买方凑不足交割款，不交割，买方保证金罚没给卖方。
--   bond_points 卖方履约金快照（= 交割款 × 初始保证金比例），订单结束前一直计入卖方保证金占用；
--               订单因卖方超时未交付被取消时罚没给买方。
CREATE TABLE hxy.ex_delivery (
    delivery_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    contract_id  INTEGER     NOT NULL REFERENCES hxy.ex_contract (contract_id),
    buyer_id     BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    seller_id    BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    qty          INTEGER     NOT NULL,
    price        BIGINT      NOT NULL,
    bond_points  BIGINT      NOT NULL,
    outcome      VARCHAR(16) NOT NULL,
    order_id     BIGINT REFERENCES hxy.trade_order (order_id),
    delivered_at TIMESTAMPTZ NOT NULL,
    CONSTRAINT ex_delivery_qty_check CHECK (qty > 0),
    CONSTRAINT ex_delivery_price_check CHECK (price > 0),
    CONSTRAINT ex_delivery_bond_check CHECK (bond_points >= 0),
    CONSTRAINT ex_delivery_parties_check CHECK (buyer_id <> seller_id),
    CONSTRAINT ex_delivery_outcome_check CHECK (outcome IN ('ORDER', 'BUYER_DEFAULT')),
    CONSTRAINT ex_delivery_order_shape CHECK ((outcome = 'ORDER') = (order_id IS NOT NULL)),
    CONSTRAINT ex_delivery_order_key UNIQUE (order_id)
);

-- ---------------------------------------------------------------- 转移事件类型与记账规则
-- 复式记账的"形状"由数据描述，而不是写死在触发器里：新增一种积分转移只需插入几行规则。
--   ref_kind     该类转移引用哪一种业务对象：NONE 不引用 / ORDER 订单 / BID 拍卖出价 / EX_ORDER 交易所挂单 /
--                SETTLEMENT 期货结算 / DELIVERY 期货交割记录
--   amount_rule  每条流水金额的要求：ANY 不限 / ORDER_PRICE 等于订单价格快照 / BID_AMOUNT 等于出价金额 /
--                EX_ORDER_HOLD 等于挂单数量 × 限价（买单冻结）/ ORDER_INFLOW 转入合计等于订单价格快照（多腿付款）
--   order_origin 引用订单时，订单必须是哪种来源（为空则不限）：一口价订单只能 PAYMENT，拍卖订单只能 AUCTION_PAYMENT
--   min_legs、max_legs  一次转移的流水条数范围（普通转账恰好 2 条；期货盯市结算可为多条）
CREATE TABLE hxy.transfer_event_type (
    event_type   VARCHAR(24) PRIMARY KEY,
    ref_kind     VARCHAR(10) NOT NULL,
    amount_rule  VARCHAR(16) NOT NULL DEFAULT 'ANY',
    order_origin VARCHAR(20),
    min_legs     SMALLINT    NOT NULL DEFAULT 2,
    max_legs     SMALLINT    NOT NULL DEFAULT 2,
    description  VARCHAR(60) NOT NULL,
    CONSTRAINT transfer_event_ref_kind_check CHECK (ref_kind IN ('NONE', 'ORDER', 'BID', 'EX_ORDER', 'SETTLEMENT', 'DELIVERY')),
    CONSTRAINT transfer_event_amount_rule_check CHECK (amount_rule IN ('ANY', 'ORDER_PRICE', 'BID_AMOUNT', 'EX_ORDER_HOLD', 'ORDER_INFLOW')),
    CONSTRAINT transfer_event_origin_shape CHECK (order_origin IS NULL OR ref_kind = 'ORDER'),
    CONSTRAINT transfer_event_legs_check CHECK (2 <= min_legs AND min_legs <= max_legs)
);

-- 每条规则：某类事件中，某类账户允许出现在哪个方向（-1 转出，+1 转入）；
-- party 进一步要求用户账户必须属于订单的买家、卖家，出价的出价人，或挂单的下单人（TRADER）；
-- SELF 要求同一转移里的用户类账户都属于同一个用户（可用积分 ⇄ 自己的保证金）。
CREATE TABLE hxy.transfer_rule (
    event_type VARCHAR(24) NOT NULL REFERENCES hxy.transfer_event_type (event_type),
    owner_type VARCHAR(30) NOT NULL,
    direction  SMALLINT    NOT NULL,
    party      VARCHAR(10) NOT NULL DEFAULT 'ANY',
    PRIMARY KEY (event_type, owner_type, direction),
    CONSTRAINT transfer_rule_direction_check CHECK (direction IN (-1, 1)),
    CONSTRAINT transfer_rule_party_check CHECK (party IN ('ANY', 'BUYER', 'SELLER', 'BIDDER', 'TRADER', 'SELF')),
    CONSTRAINT transfer_rule_party_shape CHECK (party = 'ANY' OR owner_type IN ('USER', 'USER_MARGIN'))
);

INSERT INTO hxy.transfer_event_type (event_type, ref_kind, amount_rule, order_origin, description) VALUES
    ('GRANT',           'NONE',  'ANY',         NULL,      '注册发放演示积分'),
    ('PAYMENT',         'ORDER', 'ORDER_PRICE', 'MARKET',  '买家付款进入平台托管'),
    ('SETTLEMENT',      'ORDER', 'ORDER_PRICE', NULL,      '交易完成，托管转给卖家'),
    ('REFUND',          'ORDER', 'ORDER_PRICE', NULL,      '订单取消，托管原额退回买家'),
    ('BID_HOLD',        'BID',   'BID_AMOUNT',  NULL,      '拍卖出价，积分冻结'),
    ('BID_RELEASE',     'BID',   'BID_AMOUNT',  NULL,      '出价被超越、流拍或撤销，冻结退回'),
    ('AUCTION_PAYMENT', 'ORDER', 'ORDER_PRICE', 'AUCTION', '拍卖成交，冻结的出价转入订单托管'),
    ('SPOT_HOLD',       'EX_ORDER', 'EX_ORDER_HOLD', NULL, '现货买单挂单，冻结 数量 × 限价'),
    ('SPOT_RELEASE',    'EX_ORDER', 'ANY',           NULL, '现货买单撤单或成交价优于限价，冻结退回'),
    ('SPOT_PAYMENT',    'ORDER',    'ORDER_PRICE',  'SPOT', '现货成交，冻结转入订单托管'),
    ('MARGIN_IN',       'NONE',     'ANY',          NULL,   '期货保证金：可用积分转入保证金'),
    ('MARGIN_OUT',      'NONE',     'ANY',          NULL,   '期货保证金：超出占用的部分退回可用'),
    ('INSURANCE_FUND',  'NONE',     'ANY',          NULL,   '发行账户向风险准备金注资'),
    ('INSURANCE_COVER', 'SETTLEMENT', 'ANY',        NULL,   '穿仓：风险准备金补足亏损方保证金'),
    ('DEFAULT_PENALTY', 'DELIVERY', 'ANY',          NULL,   '交割违约：违约方保证金罚没给守约方');

-- 多腿事件：盯市结算每个有盈亏的持仓一条流水；交割付款可由保证金与可用积分共同凑足。
INSERT INTO hxy.transfer_event_type (event_type, ref_kind, amount_rule, order_origin, min_legs, max_legs, description) VALUES
    ('VARIATION',        'SETTLEMENT', 'ANY',          NULL,               2, 10000, '期货盯市结算：亏损方保证金划给盈利方，合计为 0'),
    ('DELIVERY_PAYMENT', 'ORDER',      'ORDER_INFLOW', 'FUTURES_DELIVERY', 2, 3,     '期货交割：买方保证金与可用积分付交割款进入托管');

INSERT INTO hxy.transfer_rule (event_type, owner_type, direction, party) VALUES
    ('GRANT',           'PLATFORM_ISSUER',       -1, 'ANY'),
    ('GRANT',           'USER',                   1, 'ANY'),
    ('PAYMENT',         'USER',                  -1, 'BUYER'),
    ('PAYMENT',         'PLATFORM_ESCROW',        1, 'ANY'),
    ('SETTLEMENT',      'PLATFORM_ESCROW',       -1, 'ANY'),
    ('SETTLEMENT',      'USER',                   1, 'SELLER'),
    ('REFUND',          'PLATFORM_ESCROW',       -1, 'ANY'),
    ('REFUND',          'USER',                   1, 'BUYER'),
    ('BID_HOLD',        'USER',                  -1, 'BIDDER'),
    ('BID_HOLD',        'PLATFORM_AUCTION_HOLD',  1, 'ANY'),
    ('BID_RELEASE',     'PLATFORM_AUCTION_HOLD', -1, 'ANY'),
    ('BID_RELEASE',     'USER',                   1, 'BIDDER'),
    ('AUCTION_PAYMENT', 'PLATFORM_AUCTION_HOLD', -1, 'ANY'),
    ('AUCTION_PAYMENT', 'PLATFORM_ESCROW',        1, 'ANY'),
    ('SPOT_HOLD',       'USER',                  -1, 'TRADER'),
    ('SPOT_HOLD',       'PLATFORM_EXCHANGE_HOLD', 1, 'ANY'),
    ('SPOT_RELEASE',    'PLATFORM_EXCHANGE_HOLD',-1, 'ANY'),
    ('SPOT_RELEASE',    'USER',                   1, 'TRADER'),
    ('SPOT_PAYMENT',    'PLATFORM_EXCHANGE_HOLD',-1, 'ANY'),
    ('SPOT_PAYMENT',    'PLATFORM_ESCROW',        1, 'ANY'),
    ('MARGIN_IN',       'USER',                  -1, 'SELF'),
    ('MARGIN_IN',       'USER_MARGIN',            1, 'SELF'),
    ('MARGIN_OUT',      'USER_MARGIN',           -1, 'SELF'),
    ('MARGIN_OUT',      'USER',                   1, 'SELF'),
    ('INSURANCE_FUND',  'PLATFORM_ISSUER',       -1, 'ANY'),
    ('INSURANCE_FUND',  'PLATFORM_INSURANCE',     1, 'ANY'),
    ('INSURANCE_COVER', 'PLATFORM_INSURANCE',    -1, 'ANY'),
    ('INSURANCE_COVER', 'USER_MARGIN',            1, 'ANY'),
    ('VARIATION',       'USER_MARGIN',           -1, 'ANY'),
    ('VARIATION',       'USER_MARGIN',            1, 'ANY'),
    ('DELIVERY_PAYMENT','USER_MARGIN',           -1, 'BUYER'),
    ('DELIVERY_PAYMENT','USER',                  -1, 'BUYER'),
    ('DELIVERY_PAYMENT','PLATFORM_ESCROW',        1, 'ANY'),
    ('DEFAULT_PENALTY', 'USER_MARGIN',           -1, 'ANY'),
    ('DEFAULT_PENALTY', 'USER',                   1, 'ANY');

-- ---------------------------------------------------------------- 积分转移（一次转账事件）
-- 业务引用采用"排他弧"：每个转移至多引用一个业务对象（订单、拍卖出价、交易所挂单、期货结算或交割记录），
-- 应引用哪一种由事件类型的 ref_kind 决定，由触发器 transfer_ref_shape 校验。
CREATE TABLE hxy.point_transfer (
    transfer_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type  VARCHAR(24) NOT NULL REFERENCES hxy.transfer_event_type (event_type),
    occurred_at TIMESTAMPTZ NOT NULL,
    order_id    BIGINT REFERENCES hxy.trade_order (order_id),
    bid_id      BIGINT REFERENCES hxy.auction_bid (bid_id),
    ex_order_id BIGINT REFERENCES hxy.ex_order (ex_order_id),
    settlement_id BIGINT REFERENCES hxy.ex_settlement (settlement_id),
    delivery_id BIGINT REFERENCES hxy.ex_delivery (delivery_id),
    CONSTRAINT point_transfer_one_ref CHECK (num_nonnulls(order_id, bid_id, ex_order_id, settlement_id, delivery_id) <= 1),
    CONSTRAINT point_transfer_order_event_key UNIQUE (order_id, event_type),
    -- 同一出价至多冻结一次、退回一次
    CONSTRAINT point_transfer_bid_event_key UNIQUE (bid_id, event_type)
);

-- 每次结算至多一笔盯市划转；每条交割记录至多罚没一次。
CREATE UNIQUE INDEX point_transfer_one_variation_per_settlement
    ON hxy.point_transfer (settlement_id) WHERE event_type = 'VARIATION';
CREATE UNIQUE INDEX point_transfer_one_penalty_per_delivery
    ON hxy.point_transfer (delivery_id) WHERE event_type = 'DEFAULT_PENALTY';

-- 每张现货买单只冻结一次（退回可以多次：每次成交价格改善一次、撤单一次）。
CREATE UNIQUE INDEX point_transfer_one_hold_per_ex_order ON hxy.point_transfer (ex_order_id) WHERE event_type = 'SPOT_HOLD';

-- 一个订单的结算与退款只能二选一。
CREATE UNIQUE INDEX point_transfer_one_terminal_per_order
    ON hxy.point_transfer (order_id) WHERE event_type IN ('SETTLEMENT', 'REFUND');

-- ---------------------------------------------------------------- 积分流水明细（复式记账的一侧）
CREATE TABLE hxy.balance_ledger (
    ledger_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transfer_id  BIGINT NOT NULL REFERENCES hxy.point_transfer (transfer_id),
    account_id   BIGINT NOT NULL REFERENCES hxy.point_account (account_id),
    delta_points BIGINT NOT NULL,
    CONSTRAINT balance_ledger_delta_check CHECK (delta_points <> 0),
    CONSTRAINT balance_ledger_side_key UNIQUE (transfer_id, account_id)
);

-- ---------------------------------------------------------------- 价格历史（商品的弱实体）
CREATE TABLE hxy.price_history (
    history_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    listing_id   BIGINT      NOT NULL REFERENCES hxy.listing (listing_id) ON DELETE CASCADE,
    price_points BIGINT      NOT NULL,
    change_type  VARCHAR(10) NOT NULL,
    changed_at   TIMESTAMPTZ NOT NULL,
    CONSTRAINT price_history_price_check CHECK (price_points > 0),
    CONSTRAINT price_history_type_check CHECK (change_type IN ('INITIAL', 'REPRICE'))
);

CREATE UNIQUE INDEX price_history_one_initial_per_listing
    ON hxy.price_history (listing_id) WHERE change_type = 'INITIAL';

-- ---------------------------------------------------------------- 异常核实
CREATE TABLE hxy.order_review (
    review_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id        BIGINT      NOT NULL REFERENCES hxy.trade_order (order_id),
    reason          VARCHAR(30) NOT NULL,
    previous_status VARCHAR(20) NOT NULL,
    opened_at       TIMESTAMPTZ NOT NULL,
    decision        VARCHAR(10),
    resolved_at     TIMESTAMPTZ,
    admin_id        BIGINT REFERENCES hxy.app_user (user_id),
    CONSTRAINT order_review_reason_check CHECK (reason IN
        ('BUYER_CANCEL_REQUEST', 'NOT_RECEIVED', 'SELLER_DELIVERY_LATE')),
    CONSTRAINT order_review_previous_check CHECK (previous_status IN ('PENDING_DELIVERY', 'PENDING_RECEIPT')),
    CONSTRAINT order_review_decision_check CHECK (decision IN ('CANCEL', 'CONTINUE')),
    CONSTRAINT order_review_resolution_together CHECK (
        (decision IS NULL AND resolved_at IS NULL AND admin_id IS NULL)
        OR (decision IS NOT NULL AND resolved_at IS NOT NULL AND admin_id IS NOT NULL))
);

CREATE UNIQUE INDEX order_review_one_open_per_order
    ON hxy.order_review (order_id) WHERE resolved_at IS NULL;

-- ---------------------------------------------------------------- 评分事件
-- 买家奖励分与卖家信誉分的变动记录，与可消费的演示积分完全分开。
CREATE TABLE hxy.score_event (
    score_event_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id       BIGINT      NOT NULL REFERENCES hxy.trade_order (order_id),
    user_id        BIGINT      NOT NULL REFERENCES hxy.app_user (user_id),
    score_type     VARCHAR(20) NOT NULL,
    reason         VARCHAR(30) NOT NULL,
    delta_score    INTEGER     NOT NULL,
    occurred_at    TIMESTAMPTZ NOT NULL,
    operator_id    BIGINT REFERENCES hxy.app_user (user_id),
    CONSTRAINT score_event_type_check CHECK (score_type IN ('BUYER_REWARD', 'SELLER_REPUTATION')),
    CONSTRAINT score_event_reason_check CHECK (reason IN ('COMPLETION', 'VERIFIED_DELIVERY_LATE')),
    CONSTRAINT score_event_once_key UNIQUE (order_id, score_type, reason)
);

COMMIT;
