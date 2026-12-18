-- t10 交易所期货：上市、保证金风控、净持仓与均价、盯市划转合计为 0、追加保证金、强平、穿仓兜底、
--     到期停止交易、实物交割（买方违约罚没、卖方履约金）、篡改防护

-- 以指定价格结算一次（模拟"本周期结算价为 p"，与定时任务调用的是同一个结算过程）。返回强平户数。
CREATE FUNCTION hxy_test.settle_at(p_contract INTEGER, p_price BIGINT) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE v_sid BIGINT;
BEGIN
    PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), p_contract);
    UPDATE hxy.ex_contract SET prev_settle_price = p_price WHERE contract_id = p_contract;
    INSERT INTO hxy.ex_settlement (contract_id, price, volume, settled_at)
    VALUES (p_contract, p_price, 0, clock_timestamp()) RETURNING settlement_id INTO v_sid;
    RETURN hxy.ex_settle_futures(p_contract, v_sid, TRUE);
END $$;

CREATE FUNCTION hxy_test.immediately(p_sql TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE p_sql;
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
END $$;

-- 构造一笔合计为 +1 的盯市划转并立即检查。
CREATE FUNCTION hxy_test.unbalanced_variation(p_contract INTEGER, p_a BIGINT, p_b BIGINT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE v_t BIGINT;
BEGIN
    INSERT INTO hxy.point_transfer (event_type, occurred_at, settlement_id)
    VALUES ('VARIATION', clock_timestamp(), (SELECT max(settlement_id) FROM hxy.ex_settlement WHERE contract_id = p_contract))
    RETURNING transfer_id INTO v_t;
    INSERT INTO hxy.balance_ledger (transfer_id, account_id, delta_points)
    VALUES (v_t, hxy_test.acct('USER_MARGIN', p_a), 5), (v_t, hxy_test.acct('USER_MARGIN', p_b), -4);
    SET CONSTRAINTS ALL IMMEDIATE;
END $$;

CREATE FUNCTION hxy_test.audit_clean() RETURNS BOOLEAN
LANGUAGE sql AS $$
    SELECT NOT EXISTS (SELECT 1 FROM hxy.v_ex_position_audit WHERE net_qty <> traded_net_qty)
       AND NOT EXISTS (SELECT 1 FROM hxy.v_ex_order_audit WHERE filled_qty <> traded_qty)
       AND NOT EXISTS (SELECT 1 FROM hxy.ex_position GROUP BY contract_id HAVING SUM(net_qty) <> 0)
       AND hxy_test.books_balanced();
$$;

-- 上市与保证金风控
DO $t$
DECLARE admin BIGINT; L BIGINT; S BIGINT; poor BIGINT; prod INTEGER; c INTEGER; c2 INTEGER; o BIGINT;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    L := hxy_test.new_user('91001', 1000); S := hxy_test.new_user('91002', 1000); poor := hxy_test.new_user('91003', 30);
    prod := hxy.ex_create_product(admin, 'FUTA', '校运会门票', 1, '张');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_list_futures(%s, %s, 100, now() + interval ''1 hour'', now() + interval ''2 hours'')', L, prod),
                           '管理员', '只有管理员能上市期货合约');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_list_futures(%s, %s, 100, now() + interval ''2 hour'', now() + interval ''1 hours'')', admin, prod),
                           '交割时间不能早于', '交割时间不能早于最后交易时间');
    c2 := hxy.ex_list_futures(admin, prod, 100, timestamptz '2027-04-20 15:00+08', timestamptz '2027-04-25 12:00+08');
    PERFORM hxy_test.ok((SELECT symbol FROM hxy.ex_contract WHERE contract_id = c2) = 'FUTA-2704', '合约代码默认按交割年月命名：FUTA-2704');
    c := hxy.ex_list_futures(admin, prod, 100, clock_timestamp() + interval '1 hour', clock_timestamp() + interval '2 hours',
                             interval '1 hour', 'FUTA-T');

    o := hxy.ex_place_order(c, L, 'BUY', 'LIMIT', 100, 5);
    PERFORM hxy_test.ok(hxy_test.margin(L) = 100 AND hxy_test.balance(L) = 900,
                        '买开 5 手 @100：按最坏持仓 5 × 100 × 20% 从可用转入保证金 100');
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.point_account WHERE user_id = L) = 2, '首次交易期货时开立保证金账户');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''BUY'', ''LIMIT'', 100, 2)', c, poor),
                           '积分不足', '保证金不足时拒绝开仓（需要 40，可用 30）');
    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.ex_order WHERE user_id = poor) AND hxy_test.margin(poor) = 0,
                        '被拒绝的委托整体回滚');

    PERFORM hxy.ex_place_order(c, S, 'SELL', 'LIMIT', 100, 3);
    PERFORM hxy_test.ok(hxy_test.net(L, c) = 3 AND hxy_test.net(S, c) = -3, '成交 3 手：多头 +3、空头 −3（净持仓模型）');
    PERFORM hxy_test.ok((SELECT order_id IS NULL FROM hxy.ex_trade WHERE contract_id = c) AND
                        NOT EXISTS (SELECT 1 FROM hxy.trade_order WHERE origin = 'FUTURES_DELIVERY'),
                        '期货成交不生成实物订单（到期才交割）');
    PERFORM hxy_test.ok(hxy_test.margin(S) = 60 AND hxy_test.margin(L) = 100,
                        '空头保证金 3 × 100 × 20% = 60；多头挂单剩 2 手，最坏持仓仍为 5 手，保证金不变');
    PERFORM hxy.ex_cancel_order(o, L);
    PERFORM hxy_test.ok(hxy_test.margin(L) = 60 AND hxy_test.balance(L) = 940, '撤掉剩余挂单，多出的 40 保证金退回可用');
    PERFORM hxy_test.ok((SELECT avg_price FROM hxy.ex_position WHERE user_id = L AND contract_id = c) = 100,
                        '开仓均价 100');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '多空守恒、持仓审计、账目平衡');
    PERFORM hxy_test.ok((SELECT available_points = 940 AND margin_points = 60 AND total_points = 1000
                           FROM hxy.v_user_assets WHERE user_id = L),
                        '资产构成：总资产 1000 = 可用 940 + 期货保证金 60（开仓不改变总资产）');
END $t$;

-- 盯市结算：结算价 = 周期内成交量加权均价，划转合计为 0
DO $t$
DECLARE c INTEGER; L BIGINT; S BIGINT; X BIGINT; v_sid BIGINT; v_before BIGINT;
BEGIN
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'FUTA-T');
    L := (SELECT user_id FROM hxy.app_user WHERE student_no = '91001');
    S := (SELECT user_id FROM hxy.app_user WHERE student_no = '91002');
    X := hxy_test.new_user('91004', 1000);
    PERFORM hxy.ex_place_order(c, X, 'BUY', 'LIMIT', 110, 1);
    PERFORM hxy.ex_place_order(c, S, 'SELL', 'LIMIT', 110, 1);
    PERFORM hxy_test.ok(hxy_test.net(S, c) = -4 AND hxy_test.margin(S) = 80, '空头加仓到 4 手，保证金补足到 80');
    v_before := hxy_test.balance(L) + hxy_test.margin(L) + hxy_test.balance(S) + hxy_test.margin(S)
              + hxy_test.balance(X) + hxy_test.margin(X);

    UPDATE hxy.ex_contract SET next_settle_at = clock_timestamp() WHERE contract_id = c;
    PERFORM hxy_test.ok(hxy.ex_roll_settlements() = 1, '定时任务滚动到期的结算周期');
    SELECT settlement_id INTO v_sid FROM hxy.ex_settlement WHERE contract_id = c ORDER BY settlement_id DESC LIMIT 1;
    PERFORM hxy_test.ok((SELECT price FROM hxy.ex_settlement WHERE settlement_id = v_sid) = 103,
                        '结算价 = 成交量加权均价 (3×100 + 1×110) / 4 = 102.5 → 103');
    PERFORM hxy_test.ok((SELECT string_agg(a.user_id || ':' || b.delta_points, ',' ORDER BY a.user_id)
                           FROM hxy.point_transfer t JOIN hxy.balance_ledger b ON b.transfer_id = t.transfer_id
                           JOIN hxy.point_account a ON a.account_id = b.account_id
                          WHERE t.settlement_id = v_sid AND t.event_type = 'VARIATION')
                        = format('%s:9,%s:-2,%s:-7', L, S, X),
                        '一笔 VARIATION 转移三条流水：多头 +3×(103−100)=9，空头 −2，高位买入者 −7');
    PERFORM hxy_test.ok((SELECT gain_points = 9 AND loss_points = 9 AND net_points = 0 AND legs = 3
                           FROM hxy.v_ex_settlement_flow WHERE settlement_id = v_sid),
                        '盈利合计 = 亏损合计 = 9，划转净额为 0（多空守恒的必然结果）');
    PERFORM hxy_test.ok(hxy_test.margin(L) = 62 AND hxy_test.margin(S) = 83 AND hxy_test.margin(X) = 21,
                        '结算后按新结算价 103 重算占用：盈利退回可用、亏损自动追加（62 / 83 / 21）');
    PERFORM hxy_test.ok(hxy_test.balance(L) + hxy_test.margin(L) + hxy_test.balance(S) + hxy_test.margin(S)
                        + hxy_test.balance(X) + hxy_test.margin(X) = v_before, '三人积分总额不变（零和）');
    PERFORM hxy_test.ok((SELECT cost_points = 3 * 103 AND realized_pnl = 9 FROM hxy.ex_position WHERE user_id = L AND contract_id = c),
                        '未结算成本重置为 净持仓 × 结算价，累计盈亏 +9');
    PERFORM hxy_test.ok((SELECT limit_down = 93 AND limit_up = 113 FROM hxy.ex_price_band(c)), '涨跌停随结算价更新为 [93, 113]');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '结算后持仓审计与账目平衡');
    PERFORM hxy_test.ok((SELECT available_points + margin_points = 1009 AND unsettled_pnl = 21 AND total_points = 1030
                           FROM hxy.v_user_assets WHERE user_id = L),
                        '资产构成：已结算的 +9 计入账户（1009），按最新价 110 估算的未结算浮盈 +21 单列，总资产 1030');
END $t$;

-- 强平：亏损后可用积分不足以追加，保证金跌破维持线
DO $t$
DECLARE c INTEGER; X BIGINT; Y BIGINT; M BIGINT; v_liq INTEGER;
BEGIN
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'FUTA-T');
    X := (SELECT user_id FROM hxy.app_user WHERE student_no = '91004');
    Y := hxy_test.new_user('91005', 110); M := hxy_test.new_user('91006', 2000);
    PERFORM hxy.ex_place_order(c, Y, 'SELL', 'LIMIT', 103, 5);
    PERFORM hxy.ex_place_order(c, X, 'BUY', 'LIMIT', 103, 5);
    PERFORM hxy_test.ok(hxy_test.net(Y, c) = -5 AND hxy_test.margin(Y) = 103 AND hxy_test.balance(Y) = 7,
                        '空 5 手 @103，保证金 103，只剩 7 可用');
    PERFORM hxy.ex_place_order(c, M, 'SELL', 'LIMIT', 113, 5);

    v_liq := hxy_test.settle_at(c, 113);
    PERFORM hxy_test.ok(v_liq = 1, '以涨停价 113 结算：亏损 50，追加 7 后保证金 60 < 维持保证金 68，触发 1 户强平');
    PERFORM hxy_test.ok((SELECT source = 'LIQUIDATION' AND order_type = 'MARKET' AND side = 'BUY' AND status = 'FILLED'
                           FROM hxy.ex_order WHERE user_id = Y ORDER BY ex_order_id DESC LIMIT 1),
                        '系统以市价买入 5 手平仓（source = LIQUIDATION）');
    PERFORM hxy_test.ok(hxy_test.net(Y, c) = 0 AND hxy_test.net(M, c) = -5, '强平单与盘口卖单成交，空头转移给挂单者');
    PERFORM hxy_test.ok(hxy_test.margin(Y) = 0 AND hxy_test.balance(Y) = 60, '平仓后剩余保证金退回：110 − 亏损 50 = 60');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '强平后持仓审计与账目平衡');
END $t$;

-- 穿仓：亏损超过保证金与可用积分之和，由风险准备金补足
DO $t$
DECLARE admin BIGINT; c INTEGER; M BIGINT; W BIGINT; v_sid BIGINT; v_ins BIGINT;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'FUTA-T');
    M := (SELECT user_id FROM hxy.app_user WHERE student_no = '91006');
    W := hxy_test.new_user('91007', 30);
    PERFORM hxy_test.fails(format('SELECT hxy.ex_fund_insurance(%s, 1000)', W), '管理员', '只有管理员能向风险准备金注资');
    PERFORM hxy.ex_fund_insurance(admin, 1000);
    v_ins := hxy_test.acct('PLATFORM_INSURANCE');
    PERFORM hxy.ex_place_order(c, W, 'SELL', 'LIMIT', 113, 1);
    PERFORM hxy.ex_place_order(c, M, 'BUY', 'LIMIT', 113, 1);
    PERFORM hxy_test.ok(hxy_test.margin(W) = 23 AND hxy_test.balance(W) = 7, '空 1 手 @113，保证金 23，可用 7');

    PERFORM hxy_test.settle_at(c, 150);
    SELECT settlement_id INTO v_sid FROM hxy.ex_settlement WHERE contract_id = c ORDER BY settlement_id DESC LIMIT 1;
    PERFORM hxy_test.ok((SELECT insurance_cover_points FROM hxy.v_ex_settlement_flow WHERE settlement_id = v_sid) = 7
                        AND (SELECT balance_points FROM hxy.point_account WHERE account_id = v_ins) = 993,
                        '跳空到 150：亏损 37 > 保证金 23 + 可用 7，风险准备金补足穿仓的 7');
    PERFORM hxy_test.ok(hxy_test.margin(W) = 0 AND hxy_test.balance(W) = 0, '穿仓用户的保证金与可用积分归零，不会出现负数');
    PERFORM hxy_test.ok((SELECT net_points FROM hxy.v_ex_settlement_flow WHERE settlement_id = v_sid) = 0,
                        '有穿仓时盯市划转合计仍为 0');
    PERFORM hxy_test.ok(hxy_test.net(W, c) = -1 AND (SELECT status FROM hxy.ex_order WHERE user_id = W AND source = 'LIQUIDATION') = 'CANCELED',
                        '强平市价单无对手盘，未成交部分撤销，持仓保留到下一次结算');
    PERFORM hxy_test.ok((SELECT diff_points FROM hxy.v_platform_reconciliation WHERE owner_type = 'PLATFORM_INSURANCE') = 0,
                        '风险准备金余额 = 注资 − 穿仓补偿');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '穿仓后持仓审计与账目平衡');
END $t$;

-- 到期与实物交割
DO $t$
DECLARE admin BIGINT; prod INTEGER; d INTEGER; B1 BIGINT; B2 BIGINT; B3 BIGINT; S1 BIGINT; S2 BIGINT; S3 BIGINT;
        o1 BIGINT; o3 BIGINT; r BIGINT;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    prod := (SELECT product_id FROM hxy.ex_product WHERE code = 'FUTA');
    B1 := hxy_test.new_user('91011', 1000); B2 := hxy_test.new_user('91012', 12); B3 := hxy_test.new_user('91013', 1000);
    S1 := hxy_test.new_user('91021', 1000); S2 := hxy_test.new_user('91022', 1000); S3 := hxy_test.new_user('91023', 1000);
    d := hxy.ex_list_futures(admin, prod, 50, clock_timestamp() + interval '2 seconds', clock_timestamp() + interval '2 seconds',
                             interval '1 hour', 'FUTA-D');
    PERFORM hxy.ex_place_order(d, S1, 'SELL', 'LIMIT', 50, 2);
    PERFORM hxy.ex_place_order(d, B1, 'BUY', 'LIMIT', 50, 2);
    PERFORM hxy.ex_place_order(d, S2, 'SELL', 'LIMIT', 50, 1);
    PERFORM hxy.ex_place_order(d, B2, 'BUY', 'LIMIT', 50, 1);
    PERFORM hxy.ex_place_order(d, S3, 'SELL', 'LIMIT', 50, 1);
    PERFORM hxy.ex_place_order(d, B3, 'BUY', 'LIMIT', 50, 1);
    PERFORM hxy.ex_place_order(d, S3, 'SELL', 'LIMIT', 55, 1);
    PERFORM hxy_test.ok(hxy_test.margin(B2) = 10 AND hxy_test.balance(B2) = 2, '买方 B2 多 1 手，保证金 10、可用只剩 2');

    PERFORM pg_sleep(2.2);
    PERFORM hxy_test.fails(format('SELECT hxy.ex_place_order(%s, %s, ''BUY'', ''LIMIT'', 50, 1)', d, B1),
                           '最后交易时间', '过了最后交易时间不能再下单');
    PERFORM hxy_test.ok(hxy.ex_expire_and_deliver() = 2, '定时任务：停止交易（EXPIRED）并完成交割（DELIVERED）');
    PERFORM hxy_test.ok((SELECT status FROM hxy.ex_contract WHERE contract_id = d) = 'DELIVERED'
                        AND (SELECT status FROM hxy.ex_order WHERE user_id = S3 AND price = 55) = 'CANCELED',
                        '合约已交割；到期时未成交的挂单被撤销');
    PERFORM hxy_test.ok((SELECT string_agg(buyer_id || '>' || seller_id || ':' || qty || ':' || outcome, ',' ORDER BY delivery_id)
                           FROM hxy.ex_delivery WHERE contract_id = d)
                        = format('%s>%s:2:ORDER,%s>%s:1:BUYER_DEFAULT,%s>%s:1:ORDER', B1, S1, B2, S2, B3, S3),
                        '多空按开仓先后配对：B1↔S1 2 手、B2↔S2 1 手、B3↔S3 1 手');
    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.ex_position WHERE contract_id = d AND net_qty <> 0), '交割后持仓清零');

    o1 := (SELECT order_id FROM hxy.ex_delivery WHERE contract_id = d AND buyer_id = B1);
    PERFORM hxy_test.ok((SELECT o.origin = 'FUTURES_DELIVERY' AND o.status = 'PENDING_DELIVERY' AND o.price_snapshot_points = 100
                                AND l.seller_id = S1 AND l.relist_blocked
                           FROM hxy.trade_order o JOIN hxy.listing l ON l.listing_id = o.listing_id WHERE o.order_id = o1),
                        '交割生成已付款、待交付的订单：2 手 × 50 = 100，卖方是空头 S1');
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.balance_ledger b JOIN hxy.point_transfer t ON t.transfer_id = b.transfer_id
                          WHERE t.order_id = o1 AND t.event_type = 'DELIVERY_PAYMENT') = 3
                        AND hxy_test.margin(B1) = 0 AND hxy_test.balance(B1) = 900,
                        '交割款三腿：保证金 −20、可用 −80、托管 +100');
    PERFORM hxy_test.ok(hxy_test.margin(S1) = 20, '卖方 S1 的保证金转为履约金 100 × 20% = 20，订单结束前不退');
    PERFORM hxy_test.ok(hxy_test.balance(S2) = 1010 AND hxy_test.margin(B2) = 0 AND hxy_test.balance(B2) = 2,
                        '买方 B2 付不起交割款：保证金 10 罚没给卖方 S2，S2 的保证金全部退回');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '交割后持仓审计与账目平衡');

    -- 正常履约：卖方交付、买方确认，卖方收到货款，履约金在下一次清扫时退回
    PERFORM hxy.mark_order_delivered(o1, S1);
    PERFORM hxy.complete_order(o1, 'BUYER_CONFIRMED', B1);
    PERFORM hxy_test.ok(hxy.ex_sweep_margin() >= 1 AND hxy_test.margin(S1) = 0 AND hxy_test.balance(S1) = 1100,
                        '交割订单完成：S1 收到 100，履约金 20 退回可用');

    -- 卖方违约：超时未交付 → 核实取消 → 退款给买方，卖方履约金罚没给买方
    o3 := (SELECT order_id FROM hxy.ex_delivery WHERE contract_id = d AND buyer_id = B3);
    PERFORM hxy_test.shift_order_times(o3, interval '49 hours');
    PERFORM hxy.open_late_delivery_reviews();
    r := (SELECT review_id FROM hxy.order_review WHERE order_id = o3);
    PERFORM hxy.resolve_order_review(r, admin, 'CANCEL', TRUE);
    PERFORM hxy_test.ok(hxy_test.balance(B3) = 1000 + 10 AND hxy_test.margin(S3) = 0,
                        '卖方超时未交付被判取消：买方拿回 50 货款并获得卖方履约金 10');
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.point_transfer t JOIN hxy.ex_delivery x ON x.delivery_id = t.delivery_id
                          WHERE x.contract_id = d AND t.event_type = 'DEFAULT_PENALTY') = 2,
                        '两次违约罚没都引用交割记录（排他弧的 delivery_id）');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '履约与违约处理后账目平衡');
END $t$;

-- 篡改防护
DO $t$
DECLARE c INTEGER; spot INTEGER; L BIGINT; S BIGINT; admin BIGINT;
BEGIN
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    c := (SELECT contract_id FROM hxy.ex_contract WHERE symbol = 'FUTA-T');
    L := (SELECT user_id FROM hxy.app_user WHERE student_no = '91001');
    S := (SELECT user_id FROM hxy.app_user WHERE student_no = '91002');
    spot := hxy.ex_list_spot(admin, (SELECT product_id FROM hxy.ex_product WHERE code = 'FUTA'), 100);
    PERFORM hxy_test.fails(format('SELECT hxy_test.immediately(''UPDATE hxy.ex_position SET net_qty = net_qty + 1 WHERE user_id = %s AND contract_id = %s'')', L, c),
                           '不守恒', '单方面改持仓破坏多空守恒，提交时被拒绝');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.ex_position (user_id, contract_id) VALUES (%s, %s)', L, spot),
                           '只有期货', '现货合约没有持仓');
    PERFORM hxy_test.fails(format('DELETE FROM hxy.ex_position WHERE user_id = %s', L), '不可删除', '持仓不可删除');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''MARGIN_IN'', NULL, ARRAY[[%s, -5], [%s, 5]])',
                                  hxy_test.acct('USER', L), hxy_test.acct('USER_MARGIN', S)),
                           '同一用户', '保证金划转只能在同一用户的可用与保证金之间');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.point_transfer (event_type, occurred_at, settlement_id) VALUES (''VARIATION'', clock_timestamp(), %s)',
                                  (SELECT max(settlement_id) FROM hxy.ex_settlement WHERE contract_id = c)),
                           'point_transfer_one_variation_per_settlement', '每次结算至多一笔盯市划转');
    INSERT INTO hxy.ex_settlement (contract_id, price, volume, settled_at) VALUES (c, 150, 0, clock_timestamp());
    PERFORM hxy_test.fails(format('SELECT hxy_test.unbalanced_variation(%s, %s, %s)', c, L, S),
                           '合计为 1', '盯市划转合计不为 0 时被拒绝');
    PERFORM hxy_test.fails(format('SELECT hxy_test.immediately(''INSERT INTO hxy.point_transfer (event_type, occurred_at) VALUES (''''VARIATION'''', clock_timestamp())'')'),
                           '业务引用不正确', '盯市划转必须引用一次结算');
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_contract SET status = ''TRADING'' WHERE symbol = ''FUTA-D''', c),
                           '已交割完毕', '已交割合约不可修改');
    PERFORM hxy_test.fails(format('UPDATE hxy.ex_contract SET last_trade_at = last_trade_at + interval ''1 day'' WHERE contract_id = %s', c),
                           '不可修改', '最后交易时间不可修改');
    PERFORM hxy_test.fails('UPDATE hxy.ex_delivery SET qty = 99', '不可修改或删除', '交割记录只追加');
    PERFORM hxy_test.fails(format('SELECT hxy.ex_set_contract_status(%s, %s, ''EXPIRED'')', admin, c), '只能设为', '管理员不能直接把合约设为到期');
    PERFORM hxy_test.ok(hxy_test.audit_clean(), '篡改尝试后多空守恒、持仓审计与账目平衡');
END $t$;
