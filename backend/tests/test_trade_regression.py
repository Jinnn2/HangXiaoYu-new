"""交易接口联调：越权、重复操作和退款后的账本结果。"""


def test_trade_retries_and_outsider_access(lin, wang, anon, admin):
    response = anon.post('/api/auth/register', json={
        'student_no': '99990002', 'display_name': '第三人', 'password': 'abcdef'})
    assert response.status_code == 200, response.text
    category = wang.get('/api/categories').json()[0]['category_id']

    def new_order(title):
        item = wang.post('/api/listings', json={
            'category_id': category, 'title': title, 'condition_level': 4,
            'current_price_points': 20})
        assert item.status_code == 200, item.text
        response = lin.post('/api/orders', json={'listing_id': item.json()['listing_id']})
        assert response.status_code == 200, response.text
        return response.json()['order_id']

    buyer_before = lin.get('/api/auth/me').json()['spendable_points']
    seller_before = wang.get('/api/auth/me').json()['spendable_points']
    oid = new_order('越权与重试测试')
    assert anon.get(f'/api/orders/{oid}').status_code == 403
    for action in ('pay', 'cancel', 'deliver', 'confirm', 'request-cancel', 'not-received'):
        assert anon.post(f'/api/orders/{oid}/{action}').status_code == 400
    assert lin.get(f'/api/orders/{oid}').json()['status'] == 'PENDING_PAYMENT'
    assert lin.post(f'/api/orders/{oid}/pay').status_code == 200
    assert lin.post(f'/api/orders/{oid}/pay').status_code == 400
    assert wang.post(f'/api/orders/{oid}/deliver').status_code == 200
    assert lin.post(f'/api/orders/{oid}/confirm').status_code == 200
    assert lin.post(f'/api/orders/{oid}/confirm').status_code == 400
    assert len(lin.get(f'/api/orders/{oid}').json()['transfers']) == 4
    assert lin.get('/api/auth/me').json()['spendable_points'] == buyer_before - 20
    assert wang.get('/api/auth/me').json()['spendable_points'] == seller_before + 20

    oid = new_order('退款重试测试')
    assert lin.post(f'/api/orders/{oid}/pay').status_code == 200
    assert lin.post(f'/api/orders/{oid}/request-cancel').status_code == 200
    review = next(r for r in admin.get('/api/admin/reviews').json() if r['order_id'] == oid)
    url = f"/api/admin/reviews/{review['review_id']}/resolve"
    assert lin.post(url, json={'decision': 'CANCEL'}).status_code == 403
    assert admin.post(url, json={'decision': 'CANCEL'}).status_code == 200
    assert admin.post(url, json={'decision': 'CANCEL'}).status_code == 400
    order = lin.get(f'/api/orders/{oid}').json()
    assert order['status'] == 'CANCELED' and len(order['transfers']) == 4
    assert lin.get('/api/auth/me').json()['spendable_points'] == buyer_before - 20
    stats = admin.get('/api/admin/stats').json()
    assert stats['balance_sum'] == 0 and stats['mismatched_accounts'] == 0
