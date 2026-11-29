-- Tests for fix_20261129b_review_fixes.sql. Run on a scratch database after bootstrap.sql and schema.sql:
--   psql -v ON_ERROR_STOP=1 -f tests/bootstrap.sql -f schema.sql -f tests/review_fixes_test.sql
-- Every check raises an exception on failure, so a clean run ends with "ALL REVIEW FIX TESTS PASSED".
\set QUIET on
set client_min_messages = warning;

create or replace function public.t_err(p_sql text, p_like text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'TEST FAILED: expected an error like "%" from: %', p_like, p_sql;
exception when others then
  if sqlerrm like 'TEST FAILED%' then raise; end if;
  if sqlerrm not ilike '%' || p_like || '%' then raise exception 'TEST FAILED: wrong error "%" (wanted "%") from: %', sqlerrm, p_like, p_sql; end if;
end $$;
create or replace function public.t_ok(p boolean, p_msg text) returns void language plpgsql as $$
begin if not coalesce(p, false) then raise exception 'TEST FAILED: %', p_msg; end if; end $$;
grant execute on function public.t_err(text, text), public.t_ok(boolean, text) to anon, authenticated;

-- ---------------------------------------------------------------- seed (as the database owner)
insert into auth.users (id, email, email_confirmed_at) values
  ('00000000-0000-0000-0000-00000000000a', 'admin@a.test', now()),
  ('00000000-0000-0000-0000-00000000000b', 'member@a.test', now()),
  ('00000000-0000-0000-0000-00000000000c', 'other@a.test', now()),
  ('00000000-0000-0000-0000-00000000000d', 'contractor@a.test', now()),
  ('00000000-0000-0000-0000-00000000000e', 'unconfirmed@a.test', null),
  ('00000000-0000-0000-0000-0000000000f1', 'admin@b.test', now());
insert into workspaces (id, name, join_code, contractor_code, employee_code) values
  ('10000000-0000-0000-0000-00000000000a', 'A', 'JA', 'CA', 'EA'),
  ('10000000-0000-0000-0000-00000000000b', 'B', 'JB', 'CB', 'EB');
insert into profiles (id, workspace_id, display_name, email, role, active) values
  ('00000000-0000-0000-0000-00000000000a', '10000000-0000-0000-0000-00000000000a', 'Admin', 'admin@a.test', 'admin', true),
  ('00000000-0000-0000-0000-00000000000b', '10000000-0000-0000-0000-00000000000a', 'Member', 'member@a.test', 'member', true),
  ('00000000-0000-0000-0000-00000000000c', '10000000-0000-0000-0000-00000000000a', 'Other', 'other@a.test', 'member', true),
  ('00000000-0000-0000-0000-00000000000d', '10000000-0000-0000-0000-00000000000a', 'Contractor', 'contractor@a.test', 'contractor', true),
  ('00000000-0000-0000-0000-0000000000f1', '10000000-0000-0000-0000-00000000000b', 'Admin B', 'admin@b.test', 'admin', true);
insert into agreements (id, workspace_id, template_key, template_name, kind, title, body_html, created_by, owner_id, status) overriding system value values
  (901, '10000000-0000-0000-0000-00000000000a', 'nda', 'NDA', 'nda', 'Public NDA', '<p>ok</p>', '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000a', 'Draft'),
  (902, '10000000-0000-0000-0000-00000000000a', 'consulting', 'Consulting', 'consulting', 'Pay terms', '<p>$40/h</p>', '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000a', 'Draft'),
  (903, '10000000-0000-0000-0000-00000000000a', 'consulting', 'Consulting', 'consulting', 'Mine', '<p>x</p>', '00000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-00000000000b', 'Draft');
insert into projects (id, workspace_id, name, approver_id, manager_id) overriding system value values
  (801, '10000000-0000-0000-0000-00000000000a', 'P1', '00000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-00000000000b'),
  (802, '10000000-0000-0000-0000-00000000000a', 'P2', '00000000-0000-0000-0000-00000000000c', null);
insert into time_entries (workspace_id, user_id, project_id, work_date, hours) values
  ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 801, '2026-11-16', 4),
  ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 802, '2026-11-17', 4),
  ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 801, '2026-11-24', 2);

-- ---------------------------------------------------------------- pure functions
select t_ok(file_kind_ok('application/pdf', 'JVBERi0xLjQK'), 'PDF accepted');
select t_ok(not file_kind_ok('application/pdf', 'PGh0bWw+'), 'HTML posing as PDF refused');
select t_ok(not file_kind_ok('text/html', 'PGh0bWw+'), 'text/html refused');
select t_ok(file_kind_ok('image/jpeg', '/9j/4AAQ'), 'JPEG accepted');
select t_ok(html_is_safe('<p>Fee <b>$40</b> per hour</p>'), 'plain agreement html allowed');
select t_ok(not html_is_safe('<p onclick="x()">hi</p>'), 'event handler refused');
select t_ok(not html_is_safe('<SCRIPT>alert(1)</SCRIPT>'), 'script refused');
select t_ok(not html_is_safe('<a href="javascript:alert(1)">x</a>'), 'javascript: refused');
select t_ok(not html_is_safe('<svg/onload=alert(1)>'), 'svg refused');
select t_ok(url_is_public('https://www.emma.maryland.gov/page.aspx'), 'public https allowed');
select t_ok(not url_is_public('http://example.com'), 'http refused');
select t_ok(not url_is_public('https://169.254.169.254/latest'), 'metadata ip refused');
select t_ok(not url_is_public('https://localhost/x'), 'localhost refused');
select t_ok(not url_is_public('https://db.internal/x'), '.internal refused');
select t_ok(not url_is_public('https://user@10.0.0.1/x'), 'ip with userinfo refused');
select t_ok(not url_is_public('https://abc.supabase.co/rest/v1'), 'supabase host refused');

-- ---------------------------------------------------------------- R2: the trigger refuses unsafe agreement text
select t_err($$update agreements set body_html = '<p>x</p><script>1</script>' where id = 901$$, 'contains code');

-- ---------------------------------------------------------------- R5: a member sees ordinary agreements but not someone else's consulting agreement
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select t_ok((select count(*) from agreements where id = 901) = 1, 'member sees the NDA');
select t_ok((select count(*) from agreements where id = 902) = 0, 'member cannot see the admin''s consulting agreement');
select t_ok((select count(*) from agreements where id = 903) = 1, 'member sees the consulting agreement they own');
reset role;   -- agr_get is internal (called by the signing RPCs); call it as the owner with the member's identity
select t_err($$select agr_get(902)$$, 'private agreement');
set role authenticated;

-- ---------------------------------------------------------------- R8: approvals are per project; only admins pick approvers
select t_ok(not can_approve_week('00000000-0000-0000-0000-00000000000d', week_of('2026-11-16')), 'P1 approver cannot approve a week that also has P2 hours');
select t_ok(can_approve_week('00000000-0000-0000-0000-00000000000d', week_of('2026-11-24')), 'P1 approver can approve a week with only P1 hours');
select t_err($$update projects set approver_id = '00000000-0000-0000-0000-00000000000c' where id = 801$$, 'Only an admin');
select t_ok(not can_manage_project(802), 'a project with no manager is not open to every member');

-- ---------------------------------------------------------------- R9: bid sources must be public https
select t_err($$insert into fed_sources (workspace_id, name, url) values ('10000000-0000-0000-0000-00000000000a', 'x', 'https://169.254.169.254/')$$, 'public https');

-- ---------------------------------------------------------------- R13: server-only lookups
select t_err($$select ws_plan_for('10000000-0000-0000-0000-00000000000b')$$, 'permission denied');
select t_err($$select fed_me('10000000-0000-0000-0000-00000000000b')$$, 'permission denied');

-- ---------------------------------------------------------------- B22: browser error log works for signed-in and anonymous visitors, rate limited
select client_error_log('test error', 'core.js:1', '/timecards/', 'test');
reset role;
select set_config('request.jwt.claim.sub', '', false);
set role anon;
select set_config('request.jwt.claim.sub', '', false);
select client_error_log('anon error', 'sign.js:1', '/sign/', 'test');
select t_err($$select * from client_errors$$, 'permission denied');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select t_ok((select count(*) from client_errors) = 2, 'two errors logged');
select t_ok((select workspace_id from client_errors where message = 'test error') = '10000000-0000-0000-0000-00000000000a', 'signed-in error carries the workspace');

-- ---------------------------------------------------------------- R1, R7: receipts
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select t_err($$insert into expense_receipts (workspace_id, user_id, name, mime, data_b64) values ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 'x.html', 'text/html', 'PGh0bWw+')$$, 'photo');
select t_err($$insert into expense_receipts (workspace_id, user_id, name, mime, data_b64) values ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 'x.pdf', 'application/pdf', 'PGh0bWw+')$$, 'photo');
insert into expense_receipts (workspace_id, user_id, name, mime, data_b64) values ('10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 'r.pdf', 'application/pdf', 'JVBERi0xLjQK');
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into expense_reports (id, workspace_id, user_id, title, status) overriding system value values (701, '10000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000d', 'Nov', 'Draft');
insert into expense_items (workspace_id, report_id, spent_on, amount, receipt_id) select '10000000-0000-0000-0000-00000000000a', 701, '2026-11-19', 10, id from expense_receipts;
update expense_reports set status = 'Submitted', submitted_at = now() where id = 701;
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000d', false);
select t_err($$update expense_receipts set name = 'swap.pdf'$$, 'submitted report');

-- ---------------------------------------------------------------- R4: an unconfirmed email is not an operator and does not claim records
reset role;
select set_config('request.jwt.claim.sub', '', false);
insert into pulse_operators (email) values ('unconfirmed@a.test') on conflict do nothing;
insert into profiles (id, workspace_id, display_name, email, role, active) values
  ('00000000-0000-0000-0000-00000000000e', '10000000-0000-0000-0000-00000000000a', 'Unconfirmed', 'unconfirmed@a.test', 'member', true);
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000e', false);
select t_ok(not is_operator(), 'unconfirmed email is not an operator');

-- ---------------------------------------------------------------- B24: audit trail
reset role;
select set_config('request.jwt.claim.sub', '', false);
select t_ok((select count(*) from audit_log where tbl = 'expense_reports' and op = 'INSERT') >= 1, 'expense report insert audited');
select t_ok((select count(*) from audit_log where tbl = 'profiles') >= 1, 'profile changes audited');

-- ---------------------------------------------------------------- B26: policies are rewritten and still work
select t_ok((select count(*) from pg_policies where schemaname = 'public' and qual ~ '(?<!SELECT )\mws\(\)') = 0, 'no bare ws() left in policies');

reset role;
select set_config('request.jwt.claim.sub', '', false);
drop function public.t_err(text, text);
drop function public.t_ok(boolean, text);
\echo ALL REVIEW FIX TESTS PASSED
