-- Gemeinsames Supabase-Projekt mit FormPeak.
--
-- FormPeak liegt im selben Supabase-Projekt, im eigenen Schema `formpeak`, und teilt sich
-- damit die Konten in auth.users. Ein Konto gehört zu NinAI, wenn app_metadata.apps
-- 'ninaai' enthält (serverseitig gesetzt, siehe scripts/create-user.mjs). Nur dann bekommt
-- es ein NinAI-Profil – ohne Profil kommt niemand in die App (getCurrentUser).
-- Ein FormPeak-Konto sieht dadurch nichts von NinAI, auch nicht Journal oder Remind me.

create function public.has_ninaai_app(meta jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select coalesce(meta -> 'apps', '[]'::jsonb) ? 'ninaai';
$$;

-- Bestehende NinAI-Konten (alle mit Profil) bekommen den App-Eintrag nachgetragen. Wichtig,
-- damit FormPeak beim Löschen eines gemeinsamen Kontos weiß, dass es noch zu NinAI gehört.
update auth.users u
   set raw_app_meta_data = coalesce(u.raw_app_meta_data, '{}'::jsonb)
         || jsonb_build_object(
              'apps',
              coalesce(u.raw_app_meta_data -> 'apps', '[]'::jsonb) || '["ninaai"]'::jsonb
            )
 where exists (select 1 from public.profiles p where p.id = u.id)
   and not public.has_ninaai_app(u.raw_app_meta_data);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.has_ninaai_app(new.raw_app_meta_data) then
    return new;
  end if;
  insert into public.profiles (id, name, role)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
    public.role_from_app_metadata(new.raw_app_meta_data)
  )
  on conflict (id) do nothing;
  perform public.ensure_player_streak(new.id);
  return new;
end;
$$;

-- Supabase Auth schreibt app_metadata erst nach dem INSERT (per UPDATE). Deshalb legt dieser
-- Trigger das Profil an, sobald 'ninaai' in apps steht, und überträgt jede Rollenänderung.
-- Konten ohne NinAI-Eintrag (z. B. reine FormPeak-Konten) bekommen kein Profil.
create or replace function public.handle_user_role_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.has_ninaai_app(new.raw_app_meta_data) then
    insert into public.profiles (id, name, role)
    values (
      new.id,
      coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
      public.role_from_app_metadata(new.raw_app_meta_data)
    )
    on conflict (id) do update set role = excluded.role;
  else
    update public.profiles
       set role = public.role_from_app_metadata(new.raw_app_meta_data)
     where id = new.id;
  end if;
  perform public.ensure_player_streak(new.id);
  return new;
end;
$$;

-- Bisher feuerte der Trigger nur bei einer Rollenänderung; jetzt auch, wenn sich apps ändert.
drop trigger on_auth_user_role_changed on auth.users;
create trigger on_auth_user_role_changed
  after update of raw_app_meta_data on auth.users
  for each row
  when (
    old.raw_app_meta_data ->> 'role' is distinct from new.raw_app_meta_data ->> 'role'
    or old.raw_app_meta_data -> 'apps' is distinct from new.raw_app_meta_data -> 'apps'
  )
  execute function public.handle_user_role_change();

-- Die beiden Tabellen, die bisher jedes angemeldete Konto lesen durfte, sind jetzt nur noch
-- für NinAI-Konten (mit Profil) lesbar.
create function public.is_ninaai_user()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles where id = (select auth.uid()));
$$;

revoke execute on function public.is_ninaai_user() from public, anon;
grant execute on function public.is_ninaai_user() to authenticated;

drop policy "lessons: read" on public.daily_lessons;
create policy "lessons: read" on public.daily_lessons
  for select to authenticated
  using ((select public.is_ninaai_user()));

drop policy "reward_types: read" on public.reward_types;
create policy "reward_types: read" on public.reward_types
  for select to authenticated
  using ((select public.is_ninaai_user()));
