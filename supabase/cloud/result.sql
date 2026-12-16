begin read only;
select count(*) filter(where event='payment') as receipts,
       count(*) filter(where event='refund') as refunds,
       coalesce(sum(case when event='payment' then amount_kzt else -amount_kzt end),0) as net_kzt,
       (select count(*) from mixart_private.order_events where order_id='10000000-0000-4000-8000-000000000001'
          and event_type='refund_reserved') as reservations,
       (select version from mixart_private.orders where id='10000000-0000-4000-8000-000000000001') as version
from mixart_private.payments where order_id='10000000-0000-4000-8000-000000000001';
rollback;
