-- 5_staggered_locks.sql
-- Staggered pick locks: each fight locks on its own, a set number of minutes
-- after the one before it, so people can join late and still pick every fight
-- that hasn't started.
--
-- How a fight's lock time is worked out:
--   base = the fight's starts_at (ESPN import sets this per segment:
--          early prelims / prelims / main card), or the card's lock_at.
--   Within each group of fights that share the same base time, the first
--   bout of that group (the one lowest on the card) locks at the base time,
--   the next one up locks lock_gap_min later, and so on.
--   Example, gap 30: early prelims 2:00, 2:30, 3:00, 3:30; prelims 4:00 ... 5:30;
--   main card 6:00 ... 8:00 (main event last).
--   A fight given its own exact time ("@ 5:40pm") is alone in its group,
--   so it locks at exactly that time.
--
-- Admin overrides (from the fight's buttons in the app):
--   locked = true         -> locked now ("Lock now")
--   open_override = true  -> open again even after its scheduled lock ("Reopen")
--
-- Nothing here changes data the ESPN import writes, so the import keeps working
-- as before. Safe to run more than once.

alter table public.settings add column if not exists lock_gap_min int not null default 30
  check (lock_gap_min between 0 and 240);
alter table public.fights add column if not exists open_override boolean not null default false;

-- The scheduled lock time for one fight (ignores manual Lock now / Reopen).
create or replace function public.fight_lock_at(fid uuid) returns timestamptz
language sql stable security definer set search_path = public as $$
  with me as (
    select f.id, f.card_id, f.position, coalesce(f.starts_at, c.lock_at) as base
    from public.fights f join public.cards c on c.id = f.card_id
    where f.id = fid
  )
  select me.base
         + make_interval(mins => coalesce((select lock_gap_min from public.settings where id = 1), 30)
             * (select count(*)::int
                from public.fights o join public.cards oc on oc.id = o.card_id
                where o.card_id = me.card_id
                  and coalesce(o.starts_at, oc.lock_at) = me.base
                  and (o.position > me.position or (o.position = me.position and o.id > me.id))))
  from me
  where me.base is not null;
$$;

-- True while a fight still accepts picks. Enforced by the database (the picks
-- table policies call this), so nobody can change a pick after the fight locks.
create or replace function public.fight_open(fid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((
    select f.winner is null and not f.locked and c.status = 'open' and not c.legacy
           and (f.open_override
                or now() < coalesce(public.fight_lock_at(f.id), 'infinity'::timestamptz))
    from public.fights f join public.cards c on c.id = f.card_id
    where f.id = fid), false);
$$;

revoke execute on function public.fight_lock_at(uuid) from public, anon;
grant execute on function public.fight_lock_at(uuid) to authenticated;
revoke execute on function public.fight_open(uuid) from public, anon;
grant execute on function public.fight_open(uuid) to authenticated;

-- Standings start date: the Standings tab counts only cards on or after this date
-- (older cards stay viewable under "All time"). Admin can change it in Settings.
alter table public.settings add column if not exists standings_since date;
