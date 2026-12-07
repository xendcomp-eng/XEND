-- XEND security hardening (Dec 2026)

-- 1. PIN guessing: lock longer after each round of wrong tries.
--    5 wrong -> 5 min, 10 -> 10 min, 15 -> 20 min ... up to 24 hours. A right PIN resets it.
create or replace function public._pin_lock_for(f int)
returns timestamptz language sql stable set search_path to 'public' as $$
  select case when f > 0 and f % 5 = 0
    then now() + least(interval '5 minutes' * power(2, f / 5 - 1), interval '24 hours') end
$$;
revoke all on function public._pin_lock_for(int) from public, anon, authenticated;

create or replace function public._guest_auth(k text, pin_ text)
returns public.xc_guests language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  select * into g from public.xc_guests where active and (token = lower(trim(k)) or uid = lower(trim(k))) limit 1;
  if not found then return null; end if;
  if g.locked_until is not null and g.locked_until > now() then return null; end if;
  if g.pin = pin_ then
    if g.fails > 0 or g.locked_until is not null then
      update public.xc_guests set fails = 0, locked_until = null where id = g.id;
    end if;
    return g;
  end if;
  update public.xc_guests set fails = fails + 1, locked_until = coalesce(public._pin_lock_for(fails + 1), locked_until) where id = g.id;
  return null;
end $$;

create or replace function public.guest_login(n text, pin_ text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  select * into g from public.xc_guests where active and lower(name) = lower(trim(coalesce(n,''))) order by (pin = pin_) desc limit 1;
  if not found then return jsonb_build_object('ok',false,'text','Wrong name or PIN.'); end if;
  if g.locked_until is not null and g.locked_until > now() then
    return jsonb_build_object('ok',false,'text','Too many tries. Wait a while and try again.');
  end if;
  if g.pin <> pin_ then
    update public.xc_guests set fails = fails + 1, locked_until = coalesce(public._pin_lock_for(fails + 1), locked_until) where id = g.id;
    return jsonb_build_object('ok',false,'text','Wrong name or PIN.');
  end if;
  update public.xc_guests set fails = 0, locked_until = null where id = g.id;
  return jsonb_build_object('ok',true,'text','OK','token',g.token);
end $$;

-- 2. Internal helpers: only other database functions may call them, not the public.
revoke execute on function public._vend_bal(uuid) from public, anon, authenticated;
revoke execute on function public._story_friend(text, text) from public, anon, authenticated;
revoke execute on function public._buyer_code_new() from public, anon, authenticated;
revoke execute on function public._val(bigint) from public, anon, authenticated;
revoke execute on function public._rate() from public, anon, authenticated;
revoke execute on function public._cls_json(public.xc_classes) from public, anon, authenticated;
revoke execute on function public._cls_guest(text, text) from public, anon, authenticated;
revoke execute on function public._claim_blocked() from public, anon, authenticated;
revoke execute on function public._key_new() from public, anon, authenticated;

-- 3. Fixed search path on every remaining function (Supabase advisor warning)
alter function public._cls_live(public.xc_classes) set search_path to 'public';
alter function public._cls_state(public.xc_classes) set search_path to 'public';
alter function public._cls_code() set search_path to 'public';
alter function public._bag_code() set search_path to 'public';
alter function public._bag_photo_ok(text) set search_path to 'public';
alter function public._snap_price(integer) set search_path to 'public';
alter function public.xc_code() set search_path to 'public';
alter function public.xc_orders_guard() set search_path to 'public';
alter function public._claim_ip() set search_path to 'public';
alter function public._buyer_norm(text) set search_path to 'public';
alter function public._key_new() set search_path to 'public';
alter function public._key_show(text) set search_path to 'public';
alter function public.lg_cap(jsonb) set search_path to 'public';
alter function public.xc_guests_split() set search_path to 'public';
alter function public.lg_now() set search_path to 'public';

notify pgrst, 'reload schema';
