-- XEND: one activation process (Dec 2026)
-- Make bracelets -> same number of XK keys in one pool -> any unused key activates any blank bracelet.
-- New cards start on PIN 0000 and must change it the first time they open their account.
-- Old buyer-list IDs and online Buyer IDs made before this change still work until used; new ones are refused.

alter table public.xc_guests add column if not exists pin_temp boolean not null default false;

-- two people with the same name may both start on 0000
drop index if exists public.xc_guests_name_pin;
create unique index xc_guests_name_pin on public.xc_guests (lower(name), pin) where active and not pin_temp;

-- cancel the three test Buyer IDs (Maxwell Atanga)
update public.buyer_ids set active = false where code in ('XB-VFFD-W9KE-2JB8','XB-Q8JV-TEKH-8BKR','XB-QAP2-ZZSS-GFSV');

create or replace function public._legacy_cutoff() returns timestamptz language sql immutable as $$ select timestamptz '2026-12-07 00:00:00+00' $$;

-- activation: bracelet (token or serial) + key + name
create or replace function public.key_activate(p_k text default null, p_s text default null, p_key text default null, p_name text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare t text; b public.blank_bracelets; c public.claim_ids; bi public.buyer_ids; v_key text := public._buyer_norm(p_key);
  v_nm text := btrim(coalesce(p_name,'')); u text; base text; n int := 0; gid uuid := gen_random_uuid(); src text; tmp text;
begin
  if public._claim_blocked() then return jsonb_build_object('ok',false,'text','Too many wrong tries. Wait 15 minutes and try again.'); end if;
  if coalesce(btrim(p_s),'') <> '' then t := public._serial_token(p_s); else t := lower(btrim(coalesce(p_k,''))); end if;
  select * into b from public.blank_bracelets where token = t for update;
  if not found then insert into public.claim_fail(ip) values (public._claim_ip()); return jsonb_build_object('ok',false,'text','This bracelet is not recognised.'); end if;
  if b.claimed_at is not null then return jsonb_build_object('ok',false,'text','This bracelet is already activated. Log in instead.'); end if;
  if b.fails >= 10 then return jsonb_build_object('ok',false,'text','Too many wrong tries on this bracelet. Contact XEND for help.'); end if;
  if length(v_nm) < 2 or length(v_nm) > 60 then return jsonb_build_object('ok',false,'text','Enter your name (2 to 60 characters).'); end if;

  select * into c from public.claim_ids
   where user_id = v_key and used_at is null and (kind = 'key' or created_at < public._legacy_cutoff()) for update;
  if found then src := 'key';
  else
    select * into bi from public.buyer_ids
     where replace(code,'-','') = v_key and active and claimed < qty and created_at < public._legacy_cutoff() for update;
    if found then src := 'buyer'; end if;
  end if;
  if src is null then
    update public.blank_bracelets set fails = fails + 1 where token = b.token;
    insert into public.claim_fail(ip) values (public._claim_ip());
    return jsonb_build_object('ok',false,'text','That key is not valid or was already used. Check the card in your box.');
  end if;

  base := lower(regexp_replace(translate(v_nm,' ','.'),'[^a-zA-Z0-9.]','','g'));
  base := btrim(regexp_replace(base,'\.+','.','g'),'.');
  if length(base) < 3 then base := 'xend' || base; end if;
  base := left(base,16); u := base;
  while exists (select 1 from public.blank_bracelets x where lower(x.username) = u) loop n := n + 1; u := base || n; end loop;

  insert into public.xc_guests(id, name, room, pin, token, event_id, plan, pin_temp)
  values (gid, v_nm, '', '0000', b.token, coalesce(c.event_id, b.event_id), coalesce(c.plan,'base'), true);
  if not exists (select 1 from public.guests gg where gg.token = b.token) then
    insert into public.guests(id, name, room, pin, token) values (gid, v_nm, '', '0000', b.token);
  end if;
  update public.blank_bracelets set claimed_at = now(), username = u where token = b.token;

  if src = 'key' then
    update public.claim_ids set used_at = now(), token = b.token, username = u, name = case when coalesce(btrim(name),'') = '' then v_nm else name end where user_id = c.user_id;
    tmp := c.user_id;
  else
    tmp := replace(bi.code,'-','') || '_' || (bi.claimed + 1);
    insert into public.claim_ids(user_id, name, room, used_at, token, username) values (tmp, v_nm, '', now(), b.token, u);
    update public.buyer_ids set claimed = claimed + 1 where id = bi.id;
  end if;
  insert into public.claim_log(token, code, uid, username, name)
  values (b.token, coalesce((select serial from public.bracelet_serials where token = b.token), b.code), tmp, u, v_nm);
  return jsonb_build_object('ok',true,'token',b.token,'username',u,'name',v_nm);
end $$;
grant execute on function public.key_activate(text,text,text,text) to anon, authenticated;

-- staff: activate one bracelet for an event guest, using the next unused key automatically
create or replace function public.bulk_claim(p_k text default null, p_s text default null, p_name text default null, p_eid uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare k text; r jsonb;
begin
  if not public.xc_staff() then raise exception 'Not allowed'; end if;
  select user_id into k from public.claim_ids where kind = 'key' and used_at is null order by created_at, user_id limit 1 for update skip locked;
  if k is null then return jsonb_build_object('ok',false,'text','No unused keys left. Generate more bracelets and keys first.'); end if;
  r := public.key_activate(p_k, p_s, k, p_name);
  if coalesce((r->>'ok')::boolean,false) and p_eid is not null then
    update public.xc_guests set event_id = p_eid where token = r->>'token';
  end if;
  return r;
end $$;
grant execute on function public.bulk_claim(text,text,text,uuid) to anon, authenticated;

-- PIN change clears the temporary 0000
create or replace function public.change_pin(k text, pin_ text, new_ text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  g := public._guest_auth(k, pin_);
  if g.id is null then return jsonb_build_object('ok',false,'text','Wrong PIN.'); end if;
  if new_ !~ '^[0-9]{4,6}$' then return jsonb_build_object('ok',false,'text','PIN must be 4 to 6 digits.'); end if;
  if new_ ~ '^(.)\1+$' or position(new_ in '01234567890') > 0 or position(new_ in '09876543210') > 0 then
    return jsonb_build_object('ok',false,'text','That PIN is too easy to guess. Pick another.'); end if;
  begin
    update public.xc_guests set pin = new_, pin_temp = false where id = g.id;
  exception when unique_violation then
    return jsonb_build_object('ok',false,'text','Choose a different PIN.');
  end;
  return jsonb_build_object('ok',true,'text','PIN changed.');
end $$;

-- wallet tells the app when the PIN is still the temporary 0000
create or replace function public.wallet(k text, pin_ text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare g public.xc_guests;
begin g:=public._guest_auth(k,pin_); if g.id is null then return null; end if;
 if not public._live(g) then return jsonb_build_object('name',g.name,'live',false,'links',g.links,'frozen',g.frozen,'balance',0,'acts','[]'::jsonb,'tx','[]'::jsonb,
   'plan',public._plan_of(g.id),'upgrade_fee',public._upgrade_fee(),'tour',g.tour,
   'in_event',(g.event_id is not null or coalesce(g.tour,false)),'pin_temp',g.pin_temp); end if;
 return jsonb_build_object('name',g.name,'live',true,'balance',g.balance,'frozen',g.frozen,'links',g.links,'acts',g.acts,
  'plan',public._plan_of(g.id),'upgrade_fee',public._upgrade_fee(),'tour',g.tour,
  'in_event',(g.event_id is not null or coalesce(g.tour,false)),'pin_temp',g.pin_temp,
  'tx',coalesce((select jsonb_agg(jsonb_build_object('type',t.type||case when t.note<>'' then ' ('||t.note||')' else '' end,'who',t.who,'ts',t.ts,'amt',t.amt) order by t.id desc)
   from (select * from public.xc_tx where guest_id=g.id order by id desc limit 30) t),'[]'::jsonb)); end $function$;

-- online payments no longer create Buyer IDs: the key comes in the box
do $do$ declare d text; d2 text;
begin
  d := pg_get_functiondef('public.confirm_payment'::regproc);
  d2 := regexp_replace(d, '-- one Buyer ID per purchase.*?update public\.xc_orders set buyer_code = bi\.code where id = ord\.id;\s*end if;', '-- activation keys come in the box (no Buyer ID)');
  if d2 = d then raise exception 'confirm_payment: Buyer ID block not found'; end if;
  execute d2;
end $do$;

notify pgrst, 'reload schema';
