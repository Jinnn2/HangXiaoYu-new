-- t07 共用底座：账户类型、数据驱动的记账规则、转移排他弧、订单来源、平台对账

-- 构造一次转移并立即触发提交时检查（SET CONSTRAINTS ALL IMMEDIATE），供 hxy_test.fails 使用。
-- p_legs 为 {{account_id, delta}, ...}；先写流水再立即检查，因此报出的是记账规则错误而不是余额约束错误。
CREATE FUNCTION hxy_test.try_transfer(p_event TEXT, p_order BIGINT, p_legs BIGINT[]) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    v_id BIGINT;
    i    INTEGER;
BEGIN
    INSERT INTO hxy.point_transfer (event_type, occurred_at, order_id)
    VALUES (p_event, clock_timestamp(), p_order) RETURNING transfer_id INTO v_id;
    FOR i IN 1 .. array_length(p_legs, 1) LOOP
        INSERT INTO hxy.balance_ledger (transfer_id, account_id, delta_points)
        VALUES (v_id, p_legs[i][1], p_legs[i][2]);
    END LOOP;
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    FOR i IN 1 .. array_length(p_legs, 1) LOOP
        UPDATE hxy.point_account SET balance_points = balance_points + p_legs[i][2]
         WHERE account_id = p_legs[i][1];
    END LOOP;
END $$;

CREATE FUNCTION hxy_test.acct(p_owner TEXT, p_user BIGINT DEFAULT NULL) RETURNS BIGINT
LANGUAGE sql AS $$
    SELECT account_id FROM hxy.point_account
     WHERE owner_type = p_owner AND user_id IS NOT DISTINCT FROM p_user;
$$;

-- 账户类型
DO $t$
DECLARE u BIGINT;
BEGIN
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.point_account WHERE user_id IS NULL) = 5
                        AND (SELECT COUNT(DISTINCT owner_type) FROM hxy.point_account WHERE user_id IS NULL) = 5,
                        '5 类平台账户各恰好一个');
    PERFORM hxy_test.fails('INSERT INTO hxy.point_account (owner_type) VALUES (''PLATFORM_ESCROW'')',
                           'point_account_one_platform_account', '平台账户不能重复开设');
    u := hxy_test.new_user('70001');
    INSERT INTO hxy.point_account (owner_type, user_id) VALUES ('USER_MARGIN', u);
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.point_account WHERE user_id = u) = 2,
                        '同一用户可同时拥有可用账户和保证金账户');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.point_account (owner_type, user_id) VALUES (''USER_MARGIN'', %s)', u),
                           'point_account_user_key', '同一用户的保证金账户至多一个');
    PERFORM hxy_test.fails('INSERT INTO hxy.point_account (owner_type) VALUES (''USER_MARGIN'')',
                           'point_account_owner_shape', '保证金账户必须属于某个用户');
    PERFORM hxy_test.ok(hxy_test.balance(u) = 500, '开设保证金账户后，按用户查可用余额仍唯一');
END $t$;

-- 转移的业务引用（排他弧）与事件类型
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; o BIGINT;
BEGIN
    s := hxy_test.new_user('70011'); b := hxy_test.new_user('70012');
    l := hxy.create_listing(s, 1, '规则测试商品', '', 4::SMALLINT, 100, 60);
    o := hxy.place_order(l, b);

    PERFORM hxy_test.fails('INSERT INTO hxy.point_transfer (event_type, occurred_at) VALUES (''AIRDROP'', now())',
                           'point_transfer_event_type_fkey', '未登记的事件类型被外键拒绝');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.point_transfer (event_type, occurred_at, order_id) VALUES (''GRANT'', now(), %s)', o),
                           '业务引用不正确', '发放转移不能引用订单');
    PERFORM hxy_test.fails('INSERT INTO hxy.point_transfer (event_type, occurred_at) VALUES (''PAYMENT'', now())',
                           '业务引用不正确', '付款转移必须引用订单');
END $t$;

-- 通用不变量与形状规则（提交时检查，这里用 SET CONSTRAINTS ALL IMMEDIATE 提前触发）
DO $t$
DECLARE s BIGINT; b BIGINT; c BIGINT; l BIGINT; o BIGINT; iss BIGINT; esc BIGINT;
BEGIN
    s := hxy_test.new_user('70021'); b := hxy_test.new_user('70022'); c := hxy_test.new_user('70023');
    iss := hxy_test.acct('PLATFORM_ISSUER'); esc := hxy_test.acct('PLATFORM_ESCROW');
    l := hxy.create_listing(s, 1, '形状测试商品', '', 4::SMALLINT, 100, 60);
    o := hxy.place_order(l, b);

    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''GRANT'', NULL, ARRAY[[%s,-10],[%s,5],[%s,5]])',
                                  iss, hxy_test.acct('USER', b), hxy_test.acct('USER', c)),
                           '流水不完整', '发放只允许恰好 2 条流水');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''GRANT'', NULL, ARRAY[[%s,-10],[%s,9]])',
                                  iss, hxy_test.acct('USER', b)),
                           '合计为', '流水合计不为 0 被拒绝');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''GRANT'', NULL, ARRAY[[%s,-10],[%s,10]])', iss, esc),
                           '不符合记账规则', '发放不能直接进入托管账户');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''GRANT'', NULL, ARRAY[[%s,10],[%s,-10]])',
                                  iss, hxy_test.acct('USER', b)),
                           '不符合记账规则', '发放方向反了被拒绝');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''PAYMENT'', %s, ARRAY[[%s,-60],[%s,60]])',
                                  o, hxy_test.acct('USER', c), esc),
                           '不符合记账规则', '只有订单买家的账户能出现在付款的转出方');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''PAYMENT'', %s, ARRAY[[%s,-59],[%s,59]])',
                                  o, hxy_test.acct('USER', b), esc),
                           '价格快照不一致', '付款金额必须等于订单价格快照');

    PERFORM hxy_test.try_transfer('GRANT', NULL, ARRAY[[iss, -10], [hxy_test.acct('USER', c), 10]]);
    PERFORM hxy_test.ok(hxy_test.balance(c) = 510, '符合规则的转移正常入账');
END $t$;

-- 订单来源
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; o BIGINT;
BEGIN
    s := hxy_test.new_user('70031'); b := hxy_test.new_user('70032');
    l := hxy.create_listing(s, 1, '来源测试商品', '', 4::SMALLINT, 100, 60);
    PERFORM hxy_test.fails(format(
        'INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at) '
        'VALUES (%s, %s, 60, ''PENDING_DELIVERY'', ''AUCTION'', now())', l, b),
        'trade_order_prepaid_shape', '拍卖等来源的订单生成时必须已付款');
    PERFORM hxy_test.fails(format(
        'INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, created_at) '
        'VALUES (%s, %s, 60, ''PENDING_PAYMENT'', now())', l, b),
        'trade_order_deadline_shape', '一口价订单必须有付款期限');
    PERFORM hxy_test.fails(format(
        'INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at, payment_deadline_at, paid_at) '
        'VALUES (%s, %s, 60, ''PENDING_DELIVERY'', ''SPOT'', now(), now() + interval ''5 minutes'', now())', l, b),
        'trade_order_deadline_shape', '非一口价订单没有付款期限');
    BEGIN
        INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at, paid_at)
        VALUES (l, b, 60, 'PENDING_DELIVERY', 'AUCTION', now(), now());
        PERFORM hxy_test.ok(TRUE, '非一口价订单可直接以"待交付"生成');
        RAISE EXCEPTION USING ERRCODE = 'P0099';  -- 回滚这次插入，不影响后续对账
    EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
    END;

    o := hxy.place_order(l, b);
    PERFORM hxy_test.ok((SELECT origin FROM hxy.trade_order WHERE order_id = o) = 'MARKET', '一口价下单的来源为 MARKET');
    PERFORM hxy_test.fails(format('UPDATE hxy.trade_order SET origin = ''AUCTION'' WHERE order_id = %s', o),
                           '来源', '订单来源不可修改');
END $t$;

-- 平台对账：余额 = 业务义务
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; o BIGINT;
BEGIN
    s := hxy_test.new_user('70041'); b := hxy_test.new_user('70042');
    l := hxy.create_listing(s, 1, '对账测试商品', '', 4::SMALLINT, 100, 70);
    o := hxy.place_order(l, b);
    PERFORM hxy.pay_order(o, b);
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.v_platform_reconciliation) = 5, '对账视图覆盖 5 个平台账户');
    PERFORM hxy_test.ok(NOT EXISTS (SELECT 1 FROM hxy.v_platform_reconciliation WHERE diff_points <> 0),
                        '付款后每个平台账户余额都等于业务义务');
    PERFORM hxy_test.ok((SELECT obligation_points FROM hxy.v_platform_reconciliation WHERE owner_type = 'PLATFORM_ESCROW')
                        = (SELECT COALESCE(SUM(price_snapshot_points), 0) FROM hxy.trade_order
                            WHERE status IN ('PENDING_DELIVERY', 'PENDING_RECEIPT', 'UNDER_REVIEW')),
                        '托管义务 = 已付款未结束订单的价格之和');
    BEGIN
        UPDATE hxy.point_account SET balance_points = balance_points + 1 WHERE owner_type = 'PLATFORM_ESCROW';
        PERFORM hxy_test.ok((SELECT diff_points FROM hxy.v_platform_reconciliation WHERE owner_type = 'PLATFORM_ESCROW') = 1
                            AND NOT hxy_test.books_balanced(),
                            '绕过流水直接改余额会在对账中暴露（差额 1）');
        RAISE EXCEPTION USING ERRCODE = 'P0099';
    EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
    END;
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '全部检查后账目平衡');
END $t$;
