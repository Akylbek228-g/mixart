-- Disposable project ONLY. Financial history cannot be cleaned up row-by-row.
\ir target.sql
select :'dev_ref' ~ '^[a-z0-9]{20}$' and :'ref'<>:'dev_ref'
   and :'scratch_ref'=:'ref' as isolated \gset
\if :isolated
\else
  \echo 'STOP: disposable project required'
  select 1/0;
\endif
begin;
set local search_path = mixart_private, pg_catalog;
select set_config('mixart.test_ref', :'ref', true) is not null as bound;
do $seed$
declare
  ref text:=current_setting('mixart.test_ref');
  a uuid; b uuid; st uuid; svc uuid; q uuid:=gen_random_uuid();
  k uuid:='10000000-0000-4000-8000-000000000001';
  t regclass; occupied boolean;
begin
  if (select count(*) from auth.users)<>2
     or (obj_description('mixart_private'::regnamespace,'pg_namespace')::jsonb->>'variant')
           is distinct from 'mixart-cloud-1.2.4' then raise exception 'not a fresh test project'; end if;
  for t in select oid from pg_class where relnamespace='mixart_private'::regnamespace and relkind='r' loop
    execute format('select exists(select from %s)',t) into occupied;
    if occupied then raise exception 'nonempty project, stop'; end if;
  end loop;
  select id into strict a from auth.users where email='mixart-'||ref||'-a@example.com' and email_confirmed_at is not null;
  select id into strict b from auth.users where email='mixart-'||ref||'-b@example.com' and email_confirmed_at is not null;
  insert into staff(id,user_id,role,active,display_name)
    values(a,a,'operator',true,'Synthetic A'),(b,b,'business_admin',true,'Synthetic B');
  insert into settings(version,effective_at,weekly_hours,limits) values(1,now(),'{}','{}') returning id into st;
  insert into services(stable_code,category,name_ru,name_kk,unit,pricing_mode,price_kzt,active,online)
    values('CLOUD_PROBE_ONLY','fixture','Test','Test','unit','unit',500,true,false) returning id into svc;
  insert into orders(id,channel,locale,settings_id,current_quote_id,preferred_method)
    values(k,'walk_in','ru',st,q,'cash');
  insert into quotes(id,order_id,version,kind,total_kzt,created_by) values(q,k,1,'final',500,a);
  insert into quote_items(order_id,quote_id,line_no,service_id,service_version,qty) values(k,q,1,svc,1,1);
  update quotes set state='accepted',accepted_at=now(),accepted_by=a,acceptance_channel='in_person' where id=q;
  update orders set version=2,status='accepted',accepted_quote_id=q where id=k;
end $seed$;
set constraints all immediate;
commit;
