-- t08 拍卖：发起、出价规则、冻结与退回、防狙击顺延、结拍成交 / 流拍、撤销、封禁、篡改防护

-- 发起拍卖
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; l2 BIGINT; a BIGINT;
BEGIN
    s := hxy_test.new_user('80001'); b := hxy_test.new_user('80002');
    l := hxy.create_listing(s, 1, '拍卖吉他', '', 4::SMALLINT, 900, 500);
    PERFORM hxy_test.fails(format('SELECT hxy.create_auction(%s, %s, 100, 10, NULL, interval ''1 hour'')', l, b),
                           '不是商品', '只有卖家能发起拍卖');
    PERFORM hxy_test.fails(format('SELECT hxy.create_auction(%s, %s, 100, 10, 50, interval ''1 hour'')', l, s),
                           '保留价不能低于起拍价', '保留价不能低于起拍价');
    PERFORM hxy_test.fails(format('SELECT hxy.create_auction(%s, %s, 100, 10, NULL, interval ''30 seconds'')', l, s),
                           '1 分钟到 7 天', '拍卖时长有上下限');
    a := hxy.create_auction(l, s, 100, 10, NULL, INTERVAL '1 hour');
    PERFORM hxy_test.ok((SELECT status FROM hxy.listing WHERE listing_id = l) = 'AUCTION'
                        AND (SELECT phase FROM hxy.v_auction_card WHERE auction_id = a) = 'LIVE',
                        '发起后商品进入"拍卖中"，拍卖立即开始');
    PERFORM hxy_test.fails(format('SELECT hxy.create_auction(%s, %s, 100, 10, NULL, interval ''1 hour'')', l, s),
                           '当前状态不能发起拍卖', '同一商品不能同时发起两场拍卖');
    PERFORM hxy_test.fails(format('SELECT hxy.reprice_listing(%s, %s, 80)', l, s), '不能改价', '拍卖中的商品不能改价');
    PERFORM hxy_test.fails(format('SELECT hxy.place_order(%s, %s)', l, b), '不是在售状态', '拍卖中的商品不能一口价下单');
    PERFORM hxy_test.fails(format('SELECT hxy.delete_listing(%s, %s)', l, s), '已发起过拍卖', '发起过拍卖的商品不能删除');

    l2 := hxy.create_listing(s, 1, '预约拍卖', '', 4::SMALLINT, 100, 50);
    a := hxy.create_auction(l2, s, 20, 5, NULL, INTERVAL '1 hour', clock_timestamp() + INTERVAL '1 hour');
    PERFORM hxy_test.ok((SELECT phase FROM hxy.v_auction_card WHERE auction_id = a) = 'UPCOMING', '可以预约稍后开始');
    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 20)', a, b), '尚未开始', '开始前不能出价');
END $t$;

-- 出价规则、冻结与退回
DO $t$
DECLARE s BIGINT; b1 BIGINT; b2 BIGINT; poor BIGINT; l BIGINT; a BIGINT; bid1 BIGINT; bid2 BIGINT; bid3 BIGINT;
BEGIN
    s := hxy_test.new_user('80011'); b1 := hxy_test.new_user('80012'); b2 := hxy_test.new_user('80013');
    poor := hxy_test.new_user('80014', 50);
    l := hxy.create_listing(s, 1, '拍卖耳机', '', 4::SMALLINT, 600, 300);
    a := hxy.create_auction(l, s, 100, 10, NULL, INTERVAL '1 hour');

    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 100)', a, s), '卖家不能参与', '卖家不能出价');
    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 99)', a, b1), '至少为 100', '首次出价不能低于起拍价');
    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 100)', a, poor), '积分不足', '可用积分不足不能出价');

    bid1 := hxy.place_bid(a, b1, 100);
    PERFORM hxy_test.ok(hxy_test.balance(b1) = 400, '出价后积分冻结（500 → 400）');
    PERFORM hxy_test.ok((SELECT balance_points FROM hxy.point_account WHERE owner_type = 'PLATFORM_AUCTION_HOLD') = 100,
                        '拍卖冻结账户 = 领先出价 100');
    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 109)', a, b2), '至少为 110', '加价不足最小幅度被拒绝');

    bid2 := hxy.place_bid(a, b2, 130);
    PERFORM hxy_test.ok(hxy_test.balance(b1) = 500 AND hxy_test.balance(b2) = 370,
                        '被超越的出价原额退回，新领先者冻结 130');
    PERFORM hxy_test.ok((SELECT status FROM hxy.auction_bid WHERE bid_id = bid1) = 'OUTBID'
                        AND (SELECT status FROM hxy.auction_bid WHERE bid_id = bid2) = 'LEADING',
                        '出价状态：OUTBID / LEADING');
    PERFORM hxy_test.ok((SELECT COUNT(*) FROM hxy.point_transfer WHERE bid_id = bid1) = 2,
                        '被超越的出价恰有一次冻结、一次退回');

    bid3 := hxy.place_bid(a, b2, 200);  -- 领先者自己加价
    PERFORM hxy_test.ok(hxy_test.balance(b2) = 300
                        AND (SELECT status FROM hxy.auction_bid WHERE bid_id = bid2) = 'OUTBID',
                        '领先者自己加价：旧冻结退回、按新价冻结（净冻结 200）');
    PERFORM hxy_test.ok((SELECT current_price_points FROM hxy.v_auction_card WHERE auction_id = a) = 200
                        AND (SELECT next_min_bid_points FROM hxy.v_auction_card WHERE auction_id = a) = 210
                        AND (SELECT bid_count FROM hxy.v_auction_card WHERE auction_id = a) = 3
                        AND (SELECT bidder_count FROM hxy.v_auction_card WHERE auction_id = a) = 2,
                        '拍卖卡片：当前价 200、下一口至少 210、3 次出价、2 人参与');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '出价过程账目平衡，冻结账户 = 领先出价');
END $t$;

-- 防狙击顺延、到期后不能出价
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; a BIGINT;
BEGIN
    s := hxy_test.new_user('80021'); b := hxy_test.new_user('80022');
    l := hxy.create_listing(s, 1, '狙击测试', '', 4::SMALLINT, 100, 50);
    a := hxy.create_auction(l, s, 10, 1, NULL, INTERVAL '10 minutes');
    PERFORM hxy_test.shift_auction_times(a, INTERVAL '9 minutes 30 seconds');  -- 还剩 30 秒
    PERFORM hxy.place_bid(a, b, 10);
    PERFORM hxy_test.ok((SELECT extension_count FROM hxy.auction WHERE auction_id = a) = 1
                        AND (SELECT ends_at - clock_timestamp() FROM hxy.auction WHERE auction_id = a)
                            BETWEEN INTERVAL '55 seconds' AND INTERVAL '60 seconds',
                        '最后 60 秒内出价：结束时间顺延到出价后 60 秒');
    PERFORM hxy_test.ok((SELECT ends_at > original_ends_at FROM hxy.auction WHERE auction_id = a),
                        '原定结束时间保留，便于展示顺延了多久');
    PERFORM hxy_test.shift_auction_times(a, INTERVAL '2 minutes');
    PERFORM hxy_test.fails(format('SELECT hxy.place_bid(%s, %s, 20)', a, b), '已结束', '到期后不能再出价');
    PERFORM hxy_test.ok((SELECT phase FROM hxy.v_auction_card WHERE auction_id = a) = 'CLOSING', '到期未结拍的阶段为 CLOSING');
    PERFORM hxy_test.ok(hxy.close_due_auctions() = 1, '定时任务结拍：只处理已到期的一场');
    PERFORM hxy_test.ok((SELECT status FROM hxy.auction WHERE auction_id = a) = 'SOLD',
                        '无保留价、有人出价：到期即成交');
END $t$;

-- 结拍成交：生成拍卖订单，之后与一口价订单相同的履约流程
DO $t$
DECLARE s BIGINT; b1 BIGINT; b2 BIGINT; l BIGINT; a BIGINT; o BIGINT; seller_before BIGINT; hold_before BIGINT;
BEGIN
    s := hxy_test.new_user('80031'); b1 := hxy_test.new_user('80032'); b2 := hxy_test.new_user('80033');
    l := hxy.create_listing(s, 1, '成交测试', '', 4::SMALLINT, 400, 200);
    a := hxy.create_auction(l, s, 50, 10, 80, INTERVAL '1 hour');
    PERFORM hxy.place_bid(a, b1, 60);
    PERFORM hxy_test.ok(NOT (SELECT reserve_met FROM hxy.v_auction_card WHERE auction_id = a), '领先价 60 未达保留价');
    PERFORM hxy.place_bid(a, b2, 90);
    PERFORM hxy_test.ok((SELECT reserve_met FROM hxy.v_auction_card WHERE auction_id = a), '领先价 90 达到保留价');
    PERFORM hxy_test.fails(format('SELECT hxy.settle_auction(%s)', a), '尚未到期', '未到期不能结拍');

    PERFORM hxy_test.shift_auction_times(a, INTERVAL '2 hours');
    hold_before := (SELECT balance_points FROM hxy.point_account WHERE owner_type = 'PLATFORM_AUCTION_HOLD');
    PERFORM hxy_test.ok(hxy.settle_auction(a) = 'SOLD', '到期后结拍：达到保留价即成交');
    o := (SELECT order_id FROM hxy.auction WHERE auction_id = a);
    PERFORM hxy_test.ok((SELECT status FROM hxy.auction WHERE auction_id = a) = 'SOLD'
                        AND (SELECT origin || '/' || status || '/' || buyer_id || '/' || price_snapshot_points
                               FROM hxy.trade_order WHERE order_id = o) = 'AUCTION/PENDING_DELIVERY/' || b2 || '/90',
                        '成交：生成来源为 AUCTION、待交付、价格 90 的订单');
    PERFORM hxy_test.ok((SELECT status FROM hxy.listing WHERE listing_id = l) = 'TRADING'
                        AND (SELECT status FROM hxy.auction_bid WHERE auction_id = a AND bidder_id = b2) = 'WON',
                        '商品进入交易中，领先出价变为中标');
    PERFORM hxy_test.ok((SELECT balance_points FROM hxy.point_account WHERE owner_type = 'PLATFORM_AUCTION_HOLD') = hold_before - 90
                        AND EXISTS (SELECT 1 FROM hxy.point_transfer WHERE order_id = o AND event_type = 'AUCTION_PAYMENT'),
                        '冻结的出价已整体转入订单托管');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '结拍后账目平衡');

    seller_before := hxy_test.balance(s);
    PERFORM hxy.mark_order_delivered(o, s);
    PERFORM hxy.complete_order(o, 'BUYER_CONFIRMED', b2);
    PERFORM hxy_test.ok(hxy_test.balance(s) = seller_before + 90
                        AND (SELECT status FROM hxy.listing WHERE listing_id = l) = 'SOLD',
                        '拍卖订单走同一套交付、确认收货流程，卖家收到 90');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '完整拍卖流程后账目平衡');
END $t$;

-- 流拍：未达保留价退回；无人出价
DO $t$
DECLARE s BIGINT; b BIGINT; l BIGINT; l2 BIGINT; a BIGINT; a2 BIGINT;
BEGIN
    s := hxy_test.new_user('80041'); b := hxy_test.new_user('80042');
    l := hxy.create_listing(s, 1, '流拍测试', '', 4::SMALLINT, 400, 200);
    a := hxy.create_auction(l, s, 50, 10, 300, INTERVAL '1 hour');
    PERFORM hxy.place_bid(a, b, 120);
    PERFORM hxy_test.shift_auction_times(a, INTERVAL '2 hours');
    PERFORM hxy_test.ok(hxy.settle_auction(a) = 'UNSOLD', '未达保留价：流拍');
    PERFORM hxy_test.ok(hxy_test.balance(b) = 500
                        AND (SELECT status FROM hxy.auction_bid WHERE auction_id = a) = 'RELEASED'
                        AND (SELECT status FROM hxy.listing WHERE listing_id = l) = 'OFF_SHELF',
                        '流拍：领先出价原额退回，商品回到下架');

    l2 := hxy.create_listing(s, 1, '无人出价', '', 4::SMALLINT, 400, 200);
    a2 := hxy.create_auction(l2, s, 50, 10, NULL, INTERVAL '1 hour');
    PERFORM hxy_test.shift_auction_times(a2, INTERVAL '2 hours');
    PERFORM hxy_test.ok(hxy.settle_auction(a2) = 'UNSOLD' AND (SELECT order_id FROM hxy.auction WHERE auction_id = a2) IS NULL,
                        '无人出价：流拍且没有订单');
    PERFORM hxy_test.ok(hxy.create_auction(l2, s, 30, 5, NULL, INTERVAL '1 hour') > a2, '流拍后可以重新发起拍卖');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '流拍后账目平衡');
END $t$;

-- 撤销与封禁
DO $t$
DECLARE s BIGINT; b BIGINT; admin BIGINT; l BIGINT; l2 BIGINT; a BIGINT; a2 BIGINT;
BEGIN
    s := hxy_test.new_user('80051'); b := hxy_test.new_user('80052');
    admin := (SELECT user_id FROM hxy.app_user WHERE student_no = 'admin');
    l := hxy.create_listing(s, 1, '撤销测试', '', 4::SMALLINT, 100, 50);
    a := hxy.create_auction(l, s, 10, 1, NULL, INTERVAL '1 hour');
    PERFORM hxy_test.fails(format('SELECT hxy.cancel_auction(%s, %s)', a, b), '只有卖家', '只有卖家能撤销');
    PERFORM hxy.cancel_auction(a, s);
    PERFORM hxy_test.ok((SELECT status FROM hxy.auction WHERE auction_id = a) = 'CANCELED'
                        AND (SELECT status FROM hxy.listing WHERE listing_id = l) = 'OFF_SHELF',
                        '无人出价时可以撤销，商品回到下架');
    PERFORM hxy_test.fails(format('UPDATE hxy.auction SET status = ''OPEN'' WHERE auction_id = %s', a),
                           '已结束', '已结束的拍卖不能被改回开放');

    l2 := hxy.create_listing(s, 1, '封禁测试', '', 4::SMALLINT, 100, 50);
    a2 := hxy.create_auction(l2, s, 10, 1, NULL, INTERVAL '1 hour');
    PERFORM hxy.place_bid(a2, b, 40);
    PERFORM hxy_test.fails(format('SELECT hxy.cancel_auction(%s, %s)', a2, s), '已有人出价', '有人出价后卖家不能撤销');
    PERFORM hxy.set_user_status(admin, s, 'BANNED');
    PERFORM hxy_test.ok((SELECT status FROM hxy.auction WHERE auction_id = a2) = 'CANCELED' AND hxy_test.balance(b) = 500,
                        '卖家被封禁：其拍卖撤销，领先出价原额退回');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '撤销与封禁后账目平衡');
END $t$;

-- 篡改防护：数据库层面的不变量
DO $t$
DECLARE s BIGINT; b BIGINT; c BIGINT; l BIGINT; a BIGINT; bid BIGINT; hold BIGINT;
BEGIN
    s := hxy_test.new_user('80061'); b := hxy_test.new_user('80062'); c := hxy_test.new_user('80063');
    l := hxy.create_listing(s, 1, '篡改测试', '', 4::SMALLINT, 100, 50);
    a := hxy.create_auction(l, s, 10, 5, NULL, INTERVAL '1 hour');
    bid := hxy.place_bid(a, b, 30);
    hold := hxy_test.acct('PLATFORM_AUCTION_HOLD');

    PERFORM hxy_test.fails(format('UPDATE hxy.auction_bid SET amount_points = 1000 WHERE bid_id = %s', bid),
                           '不可修改', '出价金额不可修改');
    PERFORM hxy_test.fails(format('DELETE FROM hxy.auction_bid WHERE bid_id = %s', bid), '不可删除', '出价不可删除');
    PERFORM hxy_test.fails(format('UPDATE hxy.auction SET start_price_points = 1 WHERE auction_id = %s', a),
                           '不可修改', '起拍价等规则不可修改');
    PERFORM hxy_test.fails(format('UPDATE hxy.auction SET ends_at = ends_at - interval ''10 minutes'' WHERE auction_id = %s', a),
                           '只能推迟', '结束时间不能提前');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.auction_bid (auction_id, bidder_id, amount_points, placed_at) VALUES (%s, %s, 32, clock_timestamp())', a, c),
                           '低于最低可出价', '绕过存储过程直接插入的低价出价被触发器拒绝');
    PERFORM hxy_test.fails(format('UPDATE hxy.auction_bid SET status = ''OUTBID'' WHERE bid_id = %s; '
                                  'INSERT INTO hxy.auction_bid (auction_id, bidder_id, amount_points, placed_at, status) VALUES (%s, %s, 40, clock_timestamp(), ''WON'')',
                                  bid, a, c),
                           '必须是领先出价', '新出价不能直接以中标状态写入');
    PERFORM hxy_test.fails(format('SELECT hxy_test.try_transfer(''BID_HOLD'', NULL, ARRAY[[%s,-30],[%s,30]])',
                                  hxy_test.acct('USER', c), hold),
                           '业务引用不正确', '冻结转移必须引用一条出价');
    PERFORM hxy_test.fails(format('INSERT INTO hxy.point_transfer (event_type, occurred_at, bid_id) VALUES (''BID_HOLD'', now(), %s)', bid),
                           'point_transfer_bid_event_key', '同一出价不能被冻结两次');
    PERFORM hxy_test.ok(hxy_test.books_balanced(), '篡改尝试后账目平衡');
END $t$;
