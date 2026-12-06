-- Portal técnico Light Jockeys · tablas y reglas
-- Referencia de lo que ya está aplicado en el proyecto portaltecnico de Supabase

create table if not exists registros (
  sucursal text not null check (sucursal in ('roma','pedregal','pdc','aguascalientes','queretaro','puebla','satelite','animas','xalapa','lagos','metepec')),
  seccion text not null check (seccion in ('inventario','sistema')),
  datos jsonb not null check (octet_length(datos::text) < 60000),
  autor text check (char_length(autor) <= 40),
  bloqueado boolean not null default true,
  updated_at timestamptz not null default now(),
  primary key (sucursal, seccion)
);

create table if not exists solicitudes (
  id bigint generated always as identity primary key,
  sucursal text not null check (sucursal in ('roma','pedregal','pdc','aguascalientes','queretaro','puebla','satelite','animas','xalapa','lagos','metepec')),
  seccion text not null check (seccion in ('inventario','sistema')),
  nombre text check (char_length(nombre) <= 40),
  mensaje text check (char_length(mensaje) <= 500),
  estado text not null default 'pendiente' check (estado in ('pendiente','aprobada','rechazada')),
  created_at timestamptz not null default now(),
  resuelta_at timestamptz
);

create table if not exists admins (user_id uuid primary key references auth.users on delete cascade);

create or replace function es_admin() returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from admins where user_id = auth.uid()) $$;
revoke execute on function es_admin() from public, anon;
grant execute on function es_admin() to authenticated;

alter table registros enable row level security;
alter table solicitudes enable row level security;
alter table admins enable row level security;

-- Cualquiera puede leer
drop policy if exists "leer registros" on registros;
create policy "leer registros" on registros for select using (true);
drop policy if exists "leer solicitudes" on solicitudes;
create policy "leer solicitudes" on solicitudes for select using (true);

-- Público: guardar la primera vez (queda bloqueado)
drop policy if exists "crear registro" on registros;
create policy "crear registro" on registros for insert to anon with check (bloqueado = true);
-- Público: solo puede volver a guardar si el admin desbloqueó; al guardar se bloquea otra vez
drop policy if exists "editar desbloqueado" on registros;
create policy "editar desbloqueado" on registros for update to anon using (bloqueado = false) with check (bloqueado = true);
-- Público: enviar solicitudes de cambio
drop policy if exists "crear solicitud" on solicitudes;
create policy "crear solicitud" on solicitudes for insert to anon with check (estado = 'pendiente' and resuelta_at is null);

-- Admin: todo
drop policy if exists "admin registros" on registros;
create policy "admin registros" on registros for all to authenticated using (es_admin()) with check (es_admin());
drop policy if exists "admin solicitudes" on solicitudes;
create policy "admin solicitudes" on solicitudes for all to authenticated using (es_admin()) with check (es_admin());
drop policy if exists "admin se ve" on admins;
create policy "admin se ve" on admins for select to authenticated using (user_id = auth.uid());

-- La fecha la pone el servidor
create or replace function poner_fecha() returns trigger language plpgsql as
$$ begin new.updated_at = now(); return new; end $$;
drop trigger if exists registros_fecha on registros;
create trigger registros_fecha before insert or update on registros for each row execute function poner_fecha();

-- Para dar acceso de admin (después de crear el usuario en Authentication > Users):
-- insert into admins select id from auth.users where email = 'CORREO';

-- Checklist semanal (solo admin)
create table if not exists checklist (
  semana text not null check (semana ~ '^\d{4}-W\d{2}$'),
  sucursal text not null check (sucursal in ('roma','pedregal','pdc','aguascalientes','queretaro','puebla','satelite','animas','xalapa','lagos','metepec')),
  dia text not null check (dia in ('jue','vie','sab','dom')),
  estado text not null check (estado in ('enviado','no_labora')),
  updated_at timestamptz not null default now(),
  primary key (semana, sucursal, dia)
);
alter table checklist enable row level security;
create policy "admin checklist" on checklist for all to authenticated using ((select es_admin())) with check ((select es_admin()));

-- Escenas programadas (solo admin)
-- Flujo: pendiente → (check) programada / atrasada → atrasada se aprueba → aprobada
--        el admin puede pedir "repetir": se quita el check y queda en repetir; al volver a marcarla cuenta como a tiempo
create table if not exists escenas_programadas (
  semana text not null check (semana ~ '^\d{4}-W\d{2}$'),
  sucursal text not null check (sucursal in ('roma','pedregal','pdc','aguascalientes','queretaro','puebla','satelite','animas','xalapa','lagos','metepec')),
  escena text check (char_length(escena) <= 60),
  programada boolean not null default false,
  notas text check (char_length(notas) <= 500),
  estado text not null default 'pendiente' check (estado in ('pendiente','programada','atrasada','aprobada','repetir')),
  repeticiones int not null default 0 check (repeticiones between 0 and 99),
  programada_at timestamptz,
  resuelta_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (semana, sucursal)
);
alter table escenas_programadas enable row level security;
create policy "admin escenas programadas" on escenas_programadas for all to authenticated using ((select es_admin())) with check ((select es_admin()));

-- Fecha límite: jueves 18:00 (hora de CDMX) de la semana ISO
create or replace function escena_limite(semana text) returns timestamptz language sql immutable set search_path = public as
$$ select ((to_date(semana, 'IYYY-"W"IW') + 3)::timestamp + interval '18 hours') at time zone 'America/Mexico_City' $$;

-- El servidor decide si llegó a tiempo o atrasada
create or replace function escena_estado() returns trigger language plpgsql set search_path = public as
$$ begin
  new.updated_at = now();
  if new.programada and (tg_op = 'INSERT' or not old.programada) then
    new.programada_at = now();
    new.resuelta_at = null;
    -- Una repetición pedida por el admin no cuenta como atraso
    new.estado = case when tg_op = 'UPDATE' and old.estado = 'repetir' then 'programada'
                      when now() > escena_limite(new.semana) then 'atrasada' else 'programada' end;
  elsif not new.programada then
    new.programada_at = null;
    new.resuelta_at = null;
    if new.estado <> 'repetir' then new.estado = 'pendiente'; end if;
  elsif new.estado = 'aprobada' and old.estado <> 'aprobada' then
    new.resuelta_at = now();
  elsif new.estado in ('pendiente','repetir') then
    new.estado = old.estado;
  end if;
  return new;
end $$;
drop trigger if exists escenas_programadas_estado on escenas_programadas;
create trigger escenas_programadas_estado before insert or update on escenas_programadas for each row execute function escena_estado();
