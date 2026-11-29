# Changing Pulse

## Database changes

1. Write the change as a new file `supabase/fix_YYYYMMDDx_short_name.sql` (the letter keeps several fixes on one day in order). It must be safe to run more than once: `create or replace`, `if not exists`, `drop ... if exists` before `create`.
2. To change an existing function, start from its **last** definition in `schema.sql`. Earlier copies are history; the last one is what's live.
3. End the file with `insert into public.pulse_migrations (name) values ('fix_...') on conflict (name) do update set applied_at = now();`
4. Append the same file to the end of `supabase/schema.sql`, so a new install gets everything.
5. Test locally (below), then paste the fix file into the Supabase SQL editor and run it. Check what has run with `select * from pulse_migrations order by applied_at desc;`

## Tests

```bash
# Postgres 16 on a scratch database
psql -c "create database pulse_test"
psql -d pulse_test -v ON_ERROR_STOP=1 -f supabase/tests/bootstrap.sql   # stand-ins for Supabase's auth schema and roles
psql -d pulse_test -v ON_ERROR_STOP=1 -f supabase/schema.sql
psql -d pulse_test -v ON_ERROR_STOP=1 -f supabase/tests/review_fixes_test.sql   # ends with ALL REVIEW FIX TESTS PASSED
python3 scripts/check-overloads.py supabase/schema.sql   # no function left with two argument lists
node scripts/check-pages.mjs                             # every page keeps its security policy
for f in supabase/functions/*/index.ts; do deno check "$f"; done && deno test --no-check -A supabase/functions/
```

GitHub runs all of this on every push (`.github/workflows/test.yml`). The site deploys only when the tests pass, and every deploy stamps scripts with the commit so browsers load the new copy. `.github/workflows/smoke.yml` checks the live site and signing page every 6 hours.

## Pages

- Every `index.html` has a Content-Security-Policy. Scripts load from this site only (`web/vendor/` holds pinned copies of supabase-js and DOMPurify).
- No inline `onclick=` handlers. Use `data-print`, `data-select` or an event listener.
- An inline `<script>` needs its sha256 hash in the page's policy; `node scripts/check-pages.mjs` prints the hash to add.
- Agreement and document HTML goes through `safeHtml()` before it's shown.

## Never commit

The Supabase service_role/secret key, the database connection string, vendor-portal logins, or business data (`supabase/data` is gitignored).
