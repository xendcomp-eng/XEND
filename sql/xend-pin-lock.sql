-- Stricter PIN tries (per bracelet, on the server):
-- 3 free tries, then 1 min, 5 min, 15 min, 1 hour, then 24 hours for every further wrong PIN.
-- Tries made while locked are refused and not counted. Only a correct PIN resets the count.
-- Only the email PIN reset lifts a lock early; admin Reset PIN does not.
create or replace function public._pin_lock_for(f integer)
returns timestamptz language sql stable set search_path to 'public' as $$
  select case when f <= 3 then null
              when f = 4 then now() + interval '1 minute'
              when f = 5 then now() + interval '5 minutes'
              when f = 6 then now() + interval '15 minutes'
              when f = 7 then now() + interval '1 hour'
              else now() + interval '24 hours' end
$$;

-- what the login screen may say: seconds to wait, and free tries left before a wait
create or replace function public._pin_info(g public.xc_guests)
returns jsonb language sql stable set search_path to 'public' as $$
  select jsonb_build_object(
    'wait', greatest(0, ceil(extract(epoch from (coalesce(g.locked_until, now()) - now()))))::int,
    'left', greatest(0, 3 - coalesce(g.fails, 0)))
$$;

create or replace function public.pin_status(k text)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  select * into g from public.xc_guests where active and (token = lower(trim(k)) or uid = lower(trim(k))) limit 1;
  if not found then return null; end if;
  return public._pin_info(g);
end $$;

create or replace function public.claim_login(n text, pin_ text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare b public.blank_bracelets%rowtype; g public.xc_guests; i jsonb;
begin
  select * into b from public.blank_bracelets where lower(username) = lower(trim(n)) and claimed_at is not null;
  if found then
    g := public._guest_auth(b.token, pin_);
    if g.id is not null then return jsonb_build_object('ok', true, 'token', b.token); end if;
    select public._pin_info(x) into i from public.xc_guests x where x.active and x.token = b.token limit 1;
    return jsonb_build_object('ok', false, 'text', 'Wrong username or PIN.') || coalesce(i, '{}'::jsonb);
  end if;
  return public.guest_login(n, pin_);
end $$;

create or replace function public.guest_login(n text, pin_ text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  select * into g from public.xc_guests where active and lower(name) = lower(trim(coalesce(n,''))) order by (pin = pin_) desc limit 1;
  if not found then return jsonb_build_object('ok',false,'text','Wrong name or PIN.'); end if;
  if g.locked_until is not null and g.locked_until > now() then
    return jsonb_build_object('ok',false,'text','Too many tries.') || public._pin_info(g);
  end if;
  if g.pin <> pin_ then
    update public.xc_guests set fails = fails + 1, locked_until = coalesce(public._pin_lock_for(fails + 1), locked_until) where id = g.id returning * into g;
    return jsonb_build_object('ok',false,'text','Wrong name or PIN.') || public._pin_info(g);
  end if;
  update public.xc_guests set fails = 0, locked_until = null where id = g.id;
  return jsonb_build_object('ok',true,'text','OK','token',g.token);
end $$;

-- admin reset keeps any lock in place; the email reset (below) lifts it
create or replace function public.admin_pin_reset(gid uuid)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare n text;
begin
  if coalesce(public._role(),'') <> 'admin' then raise exception 'Admins only.'; end if;
  update public.xc_guests set pin = '0000', pin_temp = true where id = gid and active returning name into n;
  if n is null then raise exception 'Card not found.'; end if;
  update public.guests set pin = '0000' where id = gid;
  update public.xc_pin_resets set used = true where guest_id = gid and not used;
  return jsonb_build_object('ok', true, 'text', n||'''s PIN is now 0000. They must choose a new one when they log in.');
end $$;

create or replace function public.pin_reset_finish(p_who text, p_code text, p_new text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests; r public.xc_pin_resets;
begin
  if coalesce(p_new,'') !~ '^[0-9]{4,6}$' then return jsonb_build_object('ok',false,'text','Your new PIN must be 4 to 6 digits.'); end if;
  if p_new = '0000' then return jsonb_build_object('ok',false,'text','Pick a PIN other than 0000.'); end if;
  g := public._reset_find(p_who);
  if g.id is null then return jsonb_build_object('ok',false,'text','That code is wrong or has expired.'); end if;
  select * into r from public.xc_pin_resets x where x.guest_id = g.id and not x.used and x.created_at > now() - interval '15 minutes' order by x.created_at desc limit 1 for update;
  if r.id is null then return jsonb_build_object('ok',false,'text','That code is wrong or has expired. Ask for a new one.'); end if;
  if r.tries >= 5 then return jsonb_build_object('ok',false,'text','Too many wrong tries. Ask for a new code.'); end if;
  if r.code_hash <> encode(extensions.digest(btrim(coalesce(p_code,'')) || ':' || g.id::text, 'sha256'),'hex') then
    update public.xc_pin_resets set tries = tries + 1 where id = r.id;
    return jsonb_build_object('ok',false,'text','That code is wrong. '||greatest(4 - r.tries,0)||' tries left.'); end if;
  update public.xc_pin_resets set used = true where guest_id = g.id and not used;
  update public.xc_guests set pin = p_new, pin_temp = false, fails = 0, locked_until = null where id = g.id;
  return jsonb_build_object('ok',true,'token',g.token,'name',g.name);
end $$;

revoke all on function public._pin_info(public.xc_guests) from public, anon, authenticated;
grant execute on function public.pin_status(text) to anon, authenticated;
-- old leftover that checked the PIN with no limit
revoke all on function public.save_card(text, text, text, text, text) from public, anon, authenticated;
