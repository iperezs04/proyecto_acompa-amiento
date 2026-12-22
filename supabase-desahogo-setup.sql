-- Ejecuta esto en Supabase (SQL Editor) para endurecer el muro público.
-- IMPORTANTE: no se guardan reportes en Supabase. Solo se publica lo que pasa el filtro.

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  parent_id uuid references public.messages(id) on delete cascade,
  author text,
  mood text,
  text text not null,
  created_at timestamptz default now(),
  supports int default 0
);

alter table public.messages enable row level security;
grant usage on schema public to anon;
grant select, insert on table public.messages to anon;

-- Quitar políticas antiguas
drop policy if exists "public update supports" on public.messages;
drop policy if exists "public read messages" on public.messages;
drop policy if exists "public insert messages" on public.messages;

-- Validación de seguridad en servidor (respaldo). La web también analiza tono/intención antes de publicar.
create or replace function public.is_message_allowed(p_text text, p_author text default '')
returns boolean
language plpgsql
immutable
as $$
declare
  t text := lower(coalesce(p_text,''));
  a text := lower(coalesce(p_author,''));
  combined text;
  compact text;
  has_second_person boolean := false;
  has_harm_intent boolean := false;
  has_disrespect_intent boolean := false;
begin
  -- Normalización básica (acentos y leetspeak)
  t := translate(t,
    'áéíóúüàèìòù@013457!|$+8',
    'aeiouuaeiouaoieastitsb');
  a := translate(a,
    'áéíóúüàèìòù@013457!|$+8',
    'aeiouuaeiouaoieastitsb');

  -- quitar signos/puntuación por espacios
  t := regexp_replace(t, '[^a-zñ[:space:]]', ' ', 'g');
  a := regexp_replace(a, '[^a-zñ[:space:]]', ' ', 'g');
  t := regexp_replace(t, '\s+', ' ', 'g');
  a := regexp_replace(a, '\s+', ' ', 'g');
  t := btrim(t);
  a := btrim(a);

  combined := t || ' ' || a;
  compact := regexp_replace(combined, '\s+', '', 'g');
  -- colapsar repeticiones (muuuereete -> muerete)
  compact := regexp_replace(compact, '(.)\1+', '\1', 'g');
  combined := ' ' || regexp_replace(regexp_replace(combined, '(.)\1+', '\1', 'g'), '\s+', ' ', 'g') || ' ';

  if length(t) = 0 then return false; end if;
  if length(t) > 2000 then return false; end if;
  if length(a) > 60 then return false; end if;

  -- enlaces/spam simple
  if lower(coalesce(p_text,'') || ' ' || coalesce(p_author,'')) ~ '(https?://|www\.|wa\.me/|t\.me/)' then
    return false;
  end if;

  has_second_person := combined ~ '(^| )(tu|te|contigo|vos|usted|ustedes)( |$)';

  -- intención de daño/amenaza dirigida (suicidio, muerte, violencia)
  has_harm_intent := (
    combined ~ '(ojala|espero|quiero|deberias|debes|tienes que|vete|anda|hazte|matate|suicidate|muere|morir|matar|pegar|violar)'
    and combined ~ '(muer|morir|suicid|matar|pegar|golp|viol|ahorc|cortat|venas|dispara|tiro)'
  ) or combined ~ '(te voy a matar|te mato|te voy a pegar|te pego|te reviento|te violare|te violo|no mereces vivir)';

  if has_harm_intent then
    return false;
  end if;
  if compact ~ '(muerete|matate|suicidate|ojalatemuera|quetemueras|veteamorir|andamorir|nomerecesvivir|tevoyamatar|temato|pegateuntiro|ahorcate|cortatelasvenas|teviolo|teviol)' then
    return false;
  end if;

  -- Deseo de desaparición / sufrimiento dirigido
  if combined ~ '(ojala|que)\s+(te\s+|se\s+)?(desaparezcas|desaparecieras|desaparezca|largues|pudras|sufras|mueras)' then
    return false;
  end if;
  if compact ~ '(ojaladesaparezcas|desaparecete|desapareceya|quedesaparezcas)' then
    return false;
  end if;

  -- intención de falta de respeto / humillación / ataque personal
  has_disrespect_intent := (
    has_second_person and combined ~ '(idiot|imbecil|estupid|subnormal|retras|inutil|fracas|basur|escori|asquer|mierd|puta|puto|zorr|cabron|gilipol|maricon|pendej|tonto|tonta|bobo|boba|callate|cierra la boca|vete a la mierda|das asco|nadie te quiere|no vales nada|no sirves para nada|payas|patet|estorbo|molest|no pintas nada|das pena|verguenza ajena|ridicul)'
  ) or combined ~ '(hijo de puta|hija de puta|vete a la mierda|vete al carajo|me cago en|que te jodan|que os jodan|das asco|nadie te quiere|a nadie le importas|no vales nada|no sirves para nada|eres basura|eres escoria|eres una mierda|eres un asco|no pintas nada|que pena das|das pena|verguenza ajena)';

  if has_disrespect_intent then
    return false;
  end if;

  -- insulto/desprecio corto dirigido
  if compact ~ '(hijodeputa|hijaputa|vetealamierda|callate|cierra?laboca|nadietequiere|dasasco|queascodas|nopintasnada|eresunestorbo|daspena|verguenzaajena|idiot|imbecil|estupid|subnormal|inutil|basura|escoria|gilipol|maricon|tont[ao]|bob[ao]|put[ao]|zorra|cabron|mierda|payas[ao]|patetic[ao])' then
    if has_second_person or length(compact) <= 40 then
      return false;
    end if;
  end if;

  return true;
end;
$$;

create policy "public read messages" on public.messages
  for select using (true);

create policy "public insert messages" on public.messages
  for insert with check (
    public.is_message_allowed(text, author)
    and char_length(text) <= 2000
    and (author is null or char_length(author) <= 60)
    and (mood is null or char_length(mood) <= 60)
  );

-- Permitir solo actualizar contador de apoyos mediante RPC (sin update directo abierto)
create or replace function public.increment_supports(message_id uuid, delta int)
returns void
language plpgsql
security definer
as $$
begin
  update public.messages
  set supports = greatest(0, coalesce(supports,0) + case when delta >= 0 then 1 else -1 end)
  where id = message_id;
end;
$$;

revoke all on function public.increment_supports(uuid, int) from public;
grant execute on function public.increment_supports(uuid, int) to anon;

-- No se crea tabla de reportes: la comunidad se protege evitando publicar mensajes no respetuosos.
drop policy if exists "public insert reports" on public.reports;
-- (Opcional) si existía la tabla reports de una versión anterior y no la quieres, bórrala manualmente:
-- drop table if exists public.reports;
