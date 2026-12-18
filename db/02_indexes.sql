-- 航小鱼：物理设计 —— 查询用索引
-- 主键、UNIQUE 约束会自动建立 B+ 树索引；01_schema.sql 中的部分唯一索引用于保证业务规则。
-- PostgreSQL 不会自动为外键列建索引，下面按实际查询补充。全部为默认的 B-tree 索引。

BEGIN;

-- 市场首页：按状态筛选、按发布时间倒序分页。
CREATE INDEX listing_status_created_idx ON hxy.listing (status, created_at DESC);
-- 分类浏览、估价时按分类统计成交样本。
CREATE INDEX listing_category_status_idx ON hxy.listing (category_id, status);
-- 卖家"我的商品"、订单视图联结卖家、信誉统计。
CREATE INDEX listing_seller_idx ON hxy.listing (seller_id);

-- 买家"我的订单"。
CREATE INDEX trade_order_buyer_idx ON hxy.trade_order (buyer_id, order_id DESC);
-- 商品详情页查询该商品的历史订单、删除商品前检查是否成交过。
CREATE INDEX trade_order_listing_idx ON hxy.trade_order (listing_id);
-- 定时任务：只索引需要扫描的那一小部分订单（部分索引）。
CREATE INDEX trade_order_payment_due_idx ON hxy.trade_order (payment_deadline_at)
    WHERE status = 'PENDING_PAYMENT';
CREATE INDEX trade_order_auto_complete_due_idx ON hxy.trade_order (auto_complete_at)
    WHERE status = 'PENDING_RECEIPT';
CREATE INDEX trade_order_delivery_due_idx ON hxy.trade_order (paid_at)
    WHERE status = 'PENDING_DELIVERY';
-- 估价：按完成时间取近期成交样本。
CREATE INDEX trade_order_completed_idx ON hxy.trade_order (completed_at)
    WHERE status = 'COMPLETED';

-- 账户流水页：某账户的全部明细。
CREATE INDEX balance_ledger_account_idx ON hxy.balance_ledger (account_id);

-- 账户汇总：某用户某类评分的合计。
CREATE INDEX score_event_user_type_idx ON hxy.score_event (user_id, score_type);

-- 商品详情页的价格走势。
CREATE INDEX price_history_listing_time_idx ON hxy.price_history (listing_id, changed_at);

-- 管理员核实列表：未处理的核实单按提交时间排序。
CREATE INDEX order_review_open_idx ON hxy.order_review (opened_at) WHERE resolved_at IS NULL;
CREATE INDEX order_review_order_idx ON hxy.order_review (order_id);

-- "我的收藏"按用户已由主键 (user_id, listing_id) 覆盖；商品被删除时按 listing_id 级联需要此索引。
CREATE INDEX favorite_listing_idx ON hxy.favorite (listing_id);

-- 估价历史。
CREATE INDEX valuation_requester_idx ON hxy.valuation (requester_id, created_at DESC);

-- 拍卖：结拍任务与拍卖大厅只扫描开放中的拍卖，按结束时间排序（部分索引）。
CREATE INDEX auction_open_ends_idx ON hxy.auction (ends_at) WHERE status = 'OPEN';
-- 商品详情查询该商品的拍卖记录、删除商品前检查。
CREATE INDEX auction_listing_idx ON hxy.auction (listing_id);
-- 拍卖详情的出价记录（按出价先后倒序）。
CREATE INDEX auction_bid_auction_idx ON hxy.auction_bid (auction_id, bid_id DESC);
-- "我参与的拍卖"。
CREATE INDEX auction_bid_bidder_idx ON hxy.auction_bid (bidder_id, placed_at DESC);

-- 交易所盘口：只索引有效挂单（部分索引）。撮合时 ORDER BY price, ex_order_id LIMIT 1
-- 直接沿索引顺序取最优对手，价格优先、时间优先由索引顺序天然保证。
CREATE INDEX ex_book_bid ON hxy.ex_order (contract_id, price DESC, ex_order_id)
    WHERE side = 'BUY' AND status IN ('NEW', 'PARTIAL');
CREATE INDEX ex_book_ask ON hxy.ex_order (contract_id, price ASC, ex_order_id)
    WHERE side = 'SELL' AND status IN ('NEW', 'PARTIAL');
-- 我的委托。
CREATE INDEX ex_order_user_idx ON hxy.ex_order (user_id, ex_order_id DESC);
-- 逐笔成交、K 线、24 小时统计、最新价。
CREATE INDEX ex_trade_contract_time_idx ON hxy.ex_trade (contract_id, executed_at DESC, ex_trade_id DESC);
-- 成交量审计：按挂单查成交。
CREATE INDEX ex_trade_buy_order_idx ON hxy.ex_trade (buy_order_id);
CREATE INDEX ex_trade_sell_order_idx ON hxy.ex_trade (sell_order_id);
-- 按挂单查积分转移（冻结、退回）。
CREATE INDEX point_transfer_ex_order_idx ON hxy.point_transfer (ex_order_id) WHERE ex_order_id IS NOT NULL;
CREATE INDEX point_transfer_settlement_idx ON hxy.point_transfer (settlement_id) WHERE settlement_id IS NOT NULL;
CREATE INDEX point_transfer_delivery_idx ON hxy.point_transfer (delivery_id) WHERE delivery_id IS NOT NULL;

-- 期货：结算与交割按合约扫描有效持仓（部分索引，只含未平仓或未结算的持仓）
CREATE INDEX ex_position_open_idx ON hxy.ex_position (contract_id, user_id) WHERE net_qty <> 0 OR cost_points <> 0;
-- 保证金占用计算：卖方未结束交割订单的履约金
CREATE INDEX ex_delivery_seller_idx ON hxy.ex_delivery (seller_id);
CREATE INDEX ex_delivery_contract_idx ON hxy.ex_delivery (contract_id);

COMMIT;
