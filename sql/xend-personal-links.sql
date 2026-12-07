-- XEND personal card links: xendcomp.com/<username>/<8-char secret>
create or replace function public._link_new() returns text language plpgsql volatile set search_path to 'public' as $$
declare a text := 'abcdefghjkmnpqrstuvwxyz23456789'; c text; i int;
begin
  loop
    c := '';
    for i in 1..8 loop c := c || substr(a, 1 + floor(random()*length(a))::int, 1); end loop;
    exit when not exists (select 1 from public.xc_guests where link_code = c);
  end loop;
  return c;
end $$;

alter table public.xc_guests add column if not exists handle text;
alter table public.xc_guests add column if not exists link_code text;
update public.xc_guests g set link_code = public._link_new() where link_code is null;
update public.xc_guests g set handle = b.username from public.blank_bracelets b where b.token = g.token and g.handle is null and b.username is not null;
alter table public.xc_guests alter column link_code set default public._link_new();
alter table public.xc_guests alter column link_code set not null;
create unique index if not exists xc_guests_link_code on public.xc_guests(link_code);

create or replace function public._guest_handle_fill() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.handle is null then select username into new.handle from public.blank_bracelets where token = new.token and username is not null limit 1; end if;
  return new;
end $$;
drop trigger if exists xc_guests_handle on public.xc_guests;
create trigger xc_guests_handle before insert or update of token on public.xc_guests for each row execute function public._guest_handle_fill();

create or replace function public._bracelet_handle_sync() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.username is not null then update public.xc_guests set handle = new.username where token = new.token and handle is null; end if;
  return new;
end $$;
drop trigger if exists blank_bracelets_handle on public.blank_bracelets;
create trigger blank_bracelets_handle after insert or update of username on public.blank_bracelets for each row execute function public._bracelet_handle_sync();

-- the card now also carries its owner's personal link path
create or replace function public.card(k text) returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
           'name', g.name,
           'tour', coalesce(g.tour, false),
           'path', coalesce(nullif(g.handle,''),'card') || '/' || g.link_code,
           'links', coalesce((select jsonb_agg(e) from jsonb_array_elements(g.links) e
                      where coalesce((e->>'on') = 'true',false)), '[]'::jsonb))
  from public.xc_guests g
  where g.active and (g.token = lower(trim(k)) or g.uid = lower(trim(k)))
  limit 1
$$;

-- open a card from its personal link; both parts must match, otherwise nothing
create or replace function public.card_link(p_u text, p_c text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests; c jsonb; m jsonb;
begin
  if coalesce(p_c,'') !~ '^[a-z0-9]{8}$' then return null; end if;
  select * into g from public.xc_guests x where x.active and x.link_code = p_c
     and lower(coalesce(nullif(x.handle,''),'card')) = lower(coalesce(p_u,'')) limit 1;
  if not found then return null; end if;
  c := public.card(g.token);
  m := public.card_meta(g.token, 'qr');
  return jsonb_build_object('card', c, 'meta', m);
end $$;

-- owner: see or reset their personal link
create or replace function public.my_link(k text, pin_ text, p_reset boolean default false) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare g public.xc_guests;
begin
  g := public._guest_auth(k, pin_);
  if g.id is null then return jsonb_build_object('ok', false, 'text', 'Wrong PIN.'); end if;
  if p_reset then update public.xc_guests set link_code = public._link_new() where id = g.id returning * into g; end if;
  return jsonb_build_object('ok', true, 'path', coalesce(nullif(g.handle,''),'card') || '/' || g.link_code);
end $$;

revoke all on function public._link_new() from public, anon, authenticated;
grant execute on function public.card_link(text, text) to anon, authenticated;
grant execute on function public.my_link(text, text, boolean) to anon, authenticated;
