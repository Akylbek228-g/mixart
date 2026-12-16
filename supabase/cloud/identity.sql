-- Include inside BEGIN. The harness supplies only the verified synthetic UUID.
set local statement_timeout='45s';
set local lock_timeout='35s';
set local role mixart_backend;
select set_config('request.jwt.claim.sub', :'subject',true) is not null
   and set_config('request.jwt.claims',json_build_object('sub',:'subject')::text,true) is not null as bound \gset
