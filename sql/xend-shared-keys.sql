-- XEND: shared activation keys
-- Bracelets and activation keys are generated together (same count).
-- Any unused key activates any blank bracelet. Keys put the buyer on XEND Base;
-- they can upgrade to Pro 1 themselves. The buyer types their name at activation.

alter table public.claim_ids add column if not exists kind text;
alter table public.claim_ids add column if not exists batch_id uuid;

-- XK + 8 characters, stored without dashes (XK7Q2MF4TD), shown as XK-7Q2M-F4TD
create or replace function public._key_new()
returns text language plpgsql as $$
declare a text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; b bytea := decode(replace(gen_random_uuid()::text,'-',''),'hex'); o text := 'XK'; i int;
begin
  for i in 0..7 loop o := o || substr(a, (get_byte(b,i) % 31) + 1, 1); end loop;
  return o;
end $$;

create or replace function public._key_show(k text)
returns text language sql immutable as $$
  select case when k ~ '^XK[A-Z0-9]{8}$' then 'XK-' || substr(k,3,4) || '-' || substr(k,7,4) else k end
$$;

-- make n keys in one batch (staff only)
create or replace function public._key_make(n int, p_batch uuid, p_event uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare r jsonb := '[]'::jsonb; k text; i int := 0;
begin
  while i < n loop
    k := public._key_new();
    begin
      insert into public.claim_ids(user_id, name, room, event_id, plan, kind, batch_id)
      values (k, '', '', p_event, 'base', 'key', p_batch);
      r := r || to_jsonb(public._key_show(k)); i := i + 1;
    exception when unique_violation then null;
    end;
  end loop;
  return r;
end $$;
revoke all on function public._key_make(int, uuid, uuid) from public, anon, authenticated;

-- Generate: n bracelets and n keys together
create or replace function public.batch_create(n integer, p_event uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare b uuid := gen_random_uuid(); br jsonb;
begin
  if not public.xc_staff() then raise exception 'Not allowed'; end if;
  if n is null or n < 1 or n > 10000 then raise exception 'Choose 1 to 10000'; end if;
  br := public.blank_create(n, p_event);
  return jsonb_build_object('batch', b, 'bracelets', br, 'keys', public._key_make(n, b, p_event));
end $$;

-- keys only: for bracelets written with the phone, or to top up old stock
create or replace function public.key_create(n integer)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.xc_staff() then raise exception 'Not allowed'; end if;
  if n is null or n < 1 or n > 10000 then raise exception 'Choose 1 to 10000'; end if;
  return public._key_make(n, gen_random_uuid(), null);
end $$;

create or replace function public.key_list(only_unused boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.xc_staff() then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('key', public._key_show(user_id), 'used', used_at is not null,
                  'username', username, 'name', name, 'batch', batch_id, 'created_at', created_at) order by created_at, user_id)
          from public.claim_ids where kind = 'key' and (not only_unused or used_at is null)), '[]'::jsonb);
end $$;

-- stock numbers now include keys
create or replace function public.blank_stats(eid uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.xc_staff() then raise exception 'Not allowed'; end if;
  return (select jsonb_build_object('total', count(*), 'unclaimed', count(*) filter (where claimed_at is null),
          'claimed', count(*) filter (where claimed_at is not null),
          'ids_pending', (select count(*) from claim_ids where used_at is null),
          'ids_used', (select count(*) from claim_ids where used_at is not null),
          'keys_unused', (select count(*) from claim_ids where kind = 'key' and used_at is null),
          'keys_used', (select count(*) from claim_ids where kind = 'key' and used_at is not null))
          from blank_bracelets where eid is null or event_id = eid);
end $$;

-- activation: same as before, plus the buyer's name for keys that have none
drop function if exists public.serial_claim_with_id(text, text, text, text);
drop function if exists public.claim_with_id(text, text, text, text);

create function public.claim_with_id(k text, uid text, u text, pin_ text, nm text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare r jsonb; bi public.buyer_ids; tmp text; loguid text := uid; v_nm text := btrim(coalesce(nm,'')); v_uid text := public._buyer_norm(uid);
begin
  if public._claim_blocked() then
    return jsonb_build_object('ok', false, 'text', 'Too many wrong tries. Wait 15 minutes and try again.');
  end if;

  select * into bi from public.buyer_ids where replace(code, '-', '') = v_uid for update;
  if found then
    loguid := bi.code;
    if not bi.active then
      r := jsonb_build_object('ok', false, 'text', 'That buyer ID is no longer valid. Ask for help.');
    elsif bi.claimed >= bi.qty then
      r := jsonb_build_object('ok', false, 'text', 'Every bracelet on this buyer ID has already been activated.');
    else
      tmp := replace(bi.code, '-', '') || '_' || (bi.claimed + 1);
      delete from public.claim_ids where user_id = tmp and used_at is null;
      insert into public.claim_ids(user_id, name, room) values (tmp, bi.name, '');
      r := to_jsonb(public._claim_with_id_orig(k, tmp, u, pin_));
      if coalesce((r ->> 'ok')::boolean, false) then
        update public.buyer_ids set claimed = claimed + 1 where id = bi.id;
      else
        delete from public.claim_ids where user_id = tmp;
      end if;
    end if;
  else
    -- a shared key has no name yet: take the one the buyer typed
    if exists (select 1 from public.claim_ids where user_id = v_uid and used_at is null and coalesce(btrim(name),'') = '') then
      if length(v_nm) < 2 or length(v_nm) > 60 then
        return jsonb_build_object('ok', false, 'text', 'Enter your name (2 to 60 characters).', 'need_name', true);
      end if;
      update public.claim_ids set name = v_nm where user_id = v_uid and used_at is null;
    end if;
    r := to_jsonb(public._claim_with_id_orig(k, uid, u, pin_));
    if not coalesce((r ->> 'ok')::boolean, false) then
      update public.claim_ids set name = '' where user_id = v_uid and used_at is null and kind = 'key';
    else
      update public.xc_guests g set plan = 'base'
       where g.token = lower(k) and g.plan is null
         and exists (select 1 from public.claim_ids c where c.user_id = v_uid and c.kind = 'key');
    end if;
  end if;

  if coalesce((r ->> 'ok')::boolean, false) then
    insert into public.claim_log(token, code, uid, username, name)
    values (k, coalesce((select serial from public.bracelet_serials where token = k),
                        to_jsonb(public.blank_info(k)) ->> 'code'), loguid, u, r ->> 'name');
  elsif not coalesce((r ->> 'need_name')::boolean, false) then
    insert into public.claim_fail(ip) values (public._claim_ip());
  end if;
  return r;
end $$;

create function public.serial_claim_with_id(s text, uid text, u text, pin_ text, nm text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
begin return to_jsonb(public.claim_with_id(public._serial_token(s), uid, u, pin_, nm)); end $$;

grant execute on function public.claim_with_id(text, text, text, text, text) to anon, authenticated;
grant execute on function public.serial_claim_with_id(text, text, text, text, text) to anon, authenticated;
grant execute on function public.batch_create(integer, uuid) to anon, authenticated;
grant execute on function public.key_create(integer) to anon, authenticated;
grant execute on function public.key_list(boolean) to anon, authenticated;

notify pgrst, 'reload schema';
