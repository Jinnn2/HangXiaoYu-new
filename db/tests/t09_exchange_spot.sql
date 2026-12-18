-- t09 交易所现货：上市、价格校验、价格优先 / 时间优先、部分成交、市价单、防自成交、撤单、
--     成交生成订单并走完履约、结算周期滚动、K 线、篡改防护

-- 上市与下单校验
DO $t$
DECLARE admin BIGINT; u BIGINT; poor BIGINT; prod INTEGER; c INTEGER;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    u := hxy_test.new_user('90001'); poor := hxy_test.new_user('90002', 50);
    PERFORM hxy_test.fails(format('SELECT hxy.ex_create_product(%s, ''XX'', ''测试'', 1, ''张'')', u), '管理员', '只有管理员能新增品种');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_create_product(%s, ''bad code!'', ''测试'', 1, ''张'')', admin),
                           'ex_product_code_format', '品种代码只能是大写字母和数字');
    prod := hxy.ex_create_product(admin, 'SPORT', '校运会门票', 1, '张', 5::SMALLINT, '看台区');
    c := hxy.ex_list_spot(admin, prod, 100);
    PERFORM hxy_test.fails(format('SELECT hxy.ex_list_spot(%s, %s, 100)', admin, prod),
                           '已有现货合约', '每个品种至多一个现货合约');
    PERFORM hxy_test.ok((SELECT limit_down = 90 AND limit_up = 110 FROM hxy.ex_price_band(c)),
                        '涨跌停 = 参考价 100 ±10%：[90, 110]');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''BUY'', ''LIMIT'', 111, 1)', c, u), '涨跌停', '超过涨停价的委托被拒绝');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''SELL'', ''LIMIT'', 89, 1)', c, u), '涨跌停', '低于跌停价的委托被拒绝');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''BUY'', ''LIMIT'', 100, 0)', c, u), '1 到 1000', '数量至少为 1');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''BUY'', ''LIMIT'', 100, 1)', c, poor), '积分不足', '买单冻结不足时拒绝');
    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.ex_order WHERE user_id = poor), '被拒绝的委托整体回滚，不留挂单');
    PERFORM hxy.ex_set_contract_status(admin, c, 'HALTED');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''SELL'', ''LIMIT'', 100, 1)', c, u), '不可交易', '暂停交易的合约不能下单');
    PERFORM hxy.ex_set_contract_status(admin, c, 'TRADING');
END $t$;

-- 撮合：价格优先、时间优先、价格改善、部分成交、市价单、防自成交、撤单
DO $t$
DECLARE c INTEGER; s1 BIGINT; s2 BIGINT; b1 BIGINT; b2 BIGINT; oa BIGINT; ob BIGINT; oc BIGINT; o BIGINT; o2 BIGINT; hold BIGINT;
BEGIN
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'SPORT');
    s1 := hxy_test.new_user('90011'); s2 := hxy_test.new_user('90012');
    b1 := hxy_test.new_user('90013'); b2 := hxy_test.new_user('90014');
    hold := hxy_test.acct('PLATFORM_EXCHANGE_HOLD');

    oa := hxy.ex_place_order(c, s1, 'SELL', 'LIMIT', 105, 2);
    ob := hxy.ex_place_order(c, s2, 'SELL', 'LIMIT', 103, 3);
    oc := hxy.ex_place_order(c, s1, 'SELL', 'LIMIT', 103, 1);
    PERFORM hxy_test.ok(hxy_test.balance(s1) = 500 AND hxy_test.balance(s2) = 500, '卖单不冻结积分');
    PERFORM hxy_test.ok((SELECT qty FROM hxy.v_ex_book WHERE contract_id = c AND side = 'SELL' AND price = 103) = 4,
                        '盘口按价位聚合：103 档共 4 张');

    o := hxy.ex_place_order(c, b1, 'BUY', 'LIMIT', 104, 4);
    PERFORM hxy_test.ok((SELECT string_agg(sell_order_id || ':' || qty || '@' || price, ',' ORDER BY ex_trade_id)
                           FROM hxy.ex_trade WHERE buy_order_id = o) = ob || ':3@103,' || oc || ':1@103',
                        '价格优先、时间优先：先吃 103 档较早的卖单，再吃同价位较晚的，105 档不动');
    PERFORM hxy_test.ok((SELECT status FROM hxy.ex_order WHERE ex_order_id = o) = 'FILLED'
                        AND (SELECT status FROM hxy.ex_order WHERE ex_order_id = oa) = 'NEW',
                        '买单全部成交；更差价位的卖单仍在盘口');
    PERFORM hxy_test.ok(hxy_test.balance(b1) = 500 - 4 * 103,
                        '按限价 104 冻结、按成交价 103 付款，价格改善的差额已退回');
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.trade_order tor JOIN hxy.ex_trade t ON t.order_id = tor.order_id
                          WHERE t.buy_order_id = o AND tor.origin = 'SPOT' AND tor.status = 'PENDING_DELIVERY'
                            AND tor.buyer_id = b1) = 2,
                        '每笔成交生成一张已付款、待交付的现货订单');
    PERFORM hxy_test.ok((SELECT l.seller_id = s2 AND l.relist_blocked AND l.current_price_points = 309 AND l.status = 'TRADING'
                           FROM hxy.ex_trade t JOIN hxy.trade_order tor ON tor.order_id = t.order_id
                           JOIN hxy.listing l ON l.listing_id = tor.listing_id
                          WHERE t.sell_order_id = ob),
                        '现货商品归卖方、金额 = 3 × 103、禁止再售（不会流入二手市场）');
    PERFORM hxy_test.ok((SELECT balance_points FROM hxy.point_account WHERE account_id = hold) = 0
                        AND hxy_test.books_balanced(), '买单成交完毕后交易所冻结为 0，账目平衡');

    -- 部分成交：剩余部分留在盘口，冻结只剩剩余部分
    o := hxy.ex_place_order(c, b2, 'BUY', 'LIMIT', 105, 3);
    PERFORM hxy_test.ok((SELECT status || '/' || filled_qty FROM hxy.ex_order WHERE ex_order_id = o) = 'PARTIAL/2'
                        AND (SELECT balance_points FROM hxy.point_account WHERE account_id = hold) = 105
                        AND hxy_test.books_balanced(),
                        '部分成交：成交 2、剩余 1 挂在 105，冻结 = 1 × 105，对账一致');

    -- 市价卖单：吃掉 105 的 1 张后没有买盘，剩余立即撤销
    o2 := hxy.ex_place_order(c, s2, 'SELL', 'MARKET', NULL, 2);
    PERFORM hxy_test.ok((SELECT status || '/' || filled_qty || '/' || price FROM hxy.ex_order WHERE ex_order_id = o2) = 'CANCELED/1/90'
                        AND (SELECT status FROM hxy.ex_order WHERE ex_order_id = o) = 'FILLED',
                        '市价单以跌停价 90 为保护价，成交 1 张后剩余撤销（IOC）');
    PERFORM hxy_test.ok((SELECT price FROM hxy.ex_trade WHERE sell_order_id = o2) = 105, '成交价取被动方挂单价 105');

    -- 防自成交：自己的卖单遇到自己的买单时撤掉旧的买单
    o := hxy.ex_place_order(c, s1, 'BUY', 'LIMIT', 95, 1);
    o2 := hxy.ex_place_order(c, s1, 'SELL', 'LIMIT', 95, 1);
    PERFORM hxy_test.ok((SELECT status FROM hxy.ex_order WHERE ex_order_id = o) = 'CANCELED'
                        AND (SELECT status FROM hxy.ex_order WHERE ex_order_id = o2) = 'NEW'
                        AND NOT EXISTS (SELECT 1 FROM hxy.ex_trade WHERE buy_order_id = o),
                        '防自成交：撤掉自己的旧买单、不产生成交，新卖单挂入盘口');
    PERFORM hxy_test.ok(hxy_test.balance(s1) = 500, '被撤的买单冻结原额退回');

    -- 撤单
    o := hxy.ex_place_order(c, b2, 'BUY', 'LIMIT', 92, 2);
    PERFORM hxy_test.fails(format('SELECT hxy.ex_cancel_order(%s, %s)', o, b1), '只能撤销自己的挂单', '不能撤销别人的挂单');
    PERFORM hxy.ex_cancel_order(o, b2);
    PERFORM hxy_test.ok(hxy_test.balance(b2) = 500 - 3 * 105, '撤单后冻结退回');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_cancel_order(%s, %s)', o, b2), '已结束', '已撤销的挂单不能再撤');

    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.v_ex_order_audit WHERE filled_qty <> traded_qty),
                        '每张挂单的成交量 = 它参与的成交数量之和');
    PERFORM hxy_test.ok((SELECT best_ask FROM hxy.v_ex_ticker WHERE contract_id = c) = 95
                        AND (SELECT last_price FROM hxy.v_ex_ticker WHERE contract_id = c) = 105
                        AND (SELECT volume_24h FROM hxy.v_ex_ticker WHERE contract_id = c) = 7,
                        '行情：卖一 95、最新价 105、24 小时成交 7 张');
    PERFORM hxy_test.ok((SELECT SUM(volume) FROM hxy.ex_candles(c, INTERVAL '1 minute')) = 7, 'K 线成交量合计 = 成交总量');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '撮合全过程账目平衡');
END $t$;

-- 现货订单履约、核实取消、结算周期滚动
DO $t$
DECLARE c INTEGER; o BIGINT; seller BIGINT; buyer BIGINT; before BIGINT; l BIGINT; admin BIGINT; r BIGINT;
BEGIN
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'SPORT');
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    SELECT t.order_id, xs.user_id, xb.user_id INTO o, seller, buyer
      FROM hxy.ex_trade t JOIN hxy.ex_order xs ON xs.ex_order_id = t.sell_order_id
      JOIN hxy.ex_order xb ON xb.ex_order_id = t.buy_order_id
     ORDER BY t.ex_trade_id LIMIT 1;
    before := hxy_test.balance(seller);
    PERFORM hxy.mark_order_delivered(o, seller);
    PERFORM hxy.complete_order(o, 'BUYER_CONFIRMED', buyer);
    PERFORM hxy_test.ok(hxy_test.balance(seller) = before + 309, '现货订单走同一套交付、确认收货流程，卖方收到 309');

    SELECT t.order_id, xb.user_id INTO o, buyer FROM hxy.ex_trade t JOIN hxy.ex_order xb ON xb.ex_order_id = t.buy_order_id
     ORDER BY t.ex_trade_id DESC LIMIT 1;
    before := hxy_test.balance(buyer);
    r := hxy.open_order_review(o, 'BUYER_CANCEL_REQUEST', buyer);
    PERFORM hxy.resolve_order_review(r, admin, 'CANCEL');
    l := (SELECT listing_id FROM hxy.trade_order WHERE order_id = o);
    PERFORM hxy_test.ok(hxy_test.balance(buyer) = before + 105 AND hxy.release_relist_buffers() = 0
                        AND (SELECT status FROM hxy.listing WHERE listing_id = l) = 'RELIST_BUFFER',
                        '现货订单取消后原额退款；现货商品禁止再售，不会被自动重新上架');

    UPDATE hxy.ex_contract SET next_settle_at = clock_timestamp() WHERE contract_id = c;
    PERFORM hxy_test.ok(hxy.ex_roll_settlements() = 1, '到期的结算周期被滚动');
    PERFORM hxy_test.ok((SELECT prev_settle_price FROM hxy.ex_contract WHERE contract_id = c) = 105
                        AND (SELECT price FROM hxy.ex_settlement WHERE contract_id = c ORDER BY settled_at DESC LIMIT 1) = 105
                        AND (SELECT next_settle_at > clock_timestamp() FROM hxy.ex_contract WHERE contract_id = c),
                        '收盘价 105 成为新的参考价，下一结算时间顺延');
    PERFORM hxy_test.ok((SELECT limit_down = 95 AND limit_up = 115 FROM hxy.ex_price_band(c)), '涨跌停随参考价更新为 [95, 115]');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '履约、退款与结算后账目平衡');
END $t$;

-- 封禁与篡改防护
DO $t$
DECLARE c INTEGER; admin BIGINT; u BIGINT; o BIGINT; t BIGINT; other BIGINT; market_order BIGINT;
BEGIN
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'SPORT');
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    u := hxy_test.new_user('90021'); other := hxy_test.new_user('90022');
    PERFORM hxy.ex_place_order(c, other, 'BUY', 'LIMIT', 95, 1);  -- 先吃掉盘口上 95 的卖单，让下面的买单挂在盘口
    o := hxy.ex_place_order(c, u, 'BUY', 'LIMIT', 96, 2);
    PERFORM hxy.set_user_status(admin, u, 'BANNED');
    PERFORM hxy_test.ok((SELECT status FROM hxy.ex_order WHERE ex_order_id = o) = 'CANCELED' AND hxy_test.balance(u) = 500,
                        '封禁用户：其挂单全部撤销，冻结退回');

    o := hxy.ex_place_order(c, other, 'BUY', 'LIMIT', 97, 1);
    t := (SELECT ex_trade_id FROM hxy.ex_trade ORDER BY ex_trade_id LIMIT 1);
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_order SET price = 1 WHERE ex_order_id = %s', o), '不可修改', '挂单价格不可修改');
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_order SET status = ''NEW'', filled_qty = 0 WHERE ex_order_id = (SELECT buy_order_id FROM hxy.ex_trade WHERE ex_trade_id = %s)', t),
                           '已结束', '已成交的挂单不可回退');
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_order SET status = ''FILLED'' WHERE ex_order_id = %s', o),
                           'ex_order_status_shape', '状态必须与成交量一致');
    PERFORM hxy_test.fails(format('DELETE FROM hxy.ex_trade WHERE ex_trade_id = %s', t), '不可修改或删除', '成交记录只追加');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.ex_trade (contract_id, buy_order_id, sell_order_id, price, qty, taker_side, executed_at) '
                                  'SELECT contract_id, buy_order_id, sell_order_id, 1, 1, ''BUY'', now() FROM hxy.ex_trade WHERE ex_trade_id = %s', t),
                           '不在', '直接插入价格越界的成交被触发器拒绝');
    market_order := hxy.place_order(hxy.create_listing(hxy_test.new_user('90023'), 1, '一口价商品', '', 4::SMALLINT, 10, 10), other);
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''SPOT_PAYMENT'', %s, ARRAY[[%s,-10],[%s,10]])',
                                  market_order, hxy_test.acct('PLATFORM_EXCHANGE_HOLD'), hxy_test.acct('PLATFORM_ESCROW')),
                           '只能用于来源为 SPOT', '现货付款只能用于现货订单');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.point_transfer (event_type, occurred_at, ex_order_id) VALUES (''SPOT_HOLD'', now(), %s)', o),
                           'point_transfer_one_hold_per_ex_order', '同一买单只能冻结一次');
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_contract SET symbol = ''X'' WHERE contract_id = %s', c), '不可修改', '合约代码不可修改');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '篡改尝试后账目平衡');
END $t$;

-- 市场 ⇄ 交易所的"桥"：同分类且标题含品种关键词的商品互相给出参考价
DO $t$
DECLARE admin BIGINT; u BIGINT; prod INTEGER; c INTEGER; l1 BIGINT; l2 BIGINT; l3 BIGINT; l4 BIGINT;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    u := hxy_test.new_user('90101');
    prod := hxy.ex_create_product(admin, 'CALC', '高数教材', 2, '本', p_keywords => ARRAY['高等数学', '高数', '高数']);
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.ex_product_keyword WHERE product_id = prod) = 2, '品种关键词去重后存为两行');
    c := hxy.ex_list_spot(admin, prod, 25);
    PERFORM hxy.ex_place_order(c, u, 'SELL', 'LIMIT', 24, 1);
    PERFORM hxy.ex_place_order(c, hxy_test.new_user('90102'), 'BUY', 'LIMIT', 24, 1);
    l1 := hxy.create_listing(u, 2, '高等数学 同济第八版 上册', '', 4::SMALLINT, 52, 18);
    l2 := hxy.create_listing(u, 2, '高数辅导讲义', '', 4::SMALLINT, 30, 12);
    l3 := hxy.create_listing(u, 1, '高等数学 计算器贴纸', '', 4::SMALLINT, NULL, 5);   -- 分类不同，不匹配
    l4 := hxy.create_listing(u, 2, '线性代数', '', 4::SMALLINT, NULL, 9);              -- 不含关键词
    PERFORM hxy_test.ok((SELECT spot_symbol = 'CALC' AND spot_price = 24 FROM hxy.v_listing_ex_ref WHERE listing_id = l1),
                        '同分类、标题含关键词的商品匹配到品种，附现货最新价');
    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.v_listing_ex_ref WHERE listing_id IN (l3, l4)),
                        '分类不同或标题不含关键词的商品不匹配');
    PERFORM hxy_test.ok((SELECT on_sale_count = 2 AND min_price = 12 AND cheapest_listing_id = l2
                           FROM hxy.v_ex_product_market WHERE product_id = prod),
                        '品种在市场的在售件数 2、最低价 12（反向的桥）');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.ex_product_keyword VALUES (%s, '' 书 '')', prod),
                           'ex_product_keyword_length', '关键词至少两个字');
END $t$;
