-- psql only. Connect via Supavisor session mode, no DSN/password on command line.
\set ON_ERROR_STOP on
\set VERBOSITY terse
select current_user='postgres' and current_database()='postgres'
  and :'ref' ~ '^[a-z0-9]{20}$' and :'USER' = 'postgres.' || :'ref'
  and :'HOST' ~ '^aws-[0-9]+-[a-z0-9-]+[.]pooler[.]supabase[.]com$'
  and :'PORT'='5432' as correct_target \gset
\if :correct_target
\else
  \echo 'STOP: unexpected project, login or endpoint'
  select 1/0;
\endif
