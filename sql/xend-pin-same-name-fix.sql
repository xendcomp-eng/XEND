-- XEND: PIN changes failed for people who share a name (Dec 19 2026)
-- A unique index on (lower(name), pin) refused any PIN that another active account with the
-- same name already used. The email reset then failed with a raw 409 "duplicate key" error,
-- and change_pin said "Choose a different PIN", which also told the user someone with their
-- name uses that PIN. Accounts are found by bracelet code, username or handle, so the index
-- is not needed. Name logins now ask for the username when a name is shared.

drop index if exists public.xc_guests_name_pin;

create or replace function public.guest_login(n text, pin_ text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare g public.xc_guests; nm text := lower(trim(coalesce(n,''))); same int; hit int;
begin
  select count(*) into same from public.xc_guests where active and lower(name) = nm;
  if same = 0 then return jsonb_build_object('ok',false,'text','Wrong name or PIN.'); end if;

  select count(*) into hit from public.xc_guests
   where active and lower(name) = nm and pin = pin_ and (locked_until is null or locked_until <= now());
  if hit > 1 then
    return jsonb_build_object('ok',false,'text','More than one account has this name. Log in with your username instead.');
  end if;
  if hit = 1 then
    select * into g from public.xc_guests
     where active and lower(name) = nm and pin = pin_ and (locked_until is null or locked_until <= now()) limit 1;
    update public.xc_guests set fails = 0, locked_until = null where id = g.id;
    return jsonb_build_object('ok',true,'text','OK','token',g.token);
  end if;

  -- no match: only count a wrong try when the name belongs to exactly one account,
  -- so a shared name never locks somebody else out
  if same = 1 then
    select * into g from public.xc_guests where active and lower(name) = nm limit 1;
    if g.locked_until is not null and g.locked_until > now() then
      return jsonb_build_object('ok',false,'text','Too many tries.') || public._pin_info(g);
    end if;
    update public.xc_guests set fails = fails + 1, locked_until = coalesce(public._pin_lock_for(fails + 1), locked_until)
     where id = g.id returning * into g;
    return jsonb_build_object('ok',false,'text','Wrong name or PIN.') || public._pin_info(g);
  end if;
  return jsonb_build_object('ok',false,'text','Wrong name or PIN. If more than one person has your name, log in with your username.');
end $function$;
