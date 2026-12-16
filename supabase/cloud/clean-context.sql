do $$
begin
  if current_user<>'mixart_probe' or nullif(current_setting('request.jwt.claim.sub',true),'') is not null
     or nullif(current_setting('request.jwt.claims',true),'') is not null
     or nullif(current_setting('mixart.target',true),'') is not null then
    raise exception 'pool context leak';
  end if;
end $$;
