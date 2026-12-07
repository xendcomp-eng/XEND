-- XEND bracelet tools: reset (key burned) and move an account to a new bracelet
alter table public.blank_bracelets add column if not exists retired_at timestamptz;

create or replace function public._bracelet_ref(p text) returns text language plpgsql stable security definer set search_path to 'public' as $$
declare v text := btrim(coalesce(p,'')); t text;
begin
  if v ~* '^[0-9a-f]{32}$' then select token into t from public.blank_bracelets where token = lower(v); if t is not null then return t; end if; end if;
  v := coalesce(substring(v from '[#?&/]b[=/]([0-9a-fA-F]{32})'), v);
  if v ~* '^[0-9a-f]{32}$' then select token into t from public.blank_bracelets where token = lower(v); if t is not null then return t; end if; end if;
  select token into t from public.blank_bracelets where replace(code,'-','') = upper(replace(replace(v,'-',''),' ','')) limit 1;
  if t is not null then return t; end if;
  select token into t from public.bracelet_serials where serial = upper(v) limit 1;
  return t;
end $$;

create or replace function public.blank_info(k text) returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('code', code, 'claimed', claimed_at is not null, 'retired', retired_at is not null) from public.blank_bracelets where token = lower(k)
$$;

-- admin: what is this bracelet?
create or replace function public.bracelet_lookup(p_ref text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare t text; b public.blank_bracelets; g public.xc_guests; m bigint;
begin
  if (public.me()->>'role') <> 'admin' then raise exception 'Admins only'; end if;
  t := public._bracelet_ref(p_ref);
  if t is null then return jsonb_build_object('ok',false,'text','No bracelet found with that code.'); end if;
  select * into b from public.blank_bracelets where token = t;
  select * into g from public.xc_guests where token = t and active limit 1;
  select money_balance into m from public.guests where token = t and active limit 1;
  return jsonb_build_object('ok',true,'token',t,'code',b.code,'claimed',b.claimed_at is not null,'claimed_at',b.claimed_at,'retired',b.retired_at is not null,
    'name',g.name,'username',coalesce(g.handle,b.username),'points',coalesce(g.balance,0),'money',coalesce(m,0),'has_account',g.id is not null);
end $$;

-- admin: back to blank; the old key stays used (burned); old account closed but kept
create or replace function public.blank_reset(k text, force boolean default false) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare t text; v_pts numeric; v_money numeric; v_new text := replace(gen_random_uuid()::text,'-','');
begin
  if (public.me()->>'role') <> 'admin' then raise exception 'Admins only'; end if;
  t := public._bracelet_ref(k);
  if t is null then return jsonb_build_object('ok',false,'text','No bracelet found with that code.'); end if;
  select coalesce(balance,0) into v_pts from public.xc_guests where token = t and active;
  select coalesce(money_balance,0) into v_money from public.guests where token = t and active;
  if (coalesce(v_pts,0) > 0 or coalesce(v_money,0) > 0) and not force then
    return jsonb_build_object('ok',false,'needs_force',true,'text','This bracelet still holds '||coalesce(v_pts,0)||' points and GH₵ '||to_char(coalesce(v_money,0)/100.0,'FM999990.00')||'.');
  end if;
  update public.xc_guests set active = false, token = v_new, uid = null where token = t;
  update public.guests set active = false, token = v_new, uid = null where token = t;
  update public.xc_card_meta set token = v_new where token = t;
  update public.xc_card_hits set token = v_new where token = t;
  update public.blank_bracelets set claimed_at = null, username = null, fails = 0, retired_at = null where token = t;
  update public.claim_log set reset_at = now() where token = t and reset_at is null;
  return jsonb_build_object('ok',true,'text','Bracelet reset. It is blank again and needs a new key to activate. The old key stays used.');
end $$;

-- admin: lost or broken bracelet; the same account moves to a new blank bracelet, the old one stops working
create or replace function public.bracelet_move(p_old text, p_new text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare t1 text; t2 text; b1 public.blank_bracelets; b2 public.blank_bracelets; g public.xc_guests;
begin
  if (public.me()->>'role') <> 'admin' then raise exception 'Admins only'; end if;
  t1 := public._bracelet_ref(p_old); t2 := public._bracelet_ref(p_new);
  if t1 is null then return jsonb_build_object('ok',false,'text','Old bracelet not found.'); end if;
  if t2 is null then return jsonb_build_object('ok',false,'text','New bracelet not found. Make sure it was created in Blank bracelets.'); end if;
  if t1 = t2 then return jsonb_build_object('ok',false,'text','That is the same bracelet.'); end if;
  select * into b1 from public.blank_bracelets where token = t1 for update;
  select * into b2 from public.blank_bracelets where token = t2 for update;
  select * into g from public.xc_guests where token = t1 and active limit 1 for update;
  if g.id is null then return jsonb_build_object('ok',false,'text','The old bracelet has no active account to move.'); end if;
  if b2.claimed_at is not null or b2.retired_at is not null or exists(select 1 from public.xc_guests where token = t2 and active) then
    return jsonb_build_object('ok',false,'text','The new bracelet is already in use. Use a blank bracelet.'); end if;
  delete from public.xc_card_meta where token = t2;
  update public.xc_guests set token = t2, uid = null where id = g.id;
  update public.guests set token = t2, uid = null where token = t1;
  update public.xc_card_meta set token = t2 where token = t1;
  update public.xc_card_hits set token = t2 where token = t1;
  update public.claim_ids set token = t2 where token = t1;
  update public.blank_bracelets set retired_at = now(), username = null where token = t1;
  update public.blank_bracelets set claimed_at = now(), username = b1.username where token = t2;
  update public.claim_log set reset_at = now() where token = t1 and reset_at is null;
  insert into public.claim_log(token, code, username, name, claimed_at) values (t2, b2.code, coalesce(g.handle,b1.username), g.name, now());
  return jsonb_build_object('ok',true,'text',g.name||' now uses bracelet '||b2.code||'. The old bracelet '||b1.code||' no longer works.','name',g.name);
end $$;

revoke all on function public._bracelet_ref(text) from public, anon, authenticated;
grant execute on function public.bracelet_lookup(text) to authenticated;
grant execute on function public.bracelet_move(text,text) to authenticated;
