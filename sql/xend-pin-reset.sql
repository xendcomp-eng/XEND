-- XEND: reset PIN with a code sent to a private recovery email
alter table public.xc_guests add column if not exists recovery_email text;
update public.xc_guests g set recovery_email = (select lower(btrim(e->>'v')) from jsonb_array_elements(g.links) e
  where e->>'t'='email' and coalesce(e->>'v','') ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' limit 1)
  where g.recovery_email is null;

create table if not exists public.xc_pin_resets(
  id bigserial primary key, guest_id uuid not null, code_hash text not null,
  created_at timestamptz not null default now(), tries int not null default 0, used boolean not null default false);
alter table public.xc_pin_resets enable row level security;
create index if not exists xc_pin_resets_guest on public.xc_pin_resets(guest_id, created_at desc);

create or replace function public._reset_find(p_who text) returns public.xc_guests language sql stable security definer set search_path to 'public' as $$
  select g.* from public.xc_guests g
  where g.active and (lower(g.handle) = lower(btrim(p_who)) or g.token = lower(btrim(p_who)) or g.uid = lower(btrim(p_who)))
  limit 1
$$;

create or replace function public._mask_email(e text) returns text language sql immutable as $$
  select case when e is null or position('@' in e)=0 then null
    else left(split_part(e,'@',1),1) || repeat('*', greatest(length(split_part(e,'@',1))-1,2)) || '@' || split_part(e,'@',2) end
$$;

-- server only (edge function with the service key): make a code and say where to send it
create or replace function public.pin_reset_issue(p_who text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests; c text;
begin
  g := public._reset_find(p_who);
  if g.id is null then return jsonb_build_object('ok',false,'text','We could not find that account. Check the username.'); end if;
  if coalesce(g.recovery_email,'') = '' then return jsonb_build_object('ok',false,'text','This account has no recovery email yet. Contact XEND support to reset your PIN.'); end if;
  if (select count(*) from public.xc_pin_resets r where r.guest_id = g.id and r.created_at > now() - interval '1 hour') >= 3 then
    return jsonb_build_object('ok',false,'text','Too many codes requested. Try again in an hour.'); end if;
  c := lpad((floor(random()*1000000))::int::text, 6, '0');
  update public.xc_pin_resets set used = true where guest_id = g.id and not used;
  insert into public.xc_pin_resets(guest_id, code_hash) values (g.id, encode(extensions.digest(c || ':' || g.id::text, 'sha256'),'hex'));
  return jsonb_build_object('ok',true,'email',g.recovery_email,'masked',public._mask_email(g.recovery_email),'name',g.name,'code',c);
end $$;

-- public: enter the code and a new PIN
create or replace function public.pin_reset_finish(p_who text, p_code text, p_new text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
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

-- owner: see / change their recovery email
create or replace function public.recovery_email(k text, pin_ text, p_email text default null) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests; e text := lower(btrim(coalesce(p_email,'')));
begin
  g := public._guest_auth(k, pin_);
  if g.id is null then return jsonb_build_object('ok',false,'text','Wrong PIN.'); end if;
  if p_email is not null then
    if e <> '' and e !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok',false,'text','That email does not look right.'); end if;
    update public.xc_guests set recovery_email = nullif(e,'') where id = g.id returning * into g;
  end if;
  return jsonb_build_object('ok',true,'email',g.recovery_email);
end $$;

revoke all on function public.pin_reset_issue(text) from public, anon, authenticated;
grant execute on function public.pin_reset_issue(text) to service_role;
revoke all on function public._reset_find(text) from public, anon, authenticated;
grant execute on function public.pin_reset_finish(text,text,text) to anon, authenticated;
grant execute on function public.recovery_email(text,text,text) to anon, authenticated;
