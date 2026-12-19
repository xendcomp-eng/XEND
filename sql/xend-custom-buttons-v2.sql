-- XEND custom buttons v2: keep the new button fields (type, ready message, subtitle,
-- icon, colours, style, what the user typed) when a card is saved.
-- Everything else in _clean_links is unchanged.
CREATE OR REPLACE FUNCTION public._clean_links(l jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
declare e jsonb; out jsonb := '[]'::jsonb; t text; v text; seen text[] := '{}';
        o jsonb; ct text; cu text; ci text; cid text; ncb int := 0;
        ck text; cr text; cm text; csub text; ce text; cc text; cf text; cs text;
begin
  if l is null or jsonb_typeof(l) <> 'array' then return '[]'::jsonb; end if;
  for e in select * from jsonb_array_elements(l) loop
    t := e->>'t'; v := trim(coalesce(e->>'v',''));
    continue when t is null or v = '';

    if t = 'cbtn' then
      continue when ncb >= 6;
      begin
        o := v::jsonb;
      exception when others then
        continue;
      end;
      continue when jsonb_typeof(o) <> 'object';
      ct  := left(trim(coalesce(o->>'t','')), 40);
      cu  := left(trim(coalesce(o->>'u','')), 300);
      ci  := coalesce(o->>'i','');
      cid := left(regexp_replace(coalesce(o->>'id',''), '[^A-Za-z0-9_-]', '', 'g'), 20);
      continue when ct = '';

      if cu <> '' then
        -- bare domain such as www.site.com or wa.me/233...: add https://
        if cu !~* '^(https?://|tel:|mailto:)'
           and cu !~ '^[+]?[0-9][0-9 ()-]{3,25}$'
           and cu ~* '^[a-z0-9.-]+[.][a-z]{2,}([/?#:][^[:space:]"''<>]*)?$' then
          cu := 'https://' || cu;
        end if;
        if cu !~* '^(https?://[^[:space:]"''<>]+|tel:[0-9+ ()-]{3,30}|mailto:[^[:space:]"''<>]+|[+]?[0-9][0-9 ()-]{3,25})$' then
          raise exception 'Custom button "%": the link must be a web address (https://...) or a phone number.', ct;
        end if;
      end if;

      if ci <> '' and (ci !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' or length(ci) > 60000) then
        ci := '';
      end if;

      -- v2 fields
      ck := coalesce(o->>'k','link');
      if ck not in ('call','whatsapp','pay','book','menu','cv','shop','event','map','email','link') then ck := 'link'; end if;
      cr   := left(trim(regexp_replace(coalesce(o->>'r',''), '[<>"]', '', 'g')), 300);
      cm   := left(trim(regexp_replace(coalesce(o->>'m',''), '[<>"]', '', 'g')), 200);
      csub := left(trim(regexp_replace(coalesce(o->>'sub',''), '[<>"]', '', 'g')), 60);
      ce   := left(regexp_replace(coalesce(o->>'e',''), '[<>"''&[:space:]]', '', 'g'), 16);
      cc   := coalesce(o->>'c','');  if cc !~ '^#[0-9A-Fa-f]{6}$' then cc := ''; end if;
      cf   := coalesce(o->>'f','');  if cf !~ '^#[0-9A-Fa-f]{6}$' then cf := ''; end if;
      cs   := coalesce(o->>'s','solid'); if cs not in ('solid','outline','soft') then cs := 'solid'; end if;

      out := out || jsonb_build_object('t','cbtn',
               'v', jsonb_build_object('id',cid,'t',ct,'u',cu,'i',ci,
                                       'k',ck,'r',cr,'m',cm,'sub',csub,'e',ce,'c',cc,'f',cf,'s',cs)::text,
               'on', true);
      ncb := ncb + 1;
      continue;
    end if;

    continue when t = any(seen);
    continue when t not in ('title','bio','phone','whatsapp','email','instagram','tiktok','facebook','x',
                            'snapchat','linkedin','youtube','telegram','website','photo');
    if t = 'photo' then
      continue when v !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' or length(v) > 120000;
      out := out || jsonb_build_object('t','photo','v',v,'on',true);
    elsif t = 'bio' then
      out := out || jsonb_build_object('t','bio','v',left(v,200),'on',true);
    else
      out := out || jsonb_build_object('t',t,'v',left(v,200),'on',coalesce((e->>'on') = 'true',false));
    end if;
    seen := seen || t;
  end loop;
  return out;
end $function$;
