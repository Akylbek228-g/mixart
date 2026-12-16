-- Synthetic fixtures only. Run inside a transaction on a disposable, empty database.
insert into auth.users(id) values
 ('00000000-0000-4000-8000-000000000001'),('00000000-0000-4000-8000-000000000002'),
 ('00000000-0000-4000-8000-000000000003'),('00000000-0000-4000-8000-000000000004');
insert into mixart_private.staff(id,user_id,role,active,display_name)
select id,id,case when right(id::text,1)='2' then 'business_admin' else 'operator' end,
       right(id::text,1)<>'3','Fixture'
from auth.users where id::text in ('00000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003');

do $$
declare
  st uuid; svc uuid; q uuid; k uuid;
  actor uuid:='00000000-0000-4000-8000-000000000001';
begin
  insert into mixart_private.settings(version,effective_at,weekly_hours,limits)
    values(1,now(),'{}','{}') returning id into st;
  insert into mixart_private.services(stable_code,category,name_ru,name_kk,unit,pricing_mode,price_kzt,active,online)
    values('TEST_ONLY','fixture','Test','Test','unit','unit',500,true,true) returning id into svc;
  for n in 1..7 loop
    k:=('10000000-0000-4000-8000-00000000000'||n)::uuid;
    q:=gen_random_uuid();
    insert into mixart_private.orders(id,channel,locale,settings_id,current_quote_id,preferred_method,pickup_code)
      values(k,case when n=7 then 'online' else 'walk_in' end,'ru',st,q,
        case when n=4 then 'cash' else 'kaspi' end, case when n=7 then '0000' end);
    if n=7 then
      insert into mixart_private.order_contacts(order_id,name,normalized_phone,consent_version,consent_at,consent_channel)
        values(k,'Fixture','+70000000000','test',now(),'test');
      insert into mixart_private.order_access(id,order_id,token_hash,expires_at)
        values(k,k,sha256(uuid_send(gen_random_uuid())),now()+interval '1 hour');
    end if;
    insert into mixart_private.quotes(id,order_id,version,kind,total_kzt,created_by)
      values(q,k,1,'final',500,actor);
    insert into mixart_private.quote_items(order_id,quote_id,line_no,service_id,service_version,qty)
      values(k,q,1,svc,1,1);
    if n<>6 then
      update mixart_private.quotes set state='accepted',accepted_at=now(),accepted_by=actor,
        acceptance_channel='in_person' where id=q;
      update mixart_private.orders set version=2,status='accepted',accepted_quote_id=q where id=k;
    end if;
  end loop;
  insert into mixart_private.upload_sessions(id,binding_hash,settings_id,order_id,state,max_bytes,
      expected_count,expected_bytes,consumed_at)
    values(k,sha256(uuid_send(gen_random_uuid())),st,k,'consumed',1000000,1,20,now());
  insert into mixart_private.order_files(id,order_id,session_id,slot,kind,declared_bytes,actual_bytes,
      digest,mime,scan_state)
    values(k,k,k,1,'original',20,20,sha256(uuid_send(gen_random_uuid())),'application/pdf','clean');
end $$;
set constraints all immediate;
